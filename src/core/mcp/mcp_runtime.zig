const test_config = @import("../config/test_config.zig");
const tool_operations = @import("tool_operations.zig");
const feature_operations = @import("feature_operations.zig");
const feature_catalog_runtime = @import("feature_catalog_runtime.zig");
const legacy_elicitation_runtime = @import("legacy_elicitation_runtime.zig");
const feature_transport = @import("feature_transport.zig");
const catalog_refresh = @import("catalog_refresh.zig");
const tool_search = @import("tool_search.zig");
const server_views = @import("server_views.zig");
const std = @import("std");
const test_tier = @import("test_tier");
const test_env = @import("../shared/test_env.zig");
const server_connection = @import("server_connection.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const ui_wake = @import("../shared/ui_wake.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const mcp_contract = @import("mcp_contract.zig");
const mcp_auth = @import("mcp_auth.zig");
const server_auth = @import("server_auth.zig");
const server_subscriptions = @import("server_subscriptions.zig");
const server_transport = @import("server_transport.zig");
const server_lifecycle = @import("server_lifecycle.zig");
const selected_schema = @import("selected_schema.zig");
const tool_names = @import("tool_names.zig");
const tool_catalog = @import("tool_catalog.zig");
const tool_snapshot = @import("tool_snapshot.zig");
const feature_catalog = @import("feature_catalog.zig");
const feature_snapshot = @import("feature_snapshot.zig");
const FeatureIdentitySnapshot = feature_snapshot.Snapshot;
const ToolCallSnapshot = tool_snapshot.Snapshot;
const permissions = @import("../permissions/permissions.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const types = @import("../shared/types.zig");
const context_limits = @import("../config/context_limits.zig");
const lexical_relevance = @import("../shared/lexical_relevance.zig");
const capability_retrieval = @import("../tooling/capability_retrieval.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const legacy_streamable_http = @import("legacy_streamable_http.zig");
const elicitation = @import("elicitation.zig");
const legacy_url_completion = @import("legacy_url_completion.zig");
const mrtr = @import("mrtr.zig");
const operation_control = @import("operation_control.zig");
const controlled_lock = @import("controlled_lock.zig");
const protocol_negotiation = @import("protocol_negotiation.zig");
const protocol_messages = @import("protocol_messages.zig");
const buildToolCallRequest = protocol_messages.buildToolCallRequest;
const parseServerIdentity = protocol_messages.parseServerIdentity;
const featureProtocol = protocol_messages.featureProtocol;
const stdio_dispatcher = @import("stdio_dispatcher.zig");
const catalog_freshness = @import("catalog_freshness.zig");
const access_policy = @import("access_policy.zig");
const health = @import("health.zig");
const model_catalog = @import("model_catalog.zig");
const startup_admission = @import("startup_admission.zig");
const project_config = @import("project_config.zig");
const tool_subscription = @import("tool_subscription.zig");
const completion_feature = @import("features/completion.zig");
const resources_feature = @import("features/resources.zig");
const tools_feature = @import("features/tools.zig");
const tool_result = @import("tool_result.zig");
const i18n = @import("../i18n/i18n.zig");
const messages = @import("../i18n/messages/mcp.zig");
const localized_text = @import("../i18n/localized_text.zig");
const LocalizedText = localized_text.LocalizedText;

const Allocator = std.mem.Allocator;
const test_wait_timeout: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(1) } };

/// Observes the real stdio boundary without polling worker-owned state.
const TestWriteSignal = struct {
    base: std.Io,
    vtable: std.Io.VTable,
    needle: []const u8,
    committed: std.Io.Event = .unset,
    received: std.Io.Event = .unset,
    read_needle: ?[]const u8 = null,
    frame_mutex: std.Io.Mutex = .init,
    frame_file: ?std.Io.File = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    release_write: ?*std.Io.Event = null,
    sleep_fn: ?*const fn () std.Io.Cancelable!void = null,

    var installed: ?*TestWriteSignal = null;

    fn install(self: *TestWriteSignal, needle: []const u8) void {
        const base = io_mod.getIo();
        self.* = .{ .base = base, .vtable = base.vtable.*, .needle = needle };
        self.vtable.operate = operate;
        self.vtable.sleep = sleep;
        std.debug.assert(installed == null);
        installed = self;
        io_mod.setIo(.{ .userdata = base.userdata, .vtable = &self.vtable });
    }

    fn deinit(self: *TestWriteSignal) void {
        io_mod.setIo(self.base);
        installed = null;
    }

    fn sleep(userdata: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        const self = installed.?;
        if (self.sleep_fn) |callback| return callback();
        return self.base.vtable.sleep(userdata, timeout);
    }

    fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        const self = installed.?;
        const base = self.base;
        const matches = switch (operation) {
            .file_write_streaming => |write| matches: {
                if (std.mem.find(u8, write.header, self.needle) != null) break :matches true;
                for (write.data) |part| {
                    if (std.mem.find(u8, part, self.needle) != null) break :matches true;
                }
                break :matches false;
            },
            else => false,
        };
        const result = try base.vtable.operate(userdata, operation);
        if (operation == .file_write_streaming) {
            _ = result.file_write_streaming catch return result;
            const write = operation.file_write_streaming;
            self.frame_mutex.lockUncancelable(base);
            if (matches) self.frame_file = write.file;
            const same_file = if (self.frame_file) |file| file.handle == write.file.handle else false;
            var delimiter = std.mem.find(u8, write.header, "\n") != null;
            for (write.data) |part| delimiter = delimiter or std.mem.find(u8, part, "\n") != null;
            const committed = same_file and delimiter;
            if (committed) self.frame_file = null;
            self.frame_mutex.unlock(base);
            if (committed) {
                if (self.cancel_flag) |flag| flag.store(true, .release);
                self.committed.set(base);
                if (self.release_write) |event| event.waitUncancelable(base);
            }
        } else if (operation == .file_read_streaming) {
            if (self.read_needle) |needle| {
                var remaining = result.file_read_streaming catch return result;
                for (operation.file_read_streaming.data) |part| {
                    const bytes = part[0..@min(part.len, remaining)];
                    if (std.mem.find(u8, bytes, needle) != null) self.received.set(base);
                    remaining -= bytes.len;
                    if (remaining == 0) break;
                }
            }
        }
        return result;
    }
};

const legacy_2025_11_protocol_version = protocol_negotiation.legacy_2025_11_protocol_version;
const modern_protocol_version = protocol_negotiation.modern_protocol_version;
const missing_required_client_capability_code: i64 = -32021;
const unsupported_protocol_version_code = protocol_negotiation.unsupported_protocol_version_code;
const default_mcp_search_limit: usize = 8;
const max_mcp_search_limit: usize = 20;
const mcp_tool_description_search_bytes: usize = 2 * 1024;
const mcp_tool_schema_search_bytes: usize = 4 * 1024;
const max_early_legacy_url_completions_per_window = legacy_url_completion.max_early_legacy_url_completions_per_window;
const max_legacy_url_completion_candidates = legacy_url_completion.max_legacy_url_completion_candidates;
const allocateGeneration = @import("server_lifetime.zig").allocateIdentity;

const lockRwSharedUntil = controlled_lock.rwSharedUntil;
const lockRwUntil = controlled_lock.rwUntil;
const lockMutexUntil = controlled_lock.mutexUntil;
const checkOperationControl = controlled_lock.checkOperation;
const StdioProtocol = protocol_negotiation.Protocol;
const DiscoveryOutcome = protocol_negotiation.DiscoveryOutcome;
const LegacyVersion = protocol_negotiation.LegacyVersion;
const LegacyInitializeObservation = protocol_negotiation.LegacyInitializeObservation;
const classifyResponsePayload = protocol_negotiation.classifyResponsePayload;
const classifyDiscoveryResponse = protocol_negotiation.classifyDiscoveryResponse;
const classifyLegacyInitializeResponse = protocol_negotiation.classifyLegacyInitializeResponse;

pub const LoadRuntimeFn = *const fn (
    Allocator,
    []const u8,
    elicitation.Capabilities,
) anyerror!?*McpRuntime;

pub const PreviewNativeWorkspaceAuthorityFn = *const fn (
    Allocator,
    []const u8,
) anyerror![][]u8;

const connection_control = @import("connection_control.zig");
const operation_authority = @import("operation_authority.zig");
const startupDeadline = connection_control.startupDeadline;

const LegacyUrlWaiter = legacy_url_completion.Waiter;
const LegacyUrlWireCompletionIdentity = legacy_url_completion.WireCompletionIdentity;
const LegacyUrlCompletionCandidate = legacy_url_completion.Candidate;
const LegacyUrlCompletionReplayStep = legacy_url_completion.ReplayStep;

fn awaitFeatureServer(
    runtime: *McpRuntime,
    server: *const McpServer,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: ?*std.atomic.Value(bool),
) !void {
    if (server.config.source == .workspace and server.config.workspace_admission != .approved) return error.McpWorkspaceApprovalRequired;
    while (server.startup_state.load(.acquire) == .loading or
        (runtime.isDiscovering() and server.startup_state.load(.acquire) == .idle))
    {
        if (server.cancellation().load(.acquire)) return error.Cancelled;
        try checkOperationControl(io_mod.getIo(), deadline, cancel_flag);
        try io_mod.getIo().sleep(.fromMilliseconds(5), .awake);
    }
    if (server.cancellation().load(.acquire)) return error.Cancelled;
    try checkOperationControl(io_mod.getIo(), deadline, cancel_flag);
}

test "feature startup waits honor the caller deadline and cancellation" {
    var runtime = McpRuntime.init(std.testing.allocator);
    defer runtime.deinit();
    var server = McpServer{ .config = .{ .name = "starting" }, .startup_state = .init(.loading) };
    var cancel = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.McpRequestTimedOut, awaitFeatureServer(&runtime, &server, test_env.awakeTimestamp(-1), &cancel));
    cancel.store(true, .release);
    try std.testing.expectError(error.Cancelled, awaitFeatureServer(&runtime, &server, test_env.awakeTimestamp(std.math.maxInt(i64)), &cancel));
    cancel.store(false, .release);
    server.startup_state.store(.complete, .release);
    try awaitFeatureServer(&runtime, &server, test_env.awakeTimestamp(std.math.maxInt(i64)), &cancel);
}

test "completed MCP startup never hides cancellation" {
    var runtime = McpRuntime.init(std.testing.allocator);
    defer runtime.deinit();
    var server = McpServer{ .config = .{ .name = "starting" }, .startup_state = .init(.complete) };
    var cancel = std.atomic.Value(bool).init(false);
    try runtime.waitForServerStartup(&server, &cancel);
    cancel.store(true, .release);
    try std.testing.expectError(error.Cancelled, runtime.waitForServerStartup(&server, &cancel));
    cancel.store(false, .release);
    runtime.discovery_cancel_requested.store(true, .release);
    try std.testing.expectError(error.Cancelled, runtime.waitForServerStartup(&server, &cancel));
    runtime.discovery_cancel_requested.store(false, .release);
    runtime.retiring.store(true, .release);
    try std.testing.expectError(error.Cancelled, runtime.waitForServerStartup(&server, &cancel));
}

pub const ServerState = server_connection.ServerState;

const DiscoveryState = server_connection.DiscoveryState;

pub const McpServerConfig = mcp_contract.McpServerConfig;

const catalog_state = @import("catalog_state.zig");
pub const McpTool = catalog_state.McpTool;
pub const ToolCatalogSnapshot = catalog_state.ToolCatalogSnapshot;
pub const ResourceCatalogSnapshot = catalog_state.ResourceCatalogSnapshot;
pub const ResourceTemplateCatalogSnapshot = catalog_state.ResourceTemplateCatalogSnapshot;
pub const PromptCatalogSnapshot = catalog_state.PromptCatalogSnapshot;
pub const ResourceReadCacheEntry = catalog_state.ResourceReadCacheEntry;
pub const ServerCapabilities = catalog_state.ServerCapabilities;

const feature_result = @import("feature_result.zig");
pub const ResourceSummary = feature_result.ResourceSummary;
pub const ResourceCatalogResult = feature_result.ResourceCatalogResult;
pub const PromptSummary = feature_result.PromptSummary;
pub const PromptCatalogResult = feature_result.PromptCatalogResult;
pub const FeatureCallOptions = feature_result.FeatureCallOptions;
pub const ResourceReadResult = feature_result.ResourceReadResult;
pub const PromptGetResult = feature_result.PromptGetResult;
pub const CompletionResult = feature_result.CompletionResult;

const ServerAccessPrecommit = operation_authority.SendGuard;

const OperationAccessGuard = operation_authority.Guard;

const bindingForSnapshot = tool_snapshot.binding;

const snapshotServerHealthBeforeDiscoveryPublication = server_views.snapshotServerHealthBeforeDiscoveryPublication;
const snapshotServerHealth = server_views.snapshotServerHealth;
const configuredAuthenticationState = server_views.configuredAuthenticationState;
const serverAuthenticationState = server_views.serverAuthenticationState;
const snapshotServerModelSummary = server_views.snapshotServerModelSummary;
const terminalSafeOwned = server_views.terminalSafeOwned;
const healthFailureForState = server_views.healthFailureForState;

pub const McpServer = server_connection.Server;

pub const McpRuntime = struct {
    alloc: Allocator,
    completions: legacy_url_completion.State,
    tool_aliases: tool_names.Registry,
    generation: u64,
    servers: std.ArrayList(*McpServer) = .empty,
    pending_servers: []const *McpServer = &.{},
    reload_mutex: std.Io.Mutex = .init,
    workspace_diagnostics: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty,
    server_mutex: std.Io.RwLock = .init,
    catalog_mutex: std.Io.RwLock = .init,
    lifecycle_mutex: std.Io.Mutex = .init,
    lifecycle_cond: std.Io.Condition = .init,
    active_users: usize = 0,
    retiring: std.atomic.Value(bool) = .init(false),
    tool_registry: tool_dispatch.Registry = .{},
    legacy_elicitation_capabilities: elicitation.Capabilities = .{},
    discovery_state: std.atomic.Value(DiscoveryState) = .init(.idle),
    discovery_cancel_requested: std.atomic.Value(bool) = .init(false),
    discovery_thread: ?std.Thread = null,
    /// Set when the process is about to exit, so a reload still reconciling
    /// this runtime tears removed servers down without grace or session
    /// DELETEs.
    process_exiting: std.atomic.Value(bool) = .init(false),
    /// Session workspace stdio servers start in; owned, borrowed by bound servers.
    workspace_root: ?[]u8 = null,

    fn toolOperations(self: *McpRuntime, telemetry_ctx: telemetry.Context) tool_operations.Operations {
        var lifecycle_ops = self.lifecycle();
        lifecycle_ops.telemetry_ctx = telemetry_ctx;
        return .{ .lifecycle = lifecycle_ops, .generation = self.generation, .completions = &self.completions };
    }

    fn featureCatalogs(self: *McpRuntime, telemetry_ctx: telemetry.Context) feature_catalog_runtime.Operations {
        var transport_ops = self.featureTransport();
        transport_ops.telemetry_ctx = telemetry_ctx;
        var lifecycle_ops = self.lifecycle();
        lifecycle_ops.telemetry_ctx = telemetry_ctx;
        return .{ .transport = transport_ops, .lifecycle = lifecycle_ops };
    }

    fn featureTransport(self: *McpRuntime) feature_transport.Operations {
        return .{ .alloc = self.alloc, .generation = self.generation, .catalog_mutex = &self.catalog_mutex, .completions = &self.completions };
    }

    fn catalogRefresh(self: *McpRuntime, telemetry_ctx: telemetry.Context) catalog_refresh.Context {
        var lifecycle_ops = self.lifecycle();
        lifecycle_ops.telemetry_ctx = telemetry_ctx;
        return .{ .lifecycle = lifecycle_ops, .generation = self.generation };
    }

    fn lifecycle(self: *McpRuntime) server_lifecycle.Operations {
        return .{
            .alloc = self.alloc,
            .catalog_mutex = &self.catalog_mutex,
            .tool_aliases = &self.tool_aliases,
            .tool_registry = self.tool_registry,
        };
    }

    pub fn init(alloc: Allocator) McpRuntime {
        return .{ .alloc = alloc, .completions = .init(alloc), .tool_aliases = .init(alloc), .generation = allocateGeneration() };
    }

    pub fn initWithElicitation(
        alloc: Allocator,
        capabilities: elicitation.Capabilities,
    ) McpRuntime {
        return .{
            .alloc = alloc,
            .generation = allocateGeneration(),
            .completions = .init(alloc),
            .tool_aliases = .init(alloc),
            .legacy_elicitation_capabilities = capabilities,
        };
    }

    /// Binds the session workspace for stdio children. Call before adding servers:
    /// bound servers borrow this slice.
    pub fn setWorkspaceRoot(self: *McpRuntime, workspace_root: []const u8) Allocator.Error!void {
        std.debug.assert(self.servers.items.len == 0 and self.workspace_root == null);
        self.workspace_root = try mem_utils.dupe(self.alloc, workspace_root);
    }

    pub fn deinit(self: *McpRuntime) void {
        self.deinitWithMode(.immediate);
    }

    /// Kills stdio children without grace and skips remote session DELETEs;
    /// only for teardown immediately followed by process exit.
    pub fn deinitForProcessExit(self: *McpRuntime) void {
        self.deinitWithMode(.process_exit);
    }

    fn deinitWithMode(self: *McpRuntime, shutdown_mode: ServerShutdownMode) void {
        self.discovery_cancel_requested.store(true, .seq_cst);
        if (self.discovery_thread) |thread| {
            self.discovery_thread = null;
            thread.join();
        }
        // A discarded runtime never waits out per-server grace windows.
        for (self.servers.items) |server| self.destroyServer(server, shutdown_mode);
        self.servers.deinit(self.alloc);
        for (self.workspace_diagnostics.items) |*diagnostic| {
            diagnostic.deinit(self.alloc);
        }
        self.workspace_diagnostics.deinit(self.alloc);
        self.completions.deinit();
        self.tool_aliases.deinit();
        if (self.workspace_root) |root| mem_utils.free(self.alloc, root);
    }

    const ServerShutdownMode = enum { graceful, immediate, process_exit };

    pub fn prepareForProcessExit(self: *McpRuntime) void {
        self.process_exiting.store(true, .release);
    }

    fn retiredServerShutdownMode(self: *const McpRuntime) ServerShutdownMode {
        return if (self.process_exiting.load(.acquire)) .process_exit else .graceful;
    }

    fn destroyServer(self: *McpRuntime, server: *McpServer, shutdown_mode: ServerShutdownMode) void {
        server.lifetime.retire();
        server.connection_lock.lockSharedUncancelable(io_mod.getIo());
        server.catalog_commit_lock.lockUncancelable(io_mod.getIo());
        server.signalToolSubscriptionStop();
        server.catalog_commit_lock.unlock(io_mod.getIo());
        server.connection_lock.unlockShared(io_mod.getIo());
        server.lifetime.wait(io_mod.getIo());
        server.subscription_lifecycle_lock.lockUncancelable(io_mod.getIo());
        server.connection_lock.lockUncancelable(io_mod.getIo());
        server.catalog_commit_lock.lockUncancelable(io_mod.getIo());
        self.catalog_mutex.lockUncancelable(io_mod.getIo());
        var detached = server_connection.detachPublishedConnection(server);
        self.catalog_mutex.unlock(io_mod.getIo());
        server.catalog_commit_lock.unlock(io_mod.getIo());
        switch (shutdown_mode) {
            .graceful => detached.deinitGracefully(self.alloc),
            .immediate => detached.deinitImmediate(self.alloc),
            .process_exit => detached.deinitForProcessExit(self.alloc),
        }
        server.deinit(self.alloc);
        server.connection_lock.unlock(io_mod.getIo());
        server.subscription_lifecycle_lock.unlock(io_mod.getIo());
        self.alloc.destroy(server);
    }

    pub fn setLegacyUrlCompletionSink(
        self: *McpRuntime,
        sink: ?tool_mcp_runtime.LegacyUrlCompletionSink,
    ) void {
        if (sink != null and self.completions.runtime_generation == 0) {
            self.completions.runtime_generation = allocateGeneration();
            std.debug.assert(self.completions.runtime_generation != 0);
        }
        self.completions.sink = sink;
    }

    pub fn acquireUse(self: *McpRuntime) bool {
        self.lifecycle_mutex.lockUncancelable(io_mod.getIo());
        if (self.retiring.load(.acquire)) {
            self.lifecycle_mutex.unlock(io_mod.getIo());
            return false;
        }
        self.active_users += 1;
        self.lifecycle_cond.broadcast(io_mod.getIo());
        const active_users = self.active_users;
        self.lifecycle_mutex.unlock(io_mod.getIo());
        telemetry.log(.debug, "mcp", .{}, "runtime lease acquired active_users={d}", .{active_users});
        return true;
    }

    pub fn releaseUse(self: *McpRuntime) void {
        self.lifecycle_mutex.lockUncancelable(io_mod.getIo());
        std.debug.assert(self.active_users > 0);
        self.active_users -= 1;
        if (self.active_users == 0) self.lifecycle_cond.broadcast(io_mod.getIo());
        const active_users = self.active_users;
        self.lifecycle_mutex.unlock(io_mod.getIo());
        telemetry.log(.debug, "mcp", .{}, "runtime lease released active_users={d}", .{active_users});
    }

    /// Prevents new users, publishes cancellation to active interactions, and
    /// waits without holding an app/catalog lock. The owner may deinit/destroy
    /// the runtime after this returns.
    pub fn retireAndWait(self: *McpRuntime) void {
        self.lifecycle_mutex.lockUncancelable(io_mod.getIo());
        self.retiring.store(true, .release);
        self.lifecycle_cond.broadcast(io_mod.getIo());
        self.lifecycle_mutex.unlock(io_mod.getIo());
        self.server_mutex.lockSharedUncancelable(io_mod.getIo());
        for (self.servers.items) |server| server.lifetime.retire();
        for (self.pending_servers) |server| server.lifetime.retire();
        self.server_mutex.unlockShared(io_mod.getIo());
        self.discovery_cancel_requested.store(true, .release);
        self.completions.legacy_url_waiter_mutex.lockUncancelable(io_mod.getIo());
        self.completions.cancelAllLegacyUrlWaitersLocked();
        self.completions.legacy_url_waiter_mutex.unlock(io_mod.getIo());
        for (self.servers.items) |server| {
            server.connection_lock.lockSharedUncancelable(io_mod.getIo());
            server.catalog_commit_lock.lockUncancelable(io_mod.getIo());
            server.signalToolSubscriptionStop();
            server.catalog_commit_lock.unlock(io_mod.getIo());
            server.connection_lock.unlockShared(io_mod.getIo());
        }
        self.lifecycle_mutex.lockUncancelable(io_mod.getIo());
        const active_users = self.active_users;
        self.lifecycle_mutex.unlock(io_mod.getIo());
        telemetry.log(.info, "mcp", .{}, "runtime retirement signalled active_users={d}", .{active_users});
        self.lifecycle_mutex.lockUncancelable(io_mod.getIo());
        defer self.lifecycle_mutex.unlock(io_mod.getIo());
        while (self.active_users > 0) {
            self.lifecycle_cond.waitUncancelable(io_mod.getIo(), &self.lifecycle_mutex);
        }
    }

    fn legacyCompletionSourceCurrentLocked(
        self: *McpRuntime,
        server_name: []const u8,
        runtime_generation: u64,
        connection_generation: u64,
        client_generation: u64,
        auth_generation: u64,
    ) bool {
        return self.legacyCompletionSourceStateLocked(
            server_name,
            runtime_generation,
            connection_generation,
            client_generation,
            auth_generation,
        ) == .current;
    }

    const LegacyCompletionSourceState = legacy_url_completion.SourceState;

    fn legacyCompletionSourceStateLocked(
        self: *McpRuntime,
        server_name: []const u8,
        runtime_generation: u64,
        connection_generation: u64,
        client_generation: u64,
        auth_generation: u64,
    ) LegacyCompletionSourceState {
        if (self.retiring.load(.acquire) or self.completions.runtime_generation != runtime_generation) return .stale;
        const server = self.findServer(server_name) orelse return .stale;
        return server.legacySourceState(connection_generation, client_generation, auth_generation);
    }

    fn replayLogoutFencedLegacyUrlCompletions(
        self: *McpRuntime,
        server_name: []const u8,
    ) void {
        while (true) switch (self.replayLogoutFencedLegacyUrlCompletionStep(server_name)) {
            .done => return,
            .progressed => {},
            .publication => |publication| {
                publication.sink.publish(publication.sink.context, publication.id);
            },
        };
    }

    fn replayLogoutFencedLegacyUrlCompletionStep(
        self: *McpRuntime,
        server_name: []const u8,
    ) LegacyUrlCompletionReplayStep {
        self.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
        defer self.catalog_mutex.unlockShared(io_mod.getIo());
        self.completions.legacy_url_waiter_mutex.lockUncancelable(io_mod.getIo());
        defer self.completions.legacy_url_waiter_mutex.unlock(io_mod.getIo());
        for (self.completions.legacy_url_completion_candidates.items) |*candidate| {
            if (candidate.status != .logout_fenced or
                !std.mem.eql(u8, candidate.server_name, server_name) or
                !self.legacyCompletionSourceCurrentLocked(
                    candidate.server_name,
                    candidate.runtime_generation,
                    candidate.connection_generation,
                    candidate.client_generation,
                    candidate.auth_generation,
                ))
            {
                continue;
            }
            const completion = LegacyUrlWireCompletionIdentity{
                .server_name = candidate.server_name,
                .elicitation_id = candidate.elicitation_id,
                .runtime_generation = candidate.runtime_generation,
                .connection_generation = candidate.connection_generation,
                .client_generation = candidate.client_generation,
                .auth_generation = candidate.auth_generation,
            };
            const recorded = self.completions.recordLegacyUrlCompletionFromWireLocked(completion);
            if (recorded) candidate.status = .handled;
            const sink = self.completions.sink orelse {
                if (recorded) return .progressed;
                continue;
            };
            switch (sink.consume(sink.context, .{
                .server_name = completion.server_name,
                .elicitation_id = completion.elicitation_id,
                .runtime_generation = completion.runtime_generation,
                .connection_generation = completion.connection_generation,
                .client_generation = completion.client_generation,
                .auth_generation = completion.auth_generation,
            })) {
                .missing => if (recorded) return .progressed,
                .consumed => |maybe_id| {
                    if (!recorded) candidate.status = .handled;
                    if (maybe_id) |id| {
                        return .{ .publication = .{ .sink = sink, .id = id } };
                    }
                    return .progressed;
                },
            }
        }
        return .done;
    }

    pub fn reconcileLegacyUrlCompletion(
        self: *McpRuntime,
        origin: tool_mcp_runtime.InputOrigin,
        elicitation_id: []const u8,
        sink: tool_mcp_runtime.LegacyUrlCompletionSink,
    ) void {
        const publication = publication: {
            self.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
            defer self.catalog_mutex.unlockShared(io_mod.getIo());
            self.completions.legacy_url_waiter_mutex.lockUncancelable(io_mod.getIo());
            defer self.completions.legacy_url_waiter_mutex.unlock(io_mod.getIo());
            if (!self.legacyCompletionSourceCurrentLocked(
                origin.server_name,
                origin.runtime_generation,
                origin.connection_generation,
                origin.client_generation,
                origin.auth_generation,
            )) break :publication null;
            if (!self.completions.legacyUrlCompletionRecordedLocked(origin, elicitation_id) and
                !self.completions.earlyLegacyUrlCompletionRecordedLocked(origin, elicitation_id))
            {
                break :publication null;
            }
            const consumed = sink.consume(sink.context, .{
                .server_name = origin.server_name,
                .elicitation_id = elicitation_id,
                .runtime_generation = origin.runtime_generation,
                .connection_generation = origin.connection_generation,
                .client_generation = origin.client_generation,
                .auth_generation = origin.auth_generation,
            });
            break :publication switch (consumed) {
                .missing => null,
                .consumed => |id| consumed: {
                    self.completions.markLegacyUrlCompletionHandledLocked(origin, elicitation_id);
                    break :consumed id;
                },
            };
        };
        if (publication) |id| sink.publish(sink.context, id);
    }

    pub fn acceptLegacyUrlCompletion(
        self: *McpRuntime,
        origin: tool_mcp_runtime.InputOrigin,
        acp_id: []const u8,
        sink: tool_mcp_runtime.LegacyUrlCompletionSink,
    ) ?tool_mcp_runtime.LegacyUrlAcceptStatus {
        const accepted = accepted: {
            self.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
            defer self.catalog_mutex.unlockShared(io_mod.getIo());
            self.completions.legacy_url_waiter_mutex.lockUncancelable(io_mod.getIo());
            defer self.completions.legacy_url_waiter_mutex.unlock(io_mod.getIo());
            if (!self.legacyCompletionSourceCurrentLocked(
                origin.server_name,
                origin.runtime_generation,
                origin.connection_generation,
                origin.client_generation,
                origin.auth_generation,
            )) break :accepted tool_mcp_runtime.LegacyUrlAcceptTransition.missing;
            const server = self.findServer(origin.server_name) orelse
                break :accepted tool_mcp_runtime.LegacyUrlAcceptTransition.missing;
            if (server.catalog_generation != origin.catalog_generation) {
                break :accepted tool_mcp_runtime.LegacyUrlAcceptTransition.missing;
            }
            break :accepted sink.accept(sink.context, origin, acp_id);
        };
        return switch (accepted) {
            .missing => null,
            .awaiting_completion => .awaiting_completion,
            .completed => |id| completed: {
                sink.publish(sink.context, id);
                break :completed .completed;
            },
        };
    }

    pub fn addServer(
        self: *McpRuntime,
        config: McpServerConfig,
    ) (Allocator.Error || error{ McpConfigScopeMismatch, McpConfigAdmissionMismatch, McpRuntimeAlreadyStarted })!void {
        if (self.discovery_state.load(.acquire) != .idle) return error.McpRuntimeAlreadyStarted;
        if (!mcp_contract.sourceAllowsScope(config.source, config.scope)) {
            return error.McpConfigScopeMismatch;
        }
        if (!mcp_contract.sourceAllowsWorkspaceAdmission(
            config.source,
            config.workspace_admission,
        )) {
            return error.McpConfigAdmissionMismatch;
        }
        try self.appendOwnedServer(.{ .config = config });
    }

    fn appendOwnedServer(self: *McpRuntime, value: McpServer) Allocator.Error!void {
        const server = try self.alloc.create(McpServer);
        errdefer self.alloc.destroy(server);
        server.* = value;
        self.bindServer(server);
        if (server.authority_id.load(.acquire) == 0) server.authority_id.store(allocateGeneration(), .release);
        try self.servers.append(self.alloc, server);
    }

    fn bindServer(self: *McpRuntime, server: *McpServer) void {
        server.owner_alloc = self.alloc;
        server.workspace_root = self.workspace_root;
        server.session_generation = self.generation;
        server.elicitation_capabilities = self.legacy_elicitation_capabilities;
        server.completion_state = &self.completions;
        server.legacy_notifications = .{ .context = self, .callback = handleLegacyCompletionNotification };
    }

    /// Applies admitted configuration without replacing healthy equal servers.
    /// The caller owns candidate; published nodes are removed from it. A returned
    /// semantic diagnostic is owned by self.alloc and means a required candidate
    /// was rejected. Render only at the caller's presentation boundary.
    pub fn reconcileText(
        self: *McpRuntime,
        candidate: ?*McpRuntime,
        cancel: *std.atomic.Value(bool),
        retain_on_required_failure: bool,
    ) !?LocalizedText {
        self.reload_mutex.lockUncancelable(io_mod.getIo());
        defer self.reload_mutex.unlock(io_mod.getIo());
        if (cancel.load(.acquire) or self.retiring.load(.acquire)) return error.Cancelled;
        const current = try self.acquireServers();
        var current_retained = true;
        defer if (current_retained) self.releaseServers(current);
        const configured = if (candidate) |next| next.servers.items else &.{};
        var authority_reduced = false;
        for (current) |server| {
            if (server.config.source != .workspace or server.config.workspace_admission != .approved) continue;
            const retained = for (configured) |next| {
                if (next.config.source == .workspace and next.config.enabled and
                    next.config.workspace_admission == .approved and
                    std.mem.eql(u8, next.config.name, server.config.name)) break true;
            } else false;
            if (!retained) {
                server.lifetime.retire();
                authority_reduced = true;
            }
        }
        var desired: std.ArrayList(*McpServer) = .empty;
        defer desired.deinit(self.alloc);
        var work: std.ArrayList(*McpServer) = .empty;
        defer work.deinit(self.alloc);
        try desired.ensureTotalCapacity(self.alloc, configured.len);
        try work.ensureTotalCapacity(self.alloc, configured.len);
        self.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
        for (configured) |next| {
            const reused = for (current) |existing| {
                if (!project_config.sameServerConfig(existing.config, next.config)) continue;
                if (!existing.isPublished() or existing.state.load(.acquire) != .ready) continue;
                if (existing.dispatcher) |dispatcher| if (!dispatcher.isRunning()) continue;
                break existing;
            } else null;
            if (reused) |server| {
                desired.appendAssumeCapacity(server);
            } else {
                self.bindServer(next);
                desired.appendAssumeCapacity(next);
                switch (startup_admission.decide(next.config.enabled, next.config.required, next.config.workspace_admission, .all)) {
                    .connect => {
                        next.startup_state.store(.loading, .release);
                        work.appendAssumeCapacity(next);
                    },
                    .disabled => next.state.store(.disabled, .release),
                    .deferred => {},
                }
            }
        }
        self.catalog_mutex.unlockShared(io_mod.getIo());
        for (current) |server| {
            if (std.mem.findScalar(*McpServer, desired.items, server) == null) server.reload_pending.store(true, .release);
        }
        var reload_marks_active = true;
        defer if (reload_marks_active) {
            for (current) |server| server.reload_pending.store(false, .release);
        };
        self.server_mutex.lockUncancelable(io_mod.getIo());
        self.pending_servers = work.items;
        if (self.retiring.load(.acquire)) for (work.items) |server| server.lifetime.retire();
        self.server_mutex.unlock(io_mod.getIo());
        defer {
            self.server_mutex.lockUncancelable(io_mod.getIo());
            self.pending_servers = &.{};
            self.server_mutex.unlock(io_mod.getIo());
        }
        var batch = DiscoveryBatch{
            .runtime = self,
            .servers = work.items,
            .used_tool_names = &self.tool_aliases,
            .cancel_requested = cancel,
            .server_timeout = null,
            .phase = .all,
        };
        batch.runAndJoin();
        if (cancel.load(.acquire) or self.retiring.load(.acquire)) return error.Cancelled;
        if (retain_on_required_failure and !authority_reduced) {
            for (desired.items) |server| {
                if (!server.config.required) continue;
                server.status_lock.lockUncancelable(io_mod.getIo());
                defer server.status_lock.unlock(io_mod.getIo());
                if (server.state.load(.acquire) != .ready) {
                    const safe_name = try terminalSafeOwned(self.alloc, server.config.name, 256);
                    defer mem_utils.free(self.alloc, safe_name);
                    const connection: health.ConnectionState = switch (server.state.load(.acquire)) {
                        .disconnected => .disconnected,
                        .disabled => .disabled,
                        .ready => .ready,
                        .failed => .failed,
                    };
                    const authentication = serverAuthenticationState(server);
                    const failure_kind: ?health.FailureKind = switch (health.classify(connection, authentication, false)) {
                        .disabled => .required_disabled,
                        .needs_auth => .authentication,
                        .failed => if (server.last_error == null) .connection else null,
                        .connecting, .ready, .unavailable, .on_demand => null,
                    };
                    const failure = if (failure_kind == null)
                        try server_views.healthFailureForState(self.alloc, true, connection, authentication, server.config.name, server.last_error)
                    else
                        null;
                    defer if (failure) |message| mem_utils.free(self.alloc, message);
                    return try requiredFailureText(self.alloc, safe_name, failure_kind, failure);
                }
            }
        }
        self.catalog_mutex.lockUncancelable(io_mod.getIo());
        self.server_mutex.lockUncancelable(io_mod.getIo());
        if (cancel.load(.acquire) or self.retiring.load(.acquire)) {
            self.server_mutex.unlock(io_mod.getIo());
            self.catalog_mutex.unlock(io_mod.getIo());
            return error.Cancelled;
        }
        var previous = self.servers;
        self.servers = desired;
        desired = .empty;
        for (previous.items) |server| {
            if (std.mem.findScalar(*McpServer, self.servers.items, server) == null) server.lifetime.retire();
        }
        if (candidate) |next| {
            var index: usize = 0;
            while (index < next.servers.items.len) {
                if (std.mem.findScalar(*McpServer, self.servers.items, next.servers.items[index]) != null) {
                    _ = next.servers.swapRemove(index);
                } else index += 1;
            }
            std.mem.swap(std.ArrayList(project_config.WorkspaceDiagnostic), &self.workspace_diagnostics, &next.workspace_diagnostics);
        } else {
            for (self.workspace_diagnostics.items) |*diagnostic| diagnostic.deinit(self.alloc);
            self.workspace_diagnostics.clearRetainingCapacity();
        }
        self.pending_servers = &.{};
        self.discovery_state.store(.complete, .release);
        self.server_mutex.unlock(io_mod.getIo());
        self.catalog_mutex.unlock(io_mod.getIo());
        for (current) |server| server.reload_pending.store(false, .release);
        reload_marks_active = false;
        self.releaseServers(current);
        current_retained = false;
        for (previous.items) |server| {
            if (std.mem.findScalar(*McpServer, self.servers.items, server) == null) self.destroyServer(server, self.retiredServerShutdownMode());
        }
        previous.deinit(self.alloc);
        return null;
    }

    /// Stops revoked workspace authority immediately without disrupting profile
    /// servers. Reconciliation or shutdown drains the retired owners.
    pub fn revokeWorkspaceExceptNames(self: *McpRuntime, names: []const []const u8) bool {
        self.server_mutex.lockSharedUncancelable(io_mod.getIo());
        defer self.server_mutex.unlockShared(io_mod.getIo());
        var reduced = false;
        for (self.servers.items) |server| {
            if (server.config.source != .workspace or server.config.workspace_admission != .approved or
                server.lifetime.retiring.load(.acquire)) continue;
            const retained = for (names) |name| {
                if (std.mem.eql(u8, name, server.config.name)) break true;
            } else false;
            if (!retained) {
                server.lifetime.retire();
                reduced = true;
            }
        }
        return reduced;
    }

    pub fn drainRetiredServers(self: *McpRuntime) Allocator.Error!void {
        self.reload_mutex.lockUncancelable(io_mod.getIo());
        defer self.reload_mutex.unlock(io_mod.getIo());
        var retired: std.ArrayList(*McpServer) = .empty;
        defer retired.deinit(self.alloc);
        self.catalog_mutex.lockUncancelable(io_mod.getIo());
        self.server_mutex.lockUncancelable(io_mod.getIo());
        retired.ensureTotalCapacity(self.alloc, self.servers.items.len) catch |err| {
            self.server_mutex.unlock(io_mod.getIo());
            self.catalog_mutex.unlock(io_mod.getIo());
            return err;
        };
        var index: usize = 0;
        while (index < self.servers.items.len) {
            if (self.servers.items[index].lifetime.retiring.load(.acquire)) {
                retired.appendAssumeCapacity(self.servers.orderedRemove(index));
            } else index += 1;
        }
        self.server_mutex.unlock(io_mod.getIo());
        self.catalog_mutex.unlock(io_mod.getIo());
        for (retired.items) |server| self.destroyServer(server, self.retiredServerShutdownMode());
    }

    pub fn workspaceAuthorityReducedAgainstConfigs(
        self: *const McpRuntime,
        next: []const McpServerConfig,
        phase: startup_admission.Phase,
    ) bool {
        const table_lock = &@constCast(self).server_mutex;
        table_lock.lockSharedUncancelable(io_mod.getIo());
        defer table_lock.unlockShared(io_mod.getIo());
        for (self.servers.items) |current| {
            if (!project_config.configRetainsWorkspaceAuthority(
                current.config,
                next,
                phase,
            )) return true;
        }
        return false;
    }

    pub fn pendingWorkspaceNames(
        self: *const McpRuntime,
        alloc: Allocator,
    ) ![][]u8 {
        const table_lock = &@constCast(self).server_mutex;
        table_lock.lockSharedUncancelable(io_mod.getIo());
        defer table_lock.unlockShared(io_mod.getIo());
        var names: std.ArrayList([]u8) = .empty;
        errdefer {
            for (names.items) |name| mem_utils.free(alloc, name);
            names.deinit(alloc);
        }
        for (self.servers.items) |server| {
            if (!server.config.enabled or
                server.config.source != .workspace or
                server.config.workspace_admission != .pending) continue;
            const owned_name = try terminalSafeOwned(alloc, server.config.name, 256);
            errdefer mem_utils.free(alloc, owned_name);
            try names.append(alloc, owned_name);
        }
        return names.toOwnedSlice(alloc);
    }

    pub fn firstPendingWorkspaceName(
        self: *const McpRuntime,
        alloc: Allocator,
    ) !?[]u8 {
        const table_lock = &@constCast(self).server_mutex;
        table_lock.lockSharedUncancelable(io_mod.getIo());
        defer table_lock.unlockShared(io_mod.getIo());
        for (self.servers.items) |server| {
            if (!server.config.enabled or
                server.config.source != .workspace or
                server.config.workspace_admission != .pending) continue;
            return @as(?[]u8, try mem_utils.dupe(alloc, server.config.name));
        }
        return null;
    }

    pub fn hasPendingWorkspace(self: *const McpRuntime) bool {
        const table_lock = &@constCast(self).server_mutex;
        table_lock.lockSharedUncancelable(io_mod.getIo());
        defer table_lock.unlockShared(io_mod.getIo());
        for (self.servers.items) |server| {
            if (server.config.enabled and
                server.config.source == .workspace and
                server.config.workspace_admission == .pending) return true;
        }
        return false;
    }

    pub fn hasConfiguredServers(self: *const McpRuntime) bool {
        const table_lock = &@constCast(self).server_mutex;
        table_lock.lockSharedUncancelable(io_mod.getIo());
        defer table_lock.unlockShared(io_mod.getIo());
        return self.servers.items.len > 0;
    }

    pub fn takeWorkspaceDiagnostics(
        self: *McpRuntime,
        diagnostics: *std.ArrayList(project_config.WorkspaceDiagnostic),
    ) !void {
        try self.workspace_diagnostics.ensureUnusedCapacity(
            self.alloc,
            diagnostics.items.len,
        );
        self.workspace_diagnostics.appendSliceAssumeCapacity(diagnostics.items);
        diagnostics.clearRetainingCapacity();
    }

    pub fn waitForRequiredDiscovery(self: *McpRuntime, cancel_flag: ?*std.atomic.Value(bool)) !void {
        while (self.isDiscovering()) {
            if (cancel_flag) |flag| if (flag.load(.acquire)) return error.Cancelled;
            if (self.retiring.load(.acquire)) return error.McpRuntimeUnavailable;
            self.server_mutex.lockSharedUncancelable(io_mod.getIo());
            const pending = for (self.servers.items) |server| {
                if (!server.config.required) continue;
                if (startup_admission.decide(server.config.enabled, true, server.config.workspace_admission, .all) != .connect) continue;
                if (server.startup_state.load(.acquire) != .complete) break true;
            } else false;
            self.server_mutex.unlockShared(io_mod.getIo());
            if (!pending) return;
            try io_mod.getIo().sleep(.fromMilliseconds(5), .awake);
        }
    }

    pub fn snapshotHealth(
        self: *McpRuntime,
        alloc: Allocator,
        captured_at_ms: u64,
    ) !health.Snapshot {
        return self.snapshotHealthAt(alloc, captured_at_ms, null);
    }

    fn snapshotHealthAt(
        self: *McpRuntime,
        alloc: Allocator,
        captured_at_ms: u64,
        observed_at_ms: ?u64,
    ) !health.Snapshot {
        const server_handles = try self.acquireServers();
        defer self.releaseServers(server_handles);
        const items = try alloc.alloc(health.ServerSnapshot, server_handles.len);
        var initialized: usize = 0;
        errdefer {
            for (items[0..initialized]) |*item| item.deinit(alloc);
            mem_utils.free(alloc, items);
        }
        const discovery_state = self.discovery_state.load(.seq_cst);
        for (server_handles, 0..) |server, index| {
            if (!server.isPublished() or discovery_state == .idle or
                (discovery_state == .loading and server.startup_state.load(.acquire) == .idle))
            {
                items[index] = try snapshotServerHealthBeforeDiscoveryPublication(
                    alloc,
                    self.generation,
                    server,
                    discovery_state == .loading,
                );
                initialized += 1;
                continue;
            }
            if (!server.connection_lock.tryLockShared(io_mod.getIo())) {
                items[index] = try snapshotServerHealthBeforeDiscoveryPublication(alloc, self.generation, server, true);
                initialized += 1;
                continue;
            }
            self.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
            if (!server.isPublished()) {
                self.catalog_mutex.unlockShared(io_mod.getIo());
                server.connection_lock.unlockShared(io_mod.getIo());
                items[index] = try snapshotServerHealthBeforeDiscoveryPublication(alloc, self.generation, server, true);
                initialized += 1;
                continue;
            }
            server.status_lock.lockUncancelable(io_mod.getIo());
            items[index] = snapshotServerHealth(
                alloc,
                self.generation,
                server,
                observed_at_ms orelse operation_control.monotonicMillis(io_mod.getIo()),
            ) catch |err| {
                server.status_lock.unlock(io_mod.getIo());
                self.catalog_mutex.unlockShared(io_mod.getIo());
                server.connection_lock.unlockShared(io_mod.getIo());
                return err;
            };
            server.status_lock.unlock(io_mod.getIo());
            self.catalog_mutex.unlockShared(io_mod.getIo());
            server.connection_lock.unlockShared(io_mod.getIo());
            initialized += 1;
        }
        self.server_mutex.lockSharedUncancelable(io_mod.getIo());
        defer self.server_mutex.unlockShared(io_mod.getIo());
        const configuration_issues = try alloc.alloc(
            health.ConfigurationIssue,
            self.workspace_diagnostics.items.len,
        );
        var issues_initialized: usize = 0;
        errdefer {
            for (configuration_issues[0..issues_initialized]) |*issue| issue.deinit(alloc);
            mem_utils.free(alloc, configuration_issues);
        }
        for (self.workspace_diagnostics.items, 0..) |diagnostic, index| {
            configuration_issues[index] = try health.ConfigurationIssue.init(alloc, diagnostic);
            issues_initialized += 1;
        }
        return .{
            .captured_at_ms = captured_at_ms,
            .servers = items,
            .configuration_issues = configuration_issues,
        };
    }

    /// Returns an owned model-safe catalog snapshot. The caller releases it with `deinit`.
    pub fn snapshotModelCatalog(
        self: *McpRuntime,
        alloc: Allocator,
        permission_rules: types.PermissionRuleSet,
        include_ask_deferred: bool,
    ) !model_catalog.Snapshot {
        const server_handles = try self.acquireServers();
        defer self.releaseServers(server_handles);
        const servers = try alloc.alloc(model_catalog.ServerSummary, server_handles.len);
        var initialized: usize = 0;
        errdefer {
            for (servers[0..initialized]) |server| mem_utils.free(alloc, server.name);
            mem_utils.free(alloc, servers);
        }

        const discovery_state = self.discovery_state.load(.acquire);
        for (server_handles, 0..) |server, index| {
            if (!server.isPublished() or discovery_state == .idle or
                (discovery_state == .loading and server.startup_state.load(.acquire) == .idle))
            {
                const connection: health.ConnectionState = if (!server.config.enabled)
                    .disabled
                else if (discovery_state == .loading)
                    .connecting
                else
                    .disconnected;
                servers[index] = .{
                    .name = try mem_utils.dupe(alloc, server.config.name),
                    .availability = model_catalog.classifyAvailability(
                        connection,
                        configuredAuthenticationState(server),
                        false,
                    ),
                };
                initialized += 1;
                continue;
            }

            if (!server.connection_lock.tryLockShared(io_mod.getIo())) {
                servers[index] = .{ .name = try mem_utils.dupe(alloc, server.config.name), .availability = .discovering };
                initialized += 1;
                continue;
            }
            self.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
            if (!server.isPublished()) {
                self.catalog_mutex.unlockShared(io_mod.getIo());
                server.connection_lock.unlockShared(io_mod.getIo());
                servers[index] = .{ .name = try mem_utils.dupe(alloc, server.config.name), .availability = .discovering };
                initialized += 1;
                continue;
            }
            server.status_lock.lockUncancelable(io_mod.getIo());
            servers[index] = snapshotServerModelSummary(
                alloc,
                server,
                permission_rules,
                include_ask_deferred and server.startup_state.load(.acquire) == .idle,
            ) catch |err| {
                server.status_lock.unlock(io_mod.getIo());
                self.catalog_mutex.unlockShared(io_mod.getIo());
                server.connection_lock.unlockShared(io_mod.getIo());
                return err;
            };
            server.status_lock.unlock(io_mod.getIo());
            self.catalog_mutex.unlockShared(io_mod.getIo());
            server.connection_lock.unlockShared(io_mod.getIo());
            initialized += 1;
        }
        return .{ .servers = servers };
    }

    fn requiredFailureText(
        alloc: Allocator,
        configured_name: []const u8,
        failure_kind: ?health.FailureKind,
        failure: ?[]const u8,
    ) Allocator.Error!LocalizedText {
        const prefix = try localized_text.format(.mcp, "required_startup_prefix", &.{.{ .string = configured_name }}).clone(alloc);
        errdefer prefix.deinit(alloc);
        const detail = try health.failureText(alloc, configured_name, failure_kind, failure);
        errdefer detail.deinit(alloc);
        const parts = try alloc.dupe(LocalizedText, &.{ prefix, detail });
        return .{ .concat = parts };
    }

    /// Returns independently owned semantic display text; no runtime snapshot is
    /// borrowed and host-authored prose is rendered only in the target locale.
    pub fn requiredStartupFailureText(
        self: *McpRuntime,
        alloc: Allocator,
        captured_at_ms: u64,
    ) !?LocalizedText {
        var snapshot = try self.snapshotHealth(alloc, captured_at_ms);
        defer snapshot.deinit(alloc);
        if (health.startupDecision(snapshot.servers) != .blocked) return null;
        for (snapshot.servers) |server| {
            if (!server.required or health.classify(server.connection, server.authentication, false) == .ready) continue;
            return try requiredFailureText(alloc, server.configured_name, server.failure_kind, server.failure);
        }
        return try localized_text.text(.mcp, "required_unavailable").clone(alloc);
    }

    /// Direct terminal boundary; semantic notices use requiredStartupFailureText.
    pub fn requiredStartupFailureLocalized(
        self: *McpRuntime,
        alloc: Allocator,
        locale: i18n.Locale,
        captured_at_ms: u64,
    ) !?[]u8 {
        const failure = (try self.requiredStartupFailureText(alloc, captured_at_ms)) orelse return null;
        defer failure.deinit(alloc);
        return try failure.render(alloc, locale);
    }

    pub fn startupDecision(
        self: *McpRuntime,
        alloc: Allocator,
        captured_at_ms: u64,
    ) !health.StartupDecision {
        var snapshot = try self.snapshotHealth(alloc, captured_at_ms);
        defer snapshot.deinit(alloc);
        return health.startupDecision(snapshot.servers);
    }

    pub const ServerDiagnostic = struct {
        name: []u8,
        command: []u8,
        state: health.ConnectionState,
        status: health.Status,
        tool_count: usize,
        last_error: ?[]u8,

        fn deinit(self: *ServerDiagnostic, alloc: Allocator) void {
            mem_utils.free(alloc, self.name);
            mem_utils.free(alloc, self.command);
            if (self.last_error) |value| mem_utils.free(alloc, value);
            self.* = undefined;
        }
    };

    pub const ServerDiagnostics = struct {
        items: []ServerDiagnostic,

        pub fn deinit(self: *ServerDiagnostics, alloc: Allocator) void {
            for (self.items) |*item| item.deinit(alloc);
            mem_utils.free(alloc, self.items);
            self.* = undefined;
        }
    };

    pub fn snapshotServerDiagnostics(self: *McpRuntime, alloc: Allocator) !ServerDiagnostics {
        var snapshot = try self.snapshotHealth(alloc, operation_control.monotonicMillis(io_mod.getIo()));
        defer snapshot.deinit(alloc);
        const items = try alloc.alloc(ServerDiagnostic, snapshot.servers.len);
        var initialized: usize = 0;
        errdefer {
            for (items[0..initialized]) |*item| item.deinit(alloc);
            mem_utils.free(alloc, items);
        }
        for (snapshot.servers, 0..) |observed, index| {
            const name = try mem_utils.dupe(alloc, observed.identity());
            errdefer mem_utils.free(alloc, name);
            const server = self.acquireServer(observed.identity());
            defer if (server) |value| value.lifetime.release(io_mod.getIo());
            const command = try mem_utils.dupe(alloc, if (server) |value| value.config.command orelse "" else "");
            errdefer mem_utils.free(alloc, command);
            items[index] = .{
                .name = name,
                .command = command,
                .state = observed.connection,
                .status = health.classify(observed.connection, observed.authentication, false),
                .tool_count = observed.counts.tools orelse 0,
                .last_error = if (observed.failure) |failure| try mem_utils.dupe(alloc, failure) else null,
            };
            initialized += 1;
        }
        return .{ .items = items };
    }

    pub fn connectAll(self: *McpRuntime, tool_registry: tool_dispatch.Registry) void {
        self.tool_registry = tool_registry;
        self.discovery_cancel_requested.store(false, .seq_cst);
        self.connectAllCancellable(tool_registry, &self.discovery_cancel_requested);
    }

    pub fn connectAllForAcp(self: *McpRuntime, tool_registry: tool_dispatch.Registry) void {
        self.tool_registry = tool_registry;
        if (self.discovery_state.cmpxchgStrong(.idle, .loading, .seq_cst, .seq_cst) != null) return;
        self.discovery_cancel_requested.store(false, .seq_cst);
        self.connectAllControlled(
            tool_registry,
            &self.discovery_cancel_requested,
            null,
            .acp_startup,
            .{},
        );
        self.discovery_state.store(.complete, .seq_cst);
    }

    pub fn connectAllCancellable(
        self: *McpRuntime,
        tool_registry: tool_dispatch.Registry,
        cancel_requested: *std.atomic.Value(bool),
    ) void {
        self.tool_registry = tool_registry;
        if (self.discovery_state.cmpxchgStrong(.idle, .loading, .seq_cst, .seq_cst) != null) return;
        self.connectAllControlled(tool_registry, cancel_requested, null, .all, .{});
        self.discovery_state.store(.complete, .seq_cst);
    }

    /// Connects only required profile servers before a one-shot Ask reaches the
    /// Gateway. Optional servers remain dormant until Ask uses MCP directly or
    /// captures MCP authority for a child.
    pub fn connectRequiredForAsk(
        self: *McpRuntime,
        tool_registry: tool_dispatch.Registry,
        cancel: *std.atomic.Value(bool),
    ) void {
        self.tool_registry = tool_registry;
        if (self.discovery_state.cmpxchgStrong(.idle, .loading, .seq_cst, .seq_cst) != null) return;
        self.discovery_cancel_requested.store(false, .seq_cst);
        self.connectAllControlled(
            tool_registry,
            cancel,
            null,
            .ask_startup,
            .{},
        );
        self.discovery_state.store(.complete, .seq_cst);
    }

    /// Activates optional one-shot Ask servers exactly once. Concurrent MCP
    /// operations wait for the active loader instead of launching duplicates.
    pub fn connectDeferredForAsk(self: *McpRuntime, tool_registry: tool_dispatch.Registry, cancel: *std.atomic.Value(bool), telemetry_ctx: telemetry.Context) !void {
        const server_handles = try self.acquireServers();
        defer self.releaseServers(server_handles);
        if (self.retiring.load(.acquire)) return error.McpRuntimeRetired;
        self.connectAllControlled(tool_registry, cancel, null, .ask_deferred, telemetry_ctx);
        for (server_handles) |server| try self.waitForServerStartup(server, cancel);
    }

    fn completeServerStartup(self: *McpRuntime, server: *McpServer) void {
        self.lifecycle_mutex.lockUncancelable(io_mod.getIo());
        defer self.lifecycle_mutex.unlock(io_mod.getIo());
        server.startup_state.store(.complete, .release);
        self.lifecycle_cond.broadcast(io_mod.getIo());
    }

    fn waitForServerStartup(self: *McpRuntime, server: *const McpServer, cancel: *std.atomic.Value(bool)) !void {
        while (server.startup_state.load(.acquire) == .loading) {
            if (self.retiring.load(.acquire) or self.discovery_cancel_requested.load(.acquire) or cancel.load(.acquire)) return error.Cancelled;
            try io_mod.getIo().sleep(.fromMilliseconds(1), .awake);
        }
        // Completion releases startup waiters even when the loader was cancelled.
        if (self.retiring.load(.acquire) or self.discovery_cancel_requested.load(.acquire) or cancel.load(.acquire)) return error.Cancelled;
    }

    /// Activates one dormant server without starting unrelated optional servers.
    pub fn connectDeferredServerForAsk(self: *McpRuntime, tool_registry: tool_dispatch.Registry, name: []const u8, access: tool_mcp_runtime.Access, kind: enum { tools, features }, cancel: *std.atomic.Value(bool), telemetry_ctx: telemetry.Context) !void {
        var authority = try OperationAccessGuard.init(self.alloc, access, self.generation);
        defer authority.deinit();
        const target: access_policy.Target = if (kind == .tools) .{ .tool_server = name } else .{ .feature_server = name };
        try authority.authorize(target);
        const server = self.acquireServer(name) orelse return error.McpServerNotFound;
        defer server.lifetime.release(io_mod.getIo());
        if (startup_admission.decide(server.config.enabled, server.config.required, server.config.workspace_admission, .ask_deferred) != .connect) return;
        if (server.startup_state.load(.acquire) == .complete) return;
        try authority.refreshAndAuthorize(target);
        if (self.retiring.load(.acquire) or self.discovery_cancel_requested.load(.acquire) or cancel.load(.acquire)) return error.Cancelled;
        _ = tool_registry;
        if (server.startup_state.cmpxchgStrong(.idle, .loading, .acq_rel, .acquire) != null) return self.waitForServerStartup(server, cancel);
        defer self.completeServerStartup(server);
        server.connection_lock.lockUncancelable(io_mod.getIo());
        defer server.connection_lock.unlock(io_mod.getIo());
        const names = &self.tool_aliases;
        connectServerCancellable(self, server, names, cancel, null, telemetry_ctx) catch |err| {
            server.setFailed(self.alloc, @errorName(err));
            return err;
        };
    }

    pub fn connectDeferredToolForAsk(self: *McpRuntime, tool_registry: tool_dispatch.Registry, name: []const u8, access: tool_mcp_runtime.Access, cancel: *std.atomic.Value(bool), telemetry_ctx: telemetry.Context) !void {
        const server_handles = try self.acquireServers();
        defer self.releaseServers(server_handles);
        if (!access.allowsTool(self.generation, name)) return error.McpAuthorityChanged;
        for (server_handles) |server| {
            if (tool_names.matchesServer(name, server.config.name)) {
                try self.connectDeferredServerForAsk(tool_registry, server.config.name, access, .tools, cancel, telemetry_ctx);
            }
        }
    }

    pub fn startDiscovery(self: *McpRuntime, tool_registry: tool_dispatch.Registry) void {
        self.startDiscoveryControlled(tool_registry, null);
    }

    fn startDiscoveryControlled(
        self: *McpRuntime,
        tool_registry: tool_dispatch.Registry,
        server_timeout: ?std.Io.Duration,
    ) void {
        self.tool_registry = tool_registry;
        if (self.discovery_state.cmpxchgStrong(.idle, .loading, .seq_cst, .seq_cst) != null) return;
        self.discovery_cancel_requested.store(false, .seq_cst);
        self.discovery_thread = io_mod.spawnThread(.{}, discoveryThreadMain, .{ self, tool_registry, server_timeout }) catch |err| {
            telemetry.log(.err, "mcp", .{}, "discovery thread failed to start: {s}", .{@errorName(err)});
            self.discovery_state.store(.complete, .seq_cst);
            return;
        };
    }

    pub fn isDiscovering(self: *const McpRuntime) bool {
        return self.discovery_state.load(.seq_cst) == .loading;
    }

    fn discoveryThreadMain(
        self: *McpRuntime,
        tool_registry: tool_dispatch.Registry,
        server_timeout: ?std.Io.Duration,
    ) void {
        self.connectAllControlled(
            tool_registry,
            &self.discovery_cancel_requested,
            server_timeout,
            .all,
            .{},
        );
        self.discovery_state.store(.complete, .seq_cst);
        ui_wake.notify();
    }

    fn connectAllControlled(
        self: *McpRuntime,
        _: tool_dispatch.Registry,
        cancel_requested: *std.atomic.Value(bool),
        server_timeout: ?std.Io.Duration,
        phase: startup_admission.Phase,
        telemetry_ctx: telemetry.Context,
    ) void {
        const used_tool_names = &self.tool_aliases;

        const server_handles = self.acquireServers() catch {
            telemetry.log(.err, "mcp", .{}, "startup batch could not retain servers", .{});
            return;
        };
        defer self.releaseServers(server_handles);
        const jobs = self.alloc.alloc(*McpServer, server_handles.len) catch {
            telemetry.log(.err, "mcp", .{}, "startup batch could not allocate server slots", .{});
            return;
        };
        defer mem_utils.free(self.alloc, jobs);
        var index_count: usize = 0;
        self.catalog_mutex.lockUncancelable(io_mod.getIo());
        for (server_handles) |server| {
            switch (startup_admission.decide(server.config.enabled, server.config.required, server.config.workspace_admission, phase)) {
                .connect => if (server.startup_state.cmpxchgStrong(.idle, .loading, .acq_rel, .acquire) == null) {
                    jobs[index_count] = server;
                    index_count += 1;
                },
                .disabled => server.state.store(.disabled, .release),
                .deferred => {},
            }
        }
        self.catalog_mutex.unlock(io_mod.getIo());
        defer {
            // Workers have joined before the batch releases its publication barrier.
            for (jobs[0..index_count]) |server| {
                if (server.startup_state.load(.acquire) != .complete) self.completeServerStartup(server);
            }
        }

        var batch = DiscoveryBatch{
            .runtime = self,
            .servers = jobs[0..index_count],
            .used_tool_names = used_tool_names,
            .cancel_requested = cancel_requested,
            .server_timeout = server_timeout,
            .phase = phase,
            .telemetry_ctx = telemetry_ctx,
        };
        batch.runAndJoin();
    }

    pub fn reloadCatalogs(self: *McpRuntime, cancel: *std.atomic.Value(bool)) !void {
        const servers = try self.acquireServers();
        defer self.releaseServers(servers);
        for (servers) |server| {
            if (server.isPublished() and server.state.load(.acquire) == .ready) server.reload_pending.store(true, .release);
        }
        defer for (servers) |server| server.reload_pending.store(false, .release);
        var batch = DiscoveryBatch{
            .runtime = self,
            .servers = servers,
            .used_tool_names = &self.tool_aliases,
            .cancel_requested = cancel,
            .server_timeout = null,
            .phase = .all,
            .mode = .reload_catalogs,
        };
        batch.runAndJoin();
        if (cancel.load(.acquire)) return error.Cancelled;
    }

    const DiscoveryBatch = struct {
        const Mode = enum {
            connect,
            reload_catalogs,
            refresh_tools,
        };

        runtime: *McpRuntime,
        servers: []const *McpServer,
        used_tool_names: *tool_names.Registry,
        cancel_requested: ?*std.atomic.Value(bool) = null,
        server_timeout: ?std.Io.Duration = null,
        phase: startup_admission.Phase = .all,
        telemetry_ctx: telemetry.Context = .{},
        mode: Mode = .connect,
        access: tool_mcp_runtime.Access = .unrestricted,
        next_index: std.atomic.Value(usize) = .init(0),

        fn runAndJoin(batch: *@This()) void {
            if (comptime builtin.single_threaded) {
                batch.run();
                return;
            }
            var workers: [7]std.Thread = undefined;
            var worker_count: usize = 0;
            defer for (workers[0..worker_count]) |worker| worker.join();
            for (0..@min(workers.len, batch.servers.len -| 1)) |_| {
                workers[worker_count] = io_mod.spawnThread(.{}, run, .{batch}) catch |err| {
                    telemetry.log(.warn, "mcp", batch.telemetry_ctx, "discovery worker unavailable; continuing with fewer workers err={s}", .{@errorName(err)});
                    break;
                };
                worker_count += 1;
            }
            batch.run();
        }

        fn isCancelled(batch: *const @This()) bool {
            const cancel = batch.cancel_requested orelse return false;
            return cancel.load(.acquire);
        }

        fn run(batch: *@This()) void {
            const self = batch.runtime;
            while (true) {
                if (batch.isCancelled()) return;
                const index = batch.next_index.fetchAdd(1, .monotonic);
                if (index >= batch.servers.len) return;
                const server = batch.servers[index];
                if (batch.isCancelled()) return;
                switch (batch.mode) {
                    .reload_catalogs => {
                        defer server.reload_pending.store(false, .release);
                        self.catalogRefresh(.{}).reload(server, batch.cancel_requested.?) catch |err| {
                            telemetry.log(.err, "mcp", .{}, "catalog reload failed server={s} err={s}", .{ server.config.name, @errorName(err) });
                        };
                        continue;
                    },
                    .refresh_tools => {
                        _ = self.catalogRefresh(batch.telemetry_ctx).refresh(
                            server,
                            null,
                            batch.cancel_requested,
                            batch.access,
                        ) catch |err| {
                            telemetry.log(
                                .err,
                                "mcp",
                                batch.telemetry_ctx,
                                "tool cache refresh check failed server={s} err={s}",
                                .{ server.config.name, @errorName(err) },
                            );
                        };
                        continue;
                    },
                    .connect => {},
                }
                if (server.startup_state.load(.acquire) == .complete) continue;
                switch (startup_admission.decide(
                    server.config.enabled,
                    server.config.required,
                    server.config.workspace_admission,
                    batch.phase,
                )) {
                    .disabled => {
                        telemetry.log(
                            .warn,
                            "mcp",
                            .{},
                            "skipped disabled server {s}",
                            .{server.config.name},
                        );
                        continue;
                    },
                    .deferred => continue,
                    .connect => {},
                }
                server.connection_lock.lockUncancelable(io_mod.getIo());
                defer server.connection_lock.unlock(io_mod.getIo());
                defer self.completeServerStartup(server);
                connectServerCancellable(
                    self,
                    server,
                    batch.used_tool_names,
                    batch.cancel_requested.?,
                    batch.server_timeout,
                    batch.telemetry_ctx,
                ) catch |err| {
                    if (batch.isCancelled()) return;
                    telemetry.log(
                        .err,
                        "mcp",
                        .{},
                        "connection failed for server {s}: {s}",
                        .{
                            server.config.name,
                            @errorName(err),
                        },
                    );
                    if (server.last_error == null) {
                        server.setFailed(self.alloc, @errorName(err));
                    } else {
                        server.state.store(.failed, .release);
                    }
                };
            }
        }
    };

    /// Uses locale only for browser callback presentation, never OAuth payloads.
    pub fn authenticateServerLocalized(
        self: *McpRuntime,
        locale: i18n.Locale,
        name: []const u8,
        open_ctx: ?*anyopaque,
        open_url: mcp_auth.OpenUrlFn,
    ) !mcp_auth.AuthenticationResult {
        return self.authenticateServerControlledLocalized(
            locale,
            name,
            open_ctx,
            open_url,
            null,
        );
    }

    /// The caller captures locale with the authentication operation's lifetime.
    pub fn authenticateServerControlledLocalized(
        self: *McpRuntime,
        locale: i18n.Locale,
        name: []const u8,
        open_ctx: ?*anyopaque,
        open_url: mcp_auth.OpenUrlFn,
        cancel_flag: ?*const std.atomic.Value(bool),
    ) !mcp_auth.AuthenticationResult {
        const server = try self.authenticationServer(name);
        defer server.lifetime.release(io_mod.getIo());
        return server_auth.authenticateLocalized(self.alloc, locale, server, open_ctx, open_url, cancel_flag);
    }

    pub fn reconnectAuthenticatedServer(self: *McpRuntime, name: []const u8, cancel: ?*std.atomic.Value(bool)) !void {
        const server = try self.authenticationServer(name);
        defer server.lifetime.release(io_mod.getIo());
        const deadline = startupDeadline(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake), server.config.startup_timeout_ms, null);
        return self.lifecycle().reconnectRemote(server, deadline, cancel, .negotiate);
    }

    pub fn validateAuthenticationServer(self: *McpRuntime, name: []const u8) !void {
        const server = try self.authenticationServer(name);
        server.lifetime.release(io_mod.getIo());
    }

    fn authenticationServer(self: *McpRuntime, name: []const u8) !*McpServer {
        const server = self.acquireServer(name) orelse return error.McpServerNotFound;
        errdefer server.lifetime.release(io_mod.getIo());
        if (!server.isPublished()) return error.McpDiscoveryInProgress;
        if (server.config.transport == .stdio) return error.McpAuthenticationNotRemote;
        if (server.config.source == .workspace and
            server.config.workspace_admission != .approved)
        {
            return error.McpWorkspaceApprovalRequired;
        }
        return server;
    }

    pub const LogoutResult = server_auth.LogoutResult;
    pub fn logoutServer(self: *McpRuntime, name: []const u8) !LogoutResult {
        const server = self.acquireServer(name) orelse return error.McpServerNotFound;
        defer server.lifetime.release(io_mod.getIo());
        defer self.replayLogoutFencedLegacyUrlCompletions(server.config.name);
        return server_auth.logout(self.alloc, &self.catalog_mutex, &self.completions, server);
    }

    fn bindingForTool(self: *const McpRuntime, server: *const McpServer, tool: McpTool) tool_mcp_runtime.Binding {
        return bindingForSnapshot(self.generation, server, tool);
    }

    /// Returns a retained server; the caller releases its lifetime after all I/O.
    fn acquireServer(self: *McpRuntime, name: []const u8) ?*McpServer {
        self.server_mutex.lockSharedUncancelable(io_mod.getIo());
        defer self.server_mutex.unlockShared(io_mod.getIo());
        const server = self.findServer(name) orelse return null;
        return if (server.lifetime.acquire(io_mod.getIo())) server else null;
    }

    fn acquireServers(self: *McpRuntime) Allocator.Error![]*McpServer {
        self.server_mutex.lockSharedUncancelable(io_mod.getIo());
        defer self.server_mutex.unlockShared(io_mod.getIo());
        var servers: std.ArrayList(*McpServer) = .empty;
        errdefer servers.deinit(self.alloc);
        try servers.ensureTotalCapacity(self.alloc, self.servers.items.len);
        for (self.servers.items) |server| {
            if (server.lifetime.acquire(io_mod.getIo())) servers.appendAssumeCapacity(server);
        }
        return servers.toOwnedSlice(self.alloc) catch |err| {
            for (servers.items) |server| server.lifetime.release(io_mod.getIo());
            return err;
        };
    }

    fn releaseServers(self: *McpRuntime, servers: []const *McpServer) void {
        for (servers) |server| server.lifetime.release(io_mod.getIo());
        mem_utils.free(self.alloc, servers);
    }

    fn findServer(self: *McpRuntime, name: []const u8) ?*McpServer {
        for (self.servers.items) |server| {
            if (std.mem.eql(u8, server.config.name, name)) return server;
        }
        return null;
    }

    fn lookupTool(self: *McpRuntime, name: []const u8) ?struct { server: *McpServer, tool: McpTool } {
        for (self.servers.items) |server| {
            if (!server.isPublished() or server.state.load(.acquire) != .ready) continue;
            if (!tool_catalog.serverCatalogAvailable(server)) continue;
            for (server.tool_catalog.tools.items) |tool| {
                if (std.mem.eql(u8, tool.prefixed_name, name)) {
                    return .{ .server = server, .tool = tool };
                }
            }
        }
        return null;
    }

    fn lookupCallableTool(self: *McpRuntime, name: []const u8) ?struct { server: *McpServer, tool: McpTool } {
        for (self.servers.items) |server| {
            if (!server.isPublished() or (server.state.load(.acquire) != .ready and server.state.load(.acquire) != .failed)) continue;
            if (!tool_catalog.serverCatalogAvailable(server)) continue;
            for (server.tool_catalog.tools.items) |tool| {
                if (std.mem.eql(u8, tool.prefixed_name, name)) {
                    return .{ .server = server, .tool = tool };
                }
            }
        }
        return null;
    }

    fn refreshAllToolCatalogs(
        self: *McpRuntime,
        cancel_flag: ?*std.atomic.Value(bool),
        access: *const OperationAccessGuard,
        server_filter: ?[]const u8,
        telemetry_ctx: telemetry.Context,
    ) void {
        const server_handles = self.acquireServers() catch |err| {
            telemetry.log(.err, "mcp", .{}, "tool refresh could not retain servers err={s}", .{@errorName(err)});
            return;
        };
        defer self.releaseServers(server_handles);
        if (server_handles.len == 0) return;

        var eligible: std.ArrayList(*McpServer) = .empty;
        defer eligible.deinit(self.alloc);
        eligible.ensureTotalCapacity(self.alloc, server_handles.len) catch {
            for (server_handles) |server| {
                if (cancel_flag) |cancel| if (cancel.load(.acquire)) return;
                if (server_filter) |name| {
                    if (!std.mem.eql(u8, server.config.name, name)) continue;
                }
                if (!access.allows(.{ .tool_server = server.config.name })) {
                    continue;
                }
                _ = self.catalogRefresh(telemetry_ctx).refresh(
                    server,
                    null,
                    cancel_flag,
                    access.access,
                ) catch |err| {
                    telemetry.log(
                        .err,
                        "mcp",
                        telemetry_ctx,
                        "tool cache refresh check failed server={s} err={s}",
                        .{ server.config.name, @errorName(err) },
                    );
                };
            }
            return;
        };
        for (server_handles) |server| {
            if (server_filter) |name| {
                if (!std.mem.eql(u8, server.config.name, name)) continue;
            }
            if (!access.allows(.{ .tool_server = server.config.name })) {
                continue;
            }
            eligible.appendAssumeCapacity(server);
        }
        if (eligible.items.len == 0) return;

        var batch = DiscoveryBatch{
            .runtime = self,
            .servers = eligible.items,
            .used_tool_names = &self.tool_aliases,
            .cancel_requested = cancel_flag,
            .telemetry_ctx = telemetry_ctx,
            .mode = .refresh_tools,
            .access = access.access,
        };
        batch.runAndJoin();
    }

    fn refreshToolCatalogForName(
        self: *McpRuntime,
        name: []const u8,
        deadline: std.Io.Clock.Timestamp,
        cancel_flag: ?*std.atomic.Value(bool),
        access: tool_mcp_runtime.Access,
        telemetry_ctx: telemetry.Context,
    ) !void {
        try lockRwSharedUntil(&self.catalog_mutex, deadline, cancel_flag);
        var matched_server: ?*McpServer = null;
        for (self.servers.items) |server| {
            if (!server.isPublished()) continue;
            for (server.tool_catalog.tools.items) |tool| {
                if (std.mem.eql(u8, tool.prefixed_name, name)) {
                    if (server.lifetime.acquire(io_mod.getIo())) matched_server = server;
                    break;
                }
            }
            if (matched_server != null) break;
        }
        self.catalog_mutex.unlockShared(io_mod.getIo());
        const server = matched_server orelse return;
        defer server.lifetime.release(io_mod.getIo());
        _ = try self.catalogRefresh(telemetry_ctx).refresh(server, deadline, cancel_flag, access);
    }

    pub fn hasTool(self: *McpRuntime, name: []const u8) bool {
        return self.hasToolWithAccess(name, .unrestricted);
    }

    pub fn hasToolWithAccess(
        self: *McpRuntime,
        name: []const u8,
        access: tool_mcp_runtime.Access,
    ) bool {
        var operation_access = OperationAccessGuard.init(
            self.alloc,
            access,
            self.generation,
        ) catch |err| {
            telemetry.log(.err, "mcp", .{}, "tool availability authority initialization failed err={s}", .{@errorName(err)});
            return false;
        };
        defer operation_access.deinit();
        operation_access.authorize(.{ .tool = name }) catch return false;
        self.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
        const available = self.lookupCallableTool(name) != null;
        self.catalog_mutex.unlockShared(io_mod.getIo());
        if (!available) return false;
        operation_access.refresh() catch |err| {
            telemetry.log(.warn, "mcp", .{}, "tool availability authority refresh failed err={s}", .{@errorName(err)});
            return false;
        };
        operation_access.authorize(.{ .tool = name }) catch return false;
        return true;
    }

    /// Returns owned names for every currently ready tool not revoked by policy.
    pub fn snapshotToolNames(
        self: *McpRuntime,
        alloc: Allocator,
        permission_rules: types.PermissionRuleSet,
    ) ![][]u8 {
        self.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
        defer self.catalog_mutex.unlockShared(io_mod.getIo());
        var names: std.ArrayList([]u8) = .empty;
        errdefer {
            for (names.items) |name| mem_utils.free(alloc, name);
            names.deinit(alloc);
        }
        for (self.servers.items) |server| {
            if (!server.isPublished() or server.state.load(.acquire) != .ready) continue;
            if (!tool_catalog.serverCatalogAvailable(server)) continue;
            for (server.tool_catalog.tools.items) |tool| {
                if (permissions.rulesDenyAllTargetsForPermission(
                    permission_rules,
                    tool.prefixed_name,
                )) continue;
                try names.append(alloc, try mem_utils.dupe(alloc, tool.prefixed_name));
            }
        }
        return names.toOwnedSlice(alloc);
    }

    pub fn snapshotAccessView(
        self: *McpRuntime,
        alloc: Allocator,
        owner_id: []const u8,
        parent_id: []const u8,
        permission_rules: types.PermissionRuleSet,
        features_visible: bool,
    ) !access_policy.View {
        const owned_owner = try mem_utils.dupe(alloc, owner_id);
        errdefer mem_utils.free(alloc, owned_owner);
        const owned_parent = try mem_utils.dupe(alloc, parent_id);
        errdefer mem_utils.free(alloc, owned_parent);
        var servers: std.ArrayList(access_policy.ServerIdentity) = .empty;
        errdefer {
            for (servers.items) |*server| server.deinit(alloc);
            servers.deinit(alloc);
        }
        var tools: std.ArrayList(access_policy.ToolIdentity) = .empty;
        errdefer {
            for (tools.items) |*tool| tool.deinit(alloc);
            tools.deinit(alloc);
        }
        self.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
        defer self.catalog_mutex.unlockShared(io_mod.getIo());
        for (self.servers.items) |server| {
            if (!server.isPublished() or server.state.load(.acquire) != .ready) continue;
            const first_tool = tools.items.len;
            if (tool_catalog.serverCatalogAvailable(server)) {
                for (server.tool_catalog.tools.items) |tool| {
                    if (permissions.rulesDenyAllTargetsForPermission(
                        permission_rules,
                        tool.prefixed_name,
                    )) continue;
                    const name = try mem_utils.dupe(alloc, tool.prefixed_name);
                    const tool_server_name = mem_utils.dupe(alloc, server.config.name) catch |err| {
                        mem_utils.free(alloc, name);
                        return err;
                    };
                    tools.append(alloc, .{
                        .name = name,
                        .server_name = tool_server_name,
                    }) catch |err| {
                        mem_utils.free(alloc, name);
                        mem_utils.free(alloc, tool_server_name);
                        return err;
                    };
                }
            }
            const admits_tools = tools.items.len != first_tool;
            const admits_features = features_visible and server.capabilities.exposesFeatures();
            if (!admits_tools and !admits_features) continue;
            const server_name = try mem_utils.dupe(alloc, server.config.name);
            servers.append(alloc, .{
                .name = server_name,
                .source = server.config.source,
                .scope = server.config.scope,
                .connection_generation = server.connection_generation,
                .catalog_generation = server.catalog_generation,
                .auth_generation = server.auth_generation.load(.acquire),
            }) catch |err| {
                mem_utils.free(alloc, server_name);
                return err;
            };
        }
        const owned_servers = try servers.toOwnedSlice(alloc);
        errdefer {
            for (owned_servers) |*server| server.deinit(alloc);
            mem_utils.free(alloc, owned_servers);
        }
        const owned_tools = try tools.toOwnedSlice(alloc);
        return .{
            .runtime_generation = self.generation,
            .owner_id = owned_owner,
            .parent_id = owned_parent,
            .features_visible = features_visible,
            .servers = owned_servers,
            .tools = owned_tools,
        };
    }

    /// Copies only published definitions. Does not connect or refresh a server.
    pub fn snapshotToolDefinition(self: *McpRuntime, alloc: Allocator, name: []const u8, known: tool_mcp_runtime.Binding, permission_rules: types.PermissionRuleSet, limits: context_limits.Values, access: tool_mcp_runtime.Access) !tool_mcp_runtime.DefinitionSnapshot {
        if (self.retiring.load(.acquire)) return .unavailable;
        var guard = OperationAccessGuard.init(self.alloc, access, self.generation) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return .unavailable,
        };
        defer guard.deinit();
        guard.authorize(.{ .tool = name }) catch return .unavailable;
        const result: tool_mcp_runtime.DefinitionSnapshot = result: {
            self.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
            defer self.catalog_mutex.unlockShared(io_mod.getIo());
            const match = self.lookupTool(name) orelse break :result .unavailable;
            if (permissions.rulesDenyAllTargetsForPermission(permission_rules, name)) break :result .unavailable;
            if (match.server.tool_subscription) |subscription| if (subscription.hasInvalidation()) break :result .unavailable;
            const current = self.bindingForTool(match.server, match.tool);
            if (std.meta.eql(known, current)) break :result .current;
            var projection = try selected_schema.project(alloc, match.tool, match.server.instructions, limits);
            errdefer projection.deinit(alloc);
            if (projection == .rejected) {
                projection.deinit(alloc);
                telemetry.log(.err, "mcp", .{}, "selected tool schema unavailable because of its context limit tool={s}", .{name});
                break :result .unavailable;
            }
            const owned_name = try mem_utils.dupe(alloc, name);
            if (projection.selected.notice) |notice| mem_utils.free(alloc, notice);
            break :result .{ .updated = .{ .name = owned_name, .schema_json = projection.selected.model_output, .mcp_binding = current } };
        };
        guard.refreshAndAuthorize(.{ .tool = name }) catch |err| {
            if (result == .updated) result.updated.deinit(alloc);
            if (err == error.OutOfMemory) return err;
            return .unavailable;
        };
        return result;
    }

    pub fn toolSchemaJsonByNameWithAccess(
        self: *McpRuntime,
        alloc: Allocator,
        name: []const u8,
        permission_rules: types.PermissionRuleSet,
        limits: context_limits.Values,
        access: tool_mcp_runtime.Access,
        cancel_flag: ?*std.atomic.Value(bool),
        telemetry_ctx: telemetry.Context,
    ) !?tool_mcp_runtime.ToolSchemaResult {
        var span = telemetry.startSpan("reirin.mcp.discover", telemetry_ctx, .client);
        defer span.end();
        span.attr("reirin.mcp.method", "tools/list");
        span.attr("reirin.mcp.tool", name);
        errdefer |err| span.fail(@errorName(err));
        if (cancel_flag) |cancel| if (cancel.load(.acquire)) return error.Cancelled;
        var operation_access = try OperationAccessGuard.init(
            self.alloc,
            access,
            self.generation,
        );
        defer operation_access.deinit();
        try operation_access.authorize(.{ .tool = name });
        const deadline = self.catalogOperationDeadline(
            name,
            std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake),
        );
        try self.refreshToolCatalogForName(name, deadline, cancel_flag, access, span.context());
        try operation_access.refresh();
        try operation_access.authorize(.{ .tool = name });
        var result = result: {
            self.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
            defer self.catalog_mutex.unlockShared(io_mod.getIo());
            if (self.lookupTool(name)) |match| {
                const auth_witness = catalogAuthWitness(match.server);
                if (permissions.rulesDenyAllTargetsForPermission(permission_rules, match.tool.prefixed_name)) break :result null;
                var projection = try selected_schema.project(alloc, match.tool, match.server.instructions, limits);
                errdefer projection.deinit(alloc);
                if (projection == .selected) projection.selected.mcp_binding = self.bindingForTool(match.server, match.tool);
                try validateCatalogAuthWitness(match.server, auth_witness);
                break :result projection;
            }
            break :result null;
        };
        errdefer if (result) |*owned| owned.deinit(alloc);
        try operation_access.refreshAndAuthorize(.{ .tool = name });
        if (cancel_flag) |cancel| if (cancel.load(.acquire)) return error.Cancelled;
        return result;
    }

    pub fn searchTools(
        self: *McpRuntime,
        alloc: Allocator,
        query: []const u8,
        limit: usize,
        permission_rules: types.PermissionRuleSet,
        limits: context_limits.Values,
        access: tool_mcp_runtime.Access,
    ) !tool_mcp_runtime.SearchResult {
        const prepared_query = try lexical_relevance.prepare(query);
        return self.searchToolsPrepared(
            alloc,
            .{
                .query = &prepared_query,
                .kind = .mcp,
                .limit = @min(
                    if (limit == 0) default_mcp_search_limit else limit,
                    max_mcp_search_limit,
                ),
            },
            permission_rules,
            limits,
            access,
            null,
            .{},
        );
    }

    pub fn searchToolsPrepared(
        self: *McpRuntime,
        alloc: Allocator,
        request: capability_retrieval.Request,
        permission_rules: types.PermissionRuleSet,
        limits: context_limits.Values,
        access: tool_mcp_runtime.Access,
        cancel_flag: ?*std.atomic.Value(bool),
        telemetry_ctx: telemetry.Context,
    ) !tool_mcp_runtime.SearchResult {
        var span = telemetry.startSpan("reirin.mcp.discover", telemetry_ctx, .client);
        defer span.end();
        span.attr("reirin.mcp.method", "tools/list");
        span.attr("reirin.mcp.server", request.server);
        errdefer |err| span.fail(@errorName(err));
        const server_handles = try self.acquireServers();
        defer self.releaseServers(server_handles);
        if (cancel_flag) |cancel| if (cancel.load(.acquire)) return error.Cancelled;
        if (self.isDiscovering()) {
            self.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
            const available = for (server_handles) |server| {
                if (server.isPublished() and server.state.load(.acquire) == .ready and tool_catalog.serverCatalogAvailable(server)) break true;
            } else false;
            self.catalog_mutex.unlockShared(io_mod.getIo());
            if (!available) return .{ .model_output = try mem_utils.dupe(alloc, "{\"tools\":[],\"count\":0,\"state\":\"discovering\",\"retryable\":true}") };
        }
        var operation_access = try OperationAccessGuard.init(
            self.alloc,
            access,
            self.generation,
        );
        defer operation_access.deinit();
        self.refreshAllToolCatalogs(cancel_flag, &operation_access, request.server, span.context());
        try operation_access.refresh();
        var result = result: {
            self.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
            defer self.catalog_mutex.unlockShared(io_mod.getIo());
            break :result try tool_search.search(alloc, self.generation, server_handles, request, permission_rules, limits, &operation_access);
        };
        errdefer result.deinit(alloc);
        try operation_access.refresh();
        if (cancel_flag) |cancel| if (cancel.load(.acquire)) return error.Cancelled;
        return result;
    }

    pub fn callToolByName(self: *McpRuntime, arena: Allocator, name: []const u8, arguments_json: []const u8, max_tool_result_bytes: usize) !?tool_mcp_runtime.CallResult {
        return self.callToolByNameWithOptions(
            arena,
            name,
            arguments_json,
            max_tool_result_bytes,
            .{},
        );
    }

    /// Captures only continuation identity while holding the catalog lock.
    /// Callers perform all transport writes and user waiting after this
    /// returns; no runtime-owned pointer escapes the lock.
    pub fn inputIdentityWitness(
        self: *McpRuntime,
        server_name: []const u8,
    ) ?tool_mcp_runtime.InputIdentityWitness {
        if (self.retiring.load(.acquire)) return null;
        self.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
        defer self.catalog_mutex.unlockShared(io_mod.getIo());
        const server = self.findServer(server_name) orelse return null;
        if (!server.isPublished() or server.state.load(.acquire) != .ready) return null;
        return .{
            .runtime_generation = self.completions.runtime_generation,
            .connection_generation = server.connection_generation,
            .client_generation = if (server.dispatcher) |dispatcher|
                dispatcher.connectionGeneration()
            else
                server.connection_generation,
            .catalog_generation = server.catalog_generation,
            .auth_generation = server.auth_generation.load(.acquire),
        };
    }

    pub fn validateToolArgumentsByNameWithAccess(
        self: *McpRuntime,
        arena: Allocator,
        name: []const u8,
        arguments_json: []const u8,
        access: tool_mcp_runtime.Access,
    ) !tool_mcp_runtime.ValidationResult {
        var operation_access = try OperationAccessGuard.init(
            self.alloc,
            access,
            self.generation,
        );
        defer operation_access.deinit();
        try operation_access.authorize(.{ .tool = name });
        const result = result: {
            self.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
            defer self.catalog_mutex.unlockShared(io_mod.getIo());
            if (self.lookupCallableTool(name) == null) break :result @as(tool_mcp_runtime.ValidationResult, .not_available);
            tools_feature.validateArguments(arena, arguments_json, .{}) catch |err| {
                break :result @as(tool_mcp_runtime.ValidationResult, .{
                    .invalid = try std.fmt.allocPrint(arena, "Invalid arguments for MCP tool {s}: {s}", .{ name, @errorName(err) }),
                });
            };
            break :result @as(tool_mcp_runtime.ValidationResult, .{ .valid = self.generation });
        };
        try operation_access.refreshAndAuthorize(.{ .tool = name });
        return result;
    }

    pub fn callToolByNameWithOptions(
        self: *McpRuntime,
        arena: Allocator,
        name: []const u8,
        arguments_json: []const u8,
        max_tool_result_bytes: usize,
        options: tool_mcp_runtime.CallOptions,
    ) !?tool_mcp_runtime.CallResult {
        if (options.expected_binding) |binding| {
            if (binding.runtime_generation != self.generation) return error.McpAdvertisedToolChanged;
        }
        if (options.expected_runtime_generation) |expected| {
            if (expected != self.generation) return error.McpAuthorityChanged;
        }
        var operation_access = try OperationAccessGuard.init(
            self.alloc,
            options.access,
            self.generation,
        );
        defer operation_access.deinit();
        try operation_access.authorize(.{ .tool = name });
        const deadline = self.catalogOperationDeadline(
            name,
            std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake),
        );
        try self.refreshToolCatalogForName(
            name,
            deadline,
            options.cancel_flag,
            options.access,
            options.telemetry_ctx,
        );
        try operation_access.refresh();
        try operation_access.authorize(.{ .tool = name });
        try lockRwSharedUntil(&self.catalog_mutex, deadline, options.cancel_flag);
        var catalog_locked = true;
        defer if (catalog_locked) self.catalog_mutex.unlockShared(io_mod.getIo());
        const match = self.lookupCallableTool(name) orelse {
            self.catalog_mutex.unlockShared(io_mod.getIo());
            catalog_locked = false;
            if (options.expected_binding != null) return error.McpAdvertisedToolChanged;
            return null;
        };
        if (options.expected_binding) |binding| {
            if (!binding.sameDefinition(self.bindingForTool(match.server, match.tool))) return error.McpAdvertisedToolChanged;
        }
        if (!match.server.lifetime.acquire(io_mod.getIo())) return error.McpToolCatalogChanged;
        defer match.server.lifetime.release(io_mod.getIo());
        var snapshot = try ToolCallSnapshot.init(arena, match.server, &match.tool);
        self.catalog_mutex.unlockShared(io_mod.getIo());
        catalog_locked = false;
        defer snapshot.deinit(arena);

        try tools_feature.validateArguments(arena, arguments_json, .{});

        return try self.toolOperations(options.telemetry_ctx).callToolFromSnapshot(
            arena,
            match.server,
            &snapshot,
            arguments_json,
            max_tool_result_bytes,
            options,
            0,
            null,
        );
    }

    fn catalogOperationDeadline(
        self: *McpRuntime,
        name: []const u8,
        operation_started: std.Io.Clock.Timestamp,
    ) std.Io.Clock.Timestamp {
        const server_name = self.tool_aliases.serverName(name);
        self.server_mutex.lockSharedUncancelable(io_mod.getIo());
        defer self.server_mutex.unlockShared(io_mod.getIo());
        const timeout_ms = if (server_name) |owner| timeout: {
            for (self.servers.items) |server| {
                if (std.mem.eql(u8, server.config.name, owner)) break :timeout server.config.operation_timeout_ms;
            }
            break :timeout mcp_contract.default_operation_timeout_ms;
        } else mcp_contract.default_operation_timeout_ms;
        return operation_started.addDuration(.{ .clock = .awake, .raw = .fromMilliseconds(timeout_ms) });
    }

    pub fn loadStoredCredentialsForHealthSnapshot(self: *McpRuntime) !void {
        const server_handles = try self.acquireServers();
        defer self.releaseServers(server_handles);
        if (self.discovery_state.load(.acquire) != .idle) {
            return error.McpDiscoveryInProgress;
        }
        for (server_handles) |server| {
            try server_auth.loadStoredCredentials(self.alloc, server, .{
                .lifecycle_cancel_flag = server.cancellation(),
            });
        }
    }

    /// Returns owned semantic health text without changing model or protocol data.
    pub fn listServersAndToolsText(self: *McpRuntime, alloc: Allocator) !LocalizedText {
        var snapshot = try self.snapshotHealth(alloc, operation_control.monotonicMillis(io_mod.getIo()));
        defer snapshot.deinit(alloc);
        return health.healthText(alloc, snapshot);
    }

    /// Direct terminal boundary for callers that need already-rendered bytes.
    pub fn listServersAndToolsLocalized(self: *McpRuntime, alloc: Allocator, locale: i18n.Locale) ![]u8 {
        const presentation = try self.listServersAndToolsText(alloc);
        defer presentation.deinit(alloc);
        return presentation.render(alloc, locale);
    }

    pub fn listResources(
        self: *McpRuntime,
        alloc: Allocator,
        server_name: []const u8,
        include_templates: bool,
        cancel_flag: ?*std.atomic.Value(bool),
        access: tool_mcp_runtime.Access,
    ) !ResourceCatalogResult {
        return self.listResourcesWithContext(alloc, server_name, include_templates, cancel_flag, access, .{});
    }

    fn listResourcesWithContext(
        self: *McpRuntime,
        alloc: Allocator,
        server_name: []const u8,
        include_templates: bool,
        cancel_flag: ?*std.atomic.Value(bool),
        access: tool_mcp_runtime.Access,
        telemetry_ctx: telemetry.Context,
    ) !ResourceCatalogResult {
        const target = try self.admitFeatureServer(server_name, access, cancel_flag);
        defer target.release();
        return feature_operations.listResources(self.featureCatalogs(telemetry_ctx), alloc, target.server, target.deadline, include_templates, cancel_flag, access);
    }

    pub fn listPrompts(
        self: *McpRuntime,
        alloc: Allocator,
        server_name: []const u8,
        cancel_flag: ?*std.atomic.Value(bool),
        access: tool_mcp_runtime.Access,
    ) !PromptCatalogResult {
        return self.listPromptsWithContext(alloc, server_name, cancel_flag, access, .{});
    }

    fn listPromptsWithContext(
        self: *McpRuntime,
        alloc: Allocator,
        server_name: []const u8,
        cancel_flag: ?*std.atomic.Value(bool),
        access: tool_mcp_runtime.Access,
        telemetry_ctx: telemetry.Context,
    ) !PromptCatalogResult {
        const target = try self.admitFeatureServer(server_name, access, cancel_flag);
        defer target.release();
        return feature_operations.listPrompts(self.featureCatalogs(telemetry_ctx), alloc, target.server, target.deadline, cancel_flag, access);
    }

    pub fn readResource(
        self: *McpRuntime,
        alloc: Allocator,
        server_name: []const u8,
        uri: []const u8,
        options: FeatureCallOptions,
    ) !ResourceReadResult {
        const target = try self.admitFeatureServer(server_name, options.access, options.cancel_flag);
        defer target.release();
        return feature_operations.readResource(self.featureCatalogs(options.telemetry_ctx), alloc, target.server, target.deadline, uri, options);
    }

    pub fn getPrompt(
        self: *McpRuntime,
        alloc: Allocator,
        server_name: []const u8,
        name: []const u8,
        arguments_json: []const u8,
        options: FeatureCallOptions,
    ) !PromptGetResult {
        const target = try self.admitFeatureServer(server_name, options.access, options.cancel_flag);
        defer target.release();
        return feature_operations.getPrompt(self.featureCatalogs(options.telemetry_ctx), alloc, target.server, target.deadline, name, arguments_json, options);
    }

    pub fn completePromptArgument(
        self: *McpRuntime,
        alloc: Allocator,
        server_name: []const u8,
        prompt_name: []const u8,
        argument: completion_feature.Argument,
        context_arguments: []const completion_feature.Argument,
        cancel_flag: ?*std.atomic.Value(bool),
        access: tool_mcp_runtime.Access,
    ) !CompletionResult {
        return self.completeFeatureArgument(
            alloc,
            server_name,
            .{ .prompt = prompt_name },
            argument,
            context_arguments,
            cancel_flag,
            access,
            .{},
        );
    }

    pub fn completeResourceTemplateArgument(
        self: *McpRuntime,
        alloc: Allocator,
        server_name: []const u8,
        uri_template: []const u8,
        argument: completion_feature.Argument,
        context_arguments: []const completion_feature.Argument,
        cancel_flag: ?*std.atomic.Value(bool),
        access: tool_mcp_runtime.Access,
    ) !CompletionResult {
        return self.completeFeatureArgument(
            alloc,
            server_name,
            .{ .resource_template = uri_template },
            argument,
            context_arguments,
            cancel_flag,
            access,
            .{},
        );
    }

    fn completeFeatureArgument(
        self: *McpRuntime,
        alloc: Allocator,
        server_name: []const u8,
        reference: completion_feature.Reference,
        argument: completion_feature.Argument,
        context_arguments: []const completion_feature.Argument,
        cancel_flag: ?*std.atomic.Value(bool),
        access: tool_mcp_runtime.Access,
        telemetry_ctx: telemetry.Context,
    ) !CompletionResult {
        const target = try self.admitFeatureServer(server_name, access, cancel_flag);
        defer target.release();
        return feature_operations.completeFeatureArgument(self.featureCatalogs(telemetry_ctx), alloc, target.server, target.deadline, reference, argument, context_arguments, cancel_flag, access);
    }

    const FeatureTarget = struct {
        server: *McpServer,
        deadline: std.Io.Clock.Timestamp,

        fn release(self: FeatureTarget) void {
            self.server.lifetime.release(io_mod.getIo());
        }
    };

    /// Authorizes the feature server, retains it, and waits for its startup within the operation deadline.
    fn admitFeatureServer(
        self: *McpRuntime,
        server_name: []const u8,
        access: tool_mcp_runtime.Access,
        cancel_flag: ?*std.atomic.Value(bool),
    ) !FeatureTarget {
        var operation_access = try OperationAccessGuard.init(
            self.alloc,
            access,
            self.generation,
        );
        defer operation_access.deinit();
        try operation_access.authorize(.{ .feature_server = server_name });
        const server = self.acquireServer(server_name) orelse return error.McpServerNotFound;
        errdefer server.lifetime.release(io_mod.getIo());
        const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
            .clock = .awake,
            .raw = .fromMilliseconds(server.config.operation_timeout_ms),
        });
        try awaitFeatureServer(self, server, deadline, cancel_flag);
        return .{ .server = server, .deadline = deadline };
    }

    pub fn callFeatureForModel(
        self: *McpRuntime,
        alloc: Allocator,
        request: tool_mcp_runtime.FeatureRequest,
        options: tool_mcp_runtime.FeatureCallOptions,
    ) !tool_mcp_runtime.FeatureResult {
        var operation_access = try OperationAccessGuard.init(
            self.alloc,
            options.access,
            self.generation,
        );
        defer operation_access.deinit();
        try operation_access.authorize(.{ .feature_server = request.server_name });
        var images: []types.ToolImage = &.{};
        errdefer types.freeToolImages(alloc, images);
        const model_output = self.renderFeatureModelOutput(
            alloc,
            request,
            options,
            &images,
        ) catch |err| switch (err) {
            // A server that never advertised resources or prompts has not
            // failed; the feature is simply absent. Tell the model instead of
            // surfacing a tool execution failure.
            error.McpResourcesUnsupported, error.McpPromptsUnsupported => try renderUnsupportedForModel(
                alloc,
                request.action,
                request.server_name,
            ),
            else => return err,
        };
        errdefer mem_utils.free(alloc, model_output);
        if (model_output.len > options.output_limit_bytes) {
            return error.McpFeatureOutputLimitExceeded;
        }
        try operation_access.refresh();
        try operation_access.authorize(.{ .feature_server = request.server_name });
        return .{ .model_output = model_output, .images = images };
    }

    fn renderFeatureModelOutput(
        self: *McpRuntime,
        alloc: Allocator,
        request: tool_mcp_runtime.FeatureRequest,
        options: tool_mcp_runtime.FeatureCallOptions,
        images: *[]types.ToolImage,
    ) ![]u8 {
        return switch (request.action) {
            .resource_list, .resource_templates => output: {
                var result = try self.listResourcesWithContext(
                    alloc,
                    request.server_name,
                    request.action == .resource_templates,
                    options.cancel_flag,
                    options.access,
                    options.telemetry_ctx,
                );
                defer result.deinit(alloc);
                break :output try renderResourceCatalogForModel(
                    alloc,
                    request.action,
                    request.server_name,
                    result,
                );
            },
            .resource_read => output: {
                var protocol_diagnostic: ?[]u8 = null;
                defer if (protocol_diagnostic) |diagnostic| mem_utils.free(alloc, diagnostic);
                var result = self.readResource(
                    alloc,
                    request.server_name,
                    request.identity,
                    .{
                        .telemetry_ctx = options.telemetry_ctx,
                        .cancel_flag = options.cancel_flag,
                        .input_responder = options.input_responder,
                        .access = options.access,
                        .protocol_diagnostic = &protocol_diagnostic,
                    },
                ) catch |err| {
                    if (err == error.McpProtocolError) {
                        if (protocol_diagnostic) |diagnostic| {
                            protocol_diagnostic = null;
                            break :output diagnostic;
                        }
                    }
                    return err;
                };
                defer result.deinit(alloc);
                images.* = try feature_result.resourceImages(alloc, result);
                break :output try renderResourceReadForModel(alloc, result);
            },
            .prompt_list => output: {
                var result = try self.listPromptsWithContext(
                    alloc,
                    request.server_name,
                    options.cancel_flag,
                    options.access,
                    options.telemetry_ctx,
                );
                defer result.deinit(alloc);
                break :output try renderPromptCatalogForModel(
                    alloc,
                    request.server_name,
                    result,
                );
            },
            .prompt_get => output: {
                var protocol_diagnostic: ?[]u8 = null;
                defer if (protocol_diagnostic) |diagnostic| mem_utils.free(alloc, diagnostic);
                var result = self.getPrompt(
                    alloc,
                    request.server_name,
                    request.identity,
                    request.arguments_json,
                    .{
                        .telemetry_ctx = options.telemetry_ctx,
                        .cancel_flag = options.cancel_flag,
                        .input_responder = options.input_responder,
                        .access = options.access,
                        .protocol_diagnostic = &protocol_diagnostic,
                    },
                ) catch |err| {
                    if (err == error.McpProtocolError) {
                        if (protocol_diagnostic) |diagnostic| {
                            protocol_diagnostic = null;
                            break :output diagnostic;
                        }
                    }
                    return err;
                };
                defer result.deinit(alloc);
                images.* = try feature_result.promptImages(alloc, result);
                break :output try renderPromptGetForModel(alloc, result);
            },
            .prompt_complete, .resource_complete => output: {
                const context_arguments = try alloc.alloc(
                    completion_feature.Argument,
                    request.context_arguments.len,
                );
                defer mem_utils.free(alloc, context_arguments);
                for (request.context_arguments, 0..) |argument, index| {
                    context_arguments[index] = .{ .name = argument.name, .value = argument.value };
                }
                const argument = completion_feature.Argument{
                    .name = request.argument_name,
                    .value = request.value,
                };
                var result = try self.completeFeatureArgument(
                    alloc,
                    request.server_name,
                    if (request.action == .prompt_complete) .{ .prompt = request.identity } else .{ .resource_template = request.identity },
                    argument,
                    context_arguments,
                    options.cancel_flag,
                    options.access,
                    options.telemetry_ctx,
                );
                defer result.deinit(alloc);
                break :output try renderCompletionForModel(
                    alloc,
                    request.action,
                    request,
                    result,
                );
            },
        };
    }
};

const renderResourceCatalogForModel = feature_result.renderResourceCatalogForModel;
const renderUnsupportedForModel = feature_result.renderUnsupportedForModel;
const renderResourceReadForModel = feature_result.renderResourceReadForModel;
const renderPromptCatalogForModel = feature_result.renderPromptCatalogForModel;
const renderPromptGetForModel = feature_result.renderPromptGetForModel;
const renderCompletionForModel = feature_result.renderCompletionForModel;

test "MRTR tool snapshots bind server schemas and both generations" {
    const alloc = std.testing.allocator;
    var server = McpServer{
        .config = .{ .name = "fixture" },
        .state = .init(.ready),
        .connection_generation = 7,
        .catalog_generation = 11,
    };
    const auth_partition = catalog_freshness.authPartition(.public, catalog_freshness.authIdentity(&.{}));
    server.tool_catalog.metadata = .{
        .key = auth_partition,
        .connection_generation = 7,
        .catalog_generation = 11,
        .fetched_at_ms = 1,
        .expires_at_ms = 2,
        .scope = .public,
        .content_digest = catalog_freshness.authIdentity(&.{}),
    };
    try server.tool_catalog.tools.append(alloc, .{
        .original_name = @constCast("echo"),
        .prefixed_name = @constCast("mcp_fixture_echo"),
        .description = @constCast("Echo"),
        .input_schema_json = @constCast("{\"type\":\"object\"}"),
        .tags = &.{},
    });
    defer server.tool_catalog.tools.deinit(alloc);

    var snapshot = ToolCallSnapshot{
        .server_name = @constCast("fixture"),
        .original_name = @constCast("echo"),
        .prefixed_name = @constCast("mcp_fixture_echo"),
        .input_schema_json = @constCast("{\"type\":\"object\"}"),
        .output_schema_json = null,
        .auth_partition = auth_partition,
        .connection_generation = 7,
        .catalog_generation = 11,
        .stdio_generation = null,
    };
    try std.testing.expect(tool_snapshot.current(&server, &snapshot));

    server.catalog_generation += 1;
    try std.testing.expect(!tool_snapshot.current(&server, &snapshot));
    server.catalog_generation = 11;
    server.connection_generation += 1;
    try std.testing.expect(!tool_snapshot.current(&server, &snapshot));
    server.connection_generation = 8;
    server.catalog_generation = 12;
    try std.testing.expect(tool_snapshot.refreshGenerations(&server, &snapshot, 13));
    try std.testing.expectEqual(@as(u64, 8), snapshot.connection_generation);
    try std.testing.expectEqual(@as(u64, 12), snapshot.catalog_generation);
    try std.testing.expectEqual(@as(?u64, 13), snapshot.stdio_generation);
    server.config.name = "other-fixture";
    try std.testing.expect(!tool_snapshot.current(&server, &snapshot));
    try std.testing.expect(!tool_snapshot.refreshGenerations(&server, &snapshot, 14));
    server.config.name = "fixture";
    server.tool_catalog.tools.items[0].input_schema_json = @constCast(
        "{\"type\":\"object\",\"additionalProperties\":false}",
    );
    try std.testing.expect(!tool_snapshot.refreshGenerations(&server, &snapshot, 14));
    try std.testing.expect(!tool_snapshot.current(&server, &snapshot));
}

test "interactive authentication publishes only to its live auth generation" {
    var runtime = McpRuntime.init(std.testing.allocator);
    var caller_cancelled = std.atomic.Value(bool).init(false);
    var server = McpServer{
        .config = .{ .name = "fixture" },
        .auth_generation = .init(7),
    };
    const cancellation = operation_control.CancellationSources{
        .caller = &caller_cancelled,
        .runtime = &runtime.retiring,
    };

    try server_auth.validateInteractiveAuthPublication(&server, 7, cancellation);
    caller_cancelled.store(true, .release);
    try std.testing.expectError(
        error.Cancelled,
        server_auth.validateInteractiveAuthPublication(&server, 7, cancellation),
    );
    caller_cancelled.store(false, .release);
    server.auth_generation.store(8, .release);
    try std.testing.expectError(
        error.McpAuthorityChanged,
        server_auth.validateInteractiveAuthPublication(&server, 7, cancellation),
    );
    runtime.retiring.store(true, .release);
    try std.testing.expectError(
        error.Cancelled,
        server_auth.validateInteractiveAuthPublication(&server, 8, cancellation),
    );
}

test "a newer pending challenge invalidates interactive authentication publication" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    var server = McpServer{
        .config = .{ .name = "fixture" },
        .auth_generation = .init(7),
    };
    defer if (server.pending_auth_challenge) |*challenge| challenge.deinit(alloc);
    const interactive_generation = server.auth_generation.load(.acquire);
    const deadline = test_env.awakeTimestamp(std.math.maxInt(i64));

    try server_auth.storePendingChallenge(
        alloc,
        &server,
        .{
            .scope = @constCast("files:write"),
            .insufficient_scope = true,
        },
        .{ .deadline = deadline },
    );

    try std.testing.expectEqual(@as(u64, 8), server.auth_generation.load(.acquire));
    try std.testing.expectError(
        error.McpAuthorityChanged,
        server_auth.validateInteractiveAuthPublication(
            &server,
            interactive_generation,
            .{ .runtime = &runtime.retiring },
        ),
    );
    try std.testing.expect(server.pending_auth_challenge != null);
    try std.testing.expectEqualStrings(
        "files:write",
        server.pending_auth_challenge.?.scope.?,
    );
}

test "pending authentication challenge overrides stored credential health" {
    const server = McpServer{
        .config = .{ .name = "fixture" },
        .auth_credentials_present = .init(true),
        .auth_challenge_present = .init(true),
    };
    try std.testing.expectEqual(
        health.AuthenticationState.required,
        serverAuthenticationState(&server),
    );
}

test "logout detachment fences auth publication until rollback" {
    var server = McpServer{
        .config = .{ .name = "fixture" },
        .auth_credentials = .{
            .endpoint = @constCast("https://mcp.example/rpc"),
            .resource = @constCast("https://mcp.example/rpc"),
            .issuer = @constCast("https://issuer.example"),
            .client_id = @constCast("client"),
            .access_token = @constCast("access"),
            .refresh_token = @constCast("refresh"),
            .scope = @constCast("tools.read"),
            .token_type = @constCast("Bearer"),
            .token_endpoint_auth_method = @constCast("none"),
            .expires_at_ms = 0,
            .authorization_endpoint = @constCast("https://issuer.example/authorize"),
            .token_endpoint = @constCast("https://issuer.example/token"),
        },
        .pending_auth_challenge = .{
            .scope = @constCast("tools.write"),
            .insufficient_scope = true,
        },
        .auth_generation = .init(7),
        .auth_credentials_present = .init(true),
        .auth_challenge_present = .init(true),
    };

    var detached = server_auth.detachAuthForLogout(&server);
    try std.testing.expectEqual(@as(u64, 7), server.auth_generation.load(.acquire));
    try std.testing.expect(server.auth_logout_in_progress.load(.acquire));
    try std.testing.expect(server.auth_credentials == null);
    try std.testing.expect(!server.auth_credentials_present.load(.acquire));
    try std.testing.expect(server.pending_auth_challenge == null);
    try std.testing.expect(!server.auth_challenge_present.load(.acquire));
    try std.testing.expectError(
        error.McpAuthorityChanged,
        server_auth.buildResolvedHeaders(std.testing.allocator, &server),
    );

    const deadline = test_env.awakeTimestamp(std.math.maxInt(i64));
    try std.testing.expect(!try server_auth.refreshSharedCredentials(
        std.testing.allocator,
        &server,
        .{ .deadline = deadline },
    ));
    try std.testing.expectError(
        error.McpAuthorityChanged,
        server_auth.storePendingChallenge(
            std.testing.allocator,
            &server,
            .{ .scope = @constCast("tools.admin") },
            .{ .deadline = deadline },
        ),
    );
    try std.testing.expectError(
        error.McpAuthorityChanged,
        server_auth.authorizeForChallenge(
            std.testing.allocator,
            &server,
            .{},
            .{ .deadline = deadline },
        ),
    );

    detached.restore(&server);
    try std.testing.expect(!server.auth_logout_in_progress.load(.acquire));
    try std.testing.expectEqual(@as(u64, 7), server.auth_generation.load(.acquire));
    try std.testing.expect(server.auth_credentials_present.load(.acquire));
    try std.testing.expect(server.auth_challenge_present.load(.acquire));
    server.auth_credentials = null;
    server.pending_auth_challenge = null;
}

test "private catalog visibility is bound to each producing auth generation" {
    var server = McpServer{ .config = .{ .name = "fixture" } };
    const metadata = catalog_freshness.SnapshotMetadata{
        .key = catalog_freshness.authPartition(.private, catalog_freshness.authIdentity(&.{})),
        .connection_generation = 1,
        .catalog_generation = 1,
        .fetched_at_ms = 1,
        .expires_at_ms = 2,
        .scope = .private,
        .content_digest = catalog_freshness.authIdentity(&.{}),
    };
    server.resource_catalog.metadata = metadata;
    server.resource_catalog.auth_generation = 3;
    server.resource_catalog.available = true;
    server.resource_template_catalog.metadata = metadata;
    server.resource_template_catalog.auth_generation = 3;
    server.resource_template_catalog.available = true;
    server.prompt_catalog.metadata = metadata;
    server.prompt_catalog.auth_generation = 3;
    server.prompt_catalog.available = true;
    server.auth_generation.store(3, .release);

    var tool_server = McpServer{ .config = .{ .name = "fixture" } };
    tool_server.tool_catalog.metadata = metadata;
    tool_server.tool_catalog.auth_generation = 3;
    tool_server.auth_generation.store(3, .release);
    try std.testing.expect(tool_catalog.serverCatalogAvailable(&tool_server));
    tool_server.auth_generation.store(4, .release);
    try std.testing.expect(!tool_catalog.serverCatalogAvailable(&tool_server));
    tool_server.tool_catalog.metadata.?.scope = .public;
    try std.testing.expect(tool_catalog.serverCatalogAvailable(&tool_server));

    inline for ([_]feature_catalog.FeatureCatalogKind{ .resources, .resource_templates, .prompts }) |kind| {
        try std.testing.expect(feature_catalog.featureCatalogAvailable(&server, kind));
        try std.testing.expectEqual(@as(?u64, 3), feature_catalog.featureCatalogAuthWitness(&server, kind));
    }
    server.auth_generation.store(4, .release);
    inline for ([_]feature_catalog.FeatureCatalogKind{ .resources, .resource_templates, .prompts }) |kind| {
        try std.testing.expect(!feature_catalog.featureCatalogAvailable(&server, kind));
        try std.testing.expectError(
            error.McpFeatureCatalogChanged,
            feature_catalog.validateFeatureCatalogAuthWitness(&server, feature_catalog.featureCatalogAuthWitness(&server, kind)),
        );
    }

    server.resource_catalog.metadata.?.scope = .public;
    server.resource_template_catalog.metadata.?.scope = .public;
    server.prompt_catalog.metadata.?.scope = .public;
    inline for ([_]feature_catalog.FeatureCatalogKind{ .resources, .resource_templates, .prompts }) |kind| {
        try std.testing.expect(feature_catalog.featureCatalogAvailable(&server, kind));
        try std.testing.expectEqual(@as(?u64, null), feature_catalog.featureCatalogAuthWitness(&server, kind));
    }
}

test "guarded stdio subscription startup releases catalog locks before transport commit" {
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires POSIX shell process groups");

    const child = std.process.spawn(std.testing.io, .{
        .argv = &.{ "sh", "-c", "while IFS= read -r request; do :; done" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = 0,
    }) catch |err| switch (err) {
        error.FileNotFound => return test_tier.skip(.missing_tool, "sh is unavailable"),
        else => return err,
    };
    const dispatcher = try stdio_dispatcher.StdioDispatcher.create(
        std.testing.allocator,
        std.heap.c_allocator,
        child,
        1,
        4096,
    );
    defer dispatcher.deinit();

    var runtime = McpRuntime.init(std.testing.allocator);
    var server = McpServer{
        .config = .{
            .name = "fixture",
            .startup_timeout_ms = 2_000,
        },
        .dispatcher = dispatcher,
        .connection_generation = 1,
        .stdio_protocol = .modern,
        .tools_list_changed = true,
    };
    defer if (server.tool_subscription) |subscription| subscription.stopAndDestroy();

    const Attempt = struct {
        catalog_mutex: *std.Io.RwLock,
        server: *McpServer,
        cancel: *std.atomic.Value(bool),
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            server_subscriptions.startToolSubscriptionGuarded(
                self.catalog_mutex,
                std.testing.allocator,
                self.server,
                std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
                    .clock = .awake,
                    .raw = .fromSeconds(2),
                }),
                self.cancel,
            ) catch |err| {
                self.err = err;
            };
        }
    };

    var cancel = std.atomic.Value(bool).init(false);
    var attempt = Attempt{ .catalog_mutex = &runtime.catalog_mutex, .server = &server, .cancel = &cancel };
    dispatcher.write_mutex.lockUncancelable(std.testing.io);
    var write_locked = true;
    defer if (write_locked) dispatcher.write_mutex.unlock(std.testing.io);
    const thread = try io_mod.spawnThread(.{}, Attempt.run, .{&attempt});
    var joined = false;
    defer if (!joined) thread.join();

    try dispatcher.waitPendingRequestCount(1, test_wait_timeout);

    const lock_deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
        .clock = .awake,
        .raw = .fromMilliseconds(250),
    });
    try lockRwUntil(&runtime.catalog_mutex, lock_deadline, null);
    runtime.catalog_mutex.unlock(std.testing.io);
    try lockMutexUntil(&server.catalog_commit_lock, lock_deadline, null);
    server.catalog_commit_lock.unlock(std.testing.io);

    cancel.store(true, .release);
    thread.join();
    joined = true;
    try std.testing.expectEqual(error.Cancelled, attempt.err.?);
    try std.testing.expect(server.tool_subscription == null);
    try std.testing.expectEqual(@as(usize, 0), dispatcher.pendingRequestCount());
    try std.testing.expect(!dispatcher.hasNotificationSink());

    dispatcher.write_mutex.unlock(std.testing.io);
    write_locked = false;
}

test "runtime shutdown releases catalog locks before subscription cancellation write" {
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires POSIX shell process groups");

    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    var runtime_live = true;
    defer if (runtime_live) runtime.deinit();
    {
        const name = try alloc.dupe(u8, "fixture");
        errdefer alloc.free(name);
        const command = try alloc.dupe(u8, "fixture");
        errdefer alloc.free(command);
        try runtime.addServer(.{
            .name = name,
            .command = command,
            .startup_timeout_ms = 2_000,
        });
    }

    const child = std.process.spawn(std.testing.io, .{
        .argv = &.{ "sh", "-c", "while IFS= read -r request; do :; done" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = 0,
    }) catch |err| switch (err) {
        error.FileNotFound => return test_tier.skip(.missing_tool, "sh is unavailable"),
        else => return err,
    };
    const child_pid = child.id orelse return error.McpProcessNotStarted;
    const dispatcher = try stdio_dispatcher.StdioDispatcher.create(
        alloc,
        std.heap.c_allocator,
        child,
        1,
        4096,
    );
    const server = runtime.servers.items[0];
    server.dispatcher = dispatcher;
    server.connection_generation = 1;
    server.stdio_protocol = .modern;
    server.tools_list_changed = true;
    try server_subscriptions.startToolSubscriptionGuarded(
        &runtime.catalog_mutex,
        alloc,
        server,
        std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
            .clock = .awake,
            .raw = .fromSeconds(2),
        }),
        null,
    );
    try std.testing.expectEqual(@as(usize, 1), dispatcher.pendingRequestCount());
    try std.testing.expect(dispatcher.hasNotificationSink());

    const Attempt = struct {
        runtime: *McpRuntime,
        finished: *std.atomic.Value(bool),

        fn run(self: @This()) void {
            self.runtime.deinit();
            self.finished.store(true, .release);
        }
    };

    dispatcher.write_mutex.lockUncancelable(std.testing.io);
    var write_locked = true;
    var finished = std.atomic.Value(bool).init(false);
    var thread: std.Thread = undefined;
    var spawned = false;
    var joined = false;
    defer {
        if (write_locked) dispatcher.write_mutex.unlock(std.testing.io);
        if (spawned) {
            if (!joined) thread.join();
            runtime_live = false;
        }
    }
    thread = try io_mod.spawnThread(.{}, Attempt.run, .{Attempt{
        .runtime = &runtime,
        .finished = &finished,
    }});
    spawned = true;

    try dispatcher.waitPendingRequestCount(0, test_wait_timeout);
    try std.testing.expect(dispatcher.hasNotificationSink());
    try std.testing.expect(!finished.load(.acquire));

    const lock_deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
        .clock = .awake,
        .raw = .fromMilliseconds(250),
    });
    try lockRwUntil(&runtime.catalog_mutex, lock_deadline, null);
    runtime.catalog_mutex.unlock(std.testing.io);
    try lockMutexUntil(&server.catalog_commit_lock, lock_deadline, null);
    server.catalog_commit_lock.unlock(std.testing.io);

    dispatcher.write_mutex.unlock(std.testing.io);
    write_locked = false;
    thread.join();
    joined = true;
    try std.testing.expect(finished.load(.acquire));
    try expectTestProcessExited(child_pid);
}

test "recovery cancellation interrupts the catalog wait before state changes" {
    const Wait = struct {
        var entered: std.Io.Event = .unset;
        var continue_recovery: std.Io.Event = .unset;

        fn sleep() std.Io.Cancelable!void {
            entered.set(std.testing.io);
            continue_recovery.waitUncancelable(std.testing.io);
        }
    };
    Wait.entered = .unset;
    Wait.continue_recovery = .unset;
    var signal: TestWriteSignal = undefined;
    signal.install("unused-stdio-request");
    signal.sleep_fn = Wait.sleep;
    defer signal.deinit();

    const RecoveryWait = struct {
        runtime: *McpRuntime,
        server: *McpServer,
        cancel: *std.atomic.Value(bool),
        finished: std.Io.Event = .unset,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            defer self.finished.set(std.testing.io);
            self.runtime.lifecycle().recoverServer(
                self.server,
                1,
                test_env.awakeTimestamp(std.math.maxInt(i64)),
                self.cancel,
                null,
            ) catch |err| {
                self.err = err;
            };
        }
    };
    var runtime = McpRuntime.init(std.testing.allocator);
    var server = McpServer{ .config = .{ .name = "fixture" } };
    var cancel = std.atomic.Value(bool).init(false);
    runtime.catalog_mutex.lockUncancelable(std.testing.io);
    defer runtime.catalog_mutex.unlock(std.testing.io);
    var wait = RecoveryWait{ .runtime = &runtime, .server = &server, .cancel = &cancel };
    const thread = try io_mod.spawnThread(.{}, RecoveryWait.run, .{&wait});
    defer {
        cancel.store(true, .release);
        Wait.continue_recovery.set(std.testing.io);
        thread.join();
    }
    try Wait.entered.waitTimeout(std.testing.io, test_wait_timeout);
    // The clock wait is reached only after recovery owns the connection lock
    // and encounters the held catalog lock.
    if (server.connection_lock.tryLock(std.testing.io)) {
        server.connection_lock.unlock(std.testing.io);
        return error.TestExpectedConnectionLease;
    }
    cancel.store(true, .release);
    Wait.continue_recovery.set(std.testing.io);
    try wait.finished.waitTimeout(std.testing.io, test_wait_timeout);
    try std.testing.expectEqual(error.Cancelled, wait.err.?);
    try std.testing.expectEqual(@as(u8, 0), server.restart_attempts);
    try std.testing.expectEqual(@as(u64, 0), server.last_recovery_generation);
    try std.testing.expect(server.dispatcher == null);
}

test "scoped stdio recovery rejects revoked authority before state changes" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "fixture"),
        .command = try alloc.dupe(u8, "/definitely/not/an/reirin-mcp-fixture"),
    });
    const server = runtime.servers.items[0];
    server.state.store(.ready, .release);

    var used = tool_names.Registry.init(alloc);
    defer used.deinit();
    try parseAndStoreTools(
        alloc,
        server,
        .{},
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"echo","inputSchema":{"type":"object"}}]}}
    ,
        &used,
    );
    var captured = try runtime.snapshotAccessView(alloc, "child", "parent", .{}, true);
    defer captured.deinit(alloc);
    var revoked = try captured.clone(alloc);
    defer revoked.deinit(alloc);
    revoked.servers[0].auth_generation += 1;

    var provider = TestLiveView{ .view = &revoked };
    const access = provider.access(&captured);
    var guard = ServerAccessPrecommit{
        .authority = .{ .alloc = runtime.alloc, .runtime_generation = runtime.generation, .access = access, .target = .{ .tool = "mcp_fixture_echo" } },
        .cancel_flag = runtime.servers.items[0].cancellation(),
    };
    var precommit = guard.transport();
    const deadline = test_env.awakeTimestamp(std.math.maxInt(i64));

    try std.testing.expectError(
        error.McpAuthorityChanged,
        runtime.lifecycle().recoverServer(server, 1, deadline, null, &precommit),
    );
    try std.testing.expectEqual(@as(u8, 0), server.restart_attempts);
    try std.testing.expectEqual(@as(u64, 0), server.last_recovery_generation);
    try std.testing.expect(server.dispatcher == null);
}

fn connectServerCancellable(
    runtime: *McpRuntime,
    server: *McpServer,
    used_tool_names: *tool_names.Registry,
    cancel_requested: *std.atomic.Value(bool),
    timeout_override: ?std.Io.Duration,
    telemetry_ctx: telemetry.Context,
) !void {
    const deadline = startupDeadline(
        std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake),
        server.config.startup_timeout_ms,
        timeout_override,
    );
    return server_transport.start(
        runtime.alloc,
        runtime.tool_registry,
        server,
        used_tool_names,
        .{
            .telemetry_ctx = telemetry_ctx,
            .deadline = deadline,
            .cancel_flag = cancel_requested,
            .lifecycle_cancel_flag = server.cancellation(),
        },
    ) catch |err| switch (err) {
        error.McpRequestTimedOut => error.McpConnectionTimedOut,
        else => err,
    };
}

fn parseAndStoreTools(
    alloc: Allocator,
    server: *McpServer,
    tool_registry: tool_dispatch.Registry,
    response: []const u8,
    used_tool_names: *tool_names.Registry,
) !void {
    return parseAndStoreToolsForProtocol(alloc, server, tool_registry, response, used_tool_names, .legacy);
}

fn parseAndStoreToolsForProtocol(
    alloc: Allocator,
    server: *McpServer,
    tool_registry: tool_dispatch.Registry,
    response: []const u8,
    used_tool_names: *tool_names.Registry,
    protocol: StdioProtocol,
) !void {
    const received_at_ms = operation_control.monotonicMillis(io_mod.getIo());
    var page = tools_feature.parseListPage(
        alloc,
        response,
        featureProtocol(protocol),
        .{},
    ) catch |err| {
        server.setFailed(alloc, @errorName(err));
        return err;
    };
    defer page.deinit(alloc);
    var builder = tools_feature.CatalogBuilder.init(alloc, featureProtocol(protocol));
    defer builder.deinit(alloc);
    try builder.appendPage(alloc, &page, received_at_ms, .{});
    var catalog = try builder.finish(alloc);
    defer catalog.deinit(alloc);
    try tool_catalog.install(
        alloc,
        server,
        tool_registry,
        catalog,
        used_tool_names,
        protocol,
        null,
    );
}

fn handleLegacyCompletionNotification(
    raw_context: *anyopaque,
    source: tool_subscription.NotificationSource,
    value: std.json.Value,
) void {
    const runtime: *McpRuntime = @ptrCast(@alignCast(raw_context));
    routeLegacyCompletionNotification(runtime, source, value);
}

fn routeLegacyCompletionNotification(
    runtime: *McpRuntime,
    source: tool_subscription.NotificationSource,
    value: std.json.Value,
) void {
    const notification = elicitation.classifyLegacyUrlCompletionNotification(value, .{}) orelse return;
    const sink = runtime.completions.sink;
    const publication = publication: {
        runtime.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
        defer runtime.catalog_mutex.unlockShared(io_mod.getIo());
        runtime.completions.legacy_url_waiter_mutex.lockUncancelable(io_mod.getIo());
        defer runtime.completions.legacy_url_waiter_mutex.unlock(io_mod.getIo());
        const completion = LegacyUrlWireCompletionIdentity{
            .server_name = source.server_name,
            .elicitation_id = notification.elicitation_id,
            .runtime_generation = runtime.completions.runtime_generation,
            .connection_generation = source.connection_generation,
            .client_generation = source.client_generation,
            .auth_generation = source.auth_generation,
        };
        switch (runtime.legacyCompletionSourceStateLocked(
            source.server_name,
            runtime.completions.runtime_generation,
            source.connection_generation,
            source.client_generation,
            source.auth_generation,
        )) {
            .stale => break :publication null,
            .logout_fenced => {
                runtime.completions.journalEarlyLegacyUrlCompletionLocked(completion, true);
                break :publication null;
            },
            .current => {},
        }
        const recorded = runtime.completions.recordLegacyUrlCompletionFromWireLocked(completion);
        if (recorded) runtime.completions.markWireLegacyUrlCompletionHandledLocked(completion);
        const consumer = sink orelse {
            if (!recorded) runtime.completions.journalEarlyLegacyUrlCompletionLocked(completion, false);
            break :publication null;
        };
        break :publication switch (consumer.consume(consumer.context, .{
            .server_name = completion.server_name,
            .elicitation_id = completion.elicitation_id,
            .runtime_generation = completion.runtime_generation,
            .connection_generation = completion.connection_generation,
            .client_generation = completion.client_generation,
            .auth_generation = completion.auth_generation,
        })) {
            .missing => missing: {
                if (!recorded) runtime.completions.journalEarlyLegacyUrlCompletionLocked(completion, false);
                break :missing null;
            },
            .consumed => |id| consumed: {
                if (!recorded) runtime.completions.markWireLegacyUrlCompletionHandledLocked(completion);
                break :consumed id;
            },
        };
    };
    if (publication) |id| sink.?.publish(sink.?.context, id);
}

const catalogAuthWitness = tool_catalog.catalogAuthWitness;
const validateCatalogAuthWitness = tool_catalog.validateCatalogAuthWitness;

const legacy_url_test_source = tool_subscription.NotificationSource{
    .server_name = "server",
    .connection_generation = 2,
    .client_generation = 2,
    .auth_generation = 5,
};

fn appendLegacyUrlServerForTest(runtime: *McpRuntime) !void {
    try runtime.appendOwnedServer(.{
        .config = .{ .name = try runtime.alloc.dupe(u8, "server") },
        .state = .init(.ready),
        .connection_generation = 2,
        .catalog_generation = 3,
        .auth_generation = .init(5),
    });
}

fn legacyUrlWaiterForTest(
    runtime: *const McpRuntime,
    ids: []const []const u8,
    completed: []bool,
    request_generation: u64,
) LegacyUrlWaiter {
    return .{
        .binding = .{
            .server_name = "server",
            .scope = .{ .operation = .{ .tools_call = "authorize" } },
            .runtime_generation = runtime.completions.runtime_generation,
            .connection_generation = 2,
            .client_generation = 2,
            .catalog_generation = 3,
            .request_generation = request_generation,
            .auth_generation = 5,
            .deadline_ms = std.math.maxInt(i64),
        },
        .ids = ids,
        .completed = completed,
    };
}

fn legacyUrlOriginForTest(runtime: *const McpRuntime, request_generation: u64) tool_mcp_runtime.InputOrigin {
    return .{
        .wire = .legacy_mcp_2025_11,
        .server_name = "server",
        .operation = .{ .tools_call = "authorize" },
        .runtime_generation = runtime.completions.runtime_generation,
        .connection_generation = 2,
        .client_generation = 2,
        .catalog_generation = 3,
        .request_generation = request_generation,
        .auth_generation = 5,
        .deadline_ms = std.math.maxInt(i64),
    };
}

fn routeLegacyCompletionIdForTest(
    runtime: *McpRuntime,
    source: tool_subscription.NotificationSource,
    id: []const u8,
) !void {
    var frame = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer frame.deinit();
    try frame.writer.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/elicitation/complete\",\"params\":{\"elicitationId\":");
    try std.json.Stringify.value(id, .{}, &frame.writer);
    try frame.writer.writeAll("}}");
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame.writer.buffered(), .{});
    defer parsed.deinit();
    routeLegacyCompletionNotification(runtime, source, parsed.value);
}

/// Registers through the same source validation as an in-flight operation.
fn registerLegacyUrlWaiterForTest(runtime: *McpRuntime, waiter: *LegacyUrlWaiter) !void {
    if (runtime.retiring.load(.acquire)) return error.Cancelled;
    const server = runtime.acquireServer(waiter.binding.server_name) orelse return error.Cancelled;
    defer server.lifetime.release(io_mod.getIo());
    const coordination = legacy_elicitation_runtime.Coordination{
        .catalog_mutex = &runtime.catalog_mutex,
        .completions = &runtime.completions,
    };
    return coordination.registerWaiter(server, waiter);
}

fn registerLegacyUrlWaiterUncheckedForTest(runtime: *McpRuntime, waiter: *LegacyUrlWaiter) !void {
    runtime.completions.legacy_url_waiter_mutex.lockUncancelable(io_mod.getIo());
    defer runtime.completions.legacy_url_waiter_mutex.unlock(io_mod.getIo());
    try runtime.completions.registerLegacyUrlWaiterLocked(waiter);
}

fn beginLegacyUrlWindowForTest(
    runtime: *McpRuntime,
    source: tool_subscription.NotificationSource,
    runtime_generation: u64,
) !u64 {
    runtime.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
    defer runtime.catalog_mutex.unlockShared(io_mod.getIo());
    runtime.completions.legacy_url_waiter_mutex.lockUncancelable(io_mod.getIo());
    defer runtime.completions.legacy_url_waiter_mutex.unlock(io_mod.getIo());
    if (!runtime.legacyCompletionSourceCurrentLocked(
        source.server_name,
        runtime_generation,
        source.connection_generation,
        source.client_generation,
        source.auth_generation,
    )) return error.Cancelled;
    return runtime.completions.beginWindowLocked(source, runtime_generation);
}

fn registerLegacyUrlCandidatesForTest(
    runtime: *McpRuntime,
    source: tool_subscription.NotificationSource,
    runtime_generation: u64,
    window_generation: ?u64,
    ids: []const []const u8,
) !void {
    runtime.catalog_mutex.lockSharedUncancelable(io_mod.getIo());
    defer runtime.catalog_mutex.unlockShared(io_mod.getIo());
    runtime.completions.legacy_url_waiter_mutex.lockUncancelable(io_mod.getIo());
    defer runtime.completions.legacy_url_waiter_mutex.unlock(io_mod.getIo());
    const source_state = runtime.legacyCompletionSourceStateLocked(
        source.server_name,
        runtime_generation,
        source.connection_generation,
        source.client_generation,
        source.auth_generation,
    );
    return runtime.completions.registerCandidatesLocked(
        source,
        runtime_generation,
        window_generation,
        ids,
        source_state,
        operation_control.awakeMillis(io_mod.getIo()),
    );
}

test "legacy completion routing keeps recovered connection identities distinct" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try appendLegacyUrlServerForTest(&runtime);
    const Capture = struct {
        accepted: usize = 0,
        consumed: usize = 0,
        published: usize = 0,

        fn accept(
            raw: *anyopaque,
            _: tool_mcp_runtime.InputOrigin,
            _: []const u8,
        ) tool_mcp_runtime.LegacyUrlAcceptTransition {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.accepted += 1;
            return .awaiting_completion;
        }

        fn consume(
            raw: *anyopaque,
            _: tool_mcp_runtime.LegacyUrlCompletion,
        ) tool_mcp_runtime.LegacyUrlConsumeTransition {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.consumed += 1;
            return .{ .consumed = @constCast("publication") };
        }

        fn publish(raw: *anyopaque, id: []u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            std.debug.assert(std.mem.eql(u8, id, "publication"));
            self.published += 1;
        }
    };
    var capture = Capture{};
    runtime.setLegacyUrlCompletionSink(.{
        .context = @ptrCast(&capture),
        .accept = Capture.accept,
        .consume = Capture.consume,
        .publish = Capture.publish,
    });
    const ids = [_][]const u8{"same-id"};
    var completed = [_]bool{false};
    var waiter = legacyUrlWaiterForTest(&runtime, &ids, &completed, 4);
    try registerLegacyUrlWaiterForTest(&runtime, &waiter);
    defer runtime.completions.unregisterLegacyUrlWaiter(&waiter);

    var stale_origin = legacyUrlOriginForTest(&runtime, 4);
    stale_origin.connection_generation = 1;
    stale_origin.client_generation = 1;
    try std.testing.expect(runtime.acceptLegacyUrlCompletion(
        stale_origin,
        "same-id",
        runtime.completions.sink.?,
    ) == null);
    try std.testing.expectEqual(@as(usize, 0), capture.accepted);
    try std.testing.expectEqual(
        tool_mcp_runtime.LegacyUrlAcceptStatus.awaiting_completion,
        runtime.acceptLegacyUrlCompletion(
            legacyUrlOriginForTest(&runtime, 4),
            "same-id",
            runtime.completions.sink.?,
        ).?,
    );
    try std.testing.expectEqual(@as(usize, 1), capture.accepted);

    var stale_source = legacy_url_test_source;
    stale_source.connection_generation = 1;
    stale_source.client_generation = 1;
    try routeLegacyCompletionIdForTest(&runtime, stale_source, "same-id");
    try std.testing.expect(!completed[0]);
    try std.testing.expectEqual(@as(usize, 0), capture.consumed);
    try std.testing.expectEqual(@as(usize, 0), capture.published);

    try routeLegacyCompletionIdForTest(&runtime, legacy_url_test_source, "same-id");
    try std.testing.expect(completed[0]);
    try std.testing.expectEqual(@as(usize, 1), capture.consumed);
    try std.testing.expectEqual(@as(usize, 1), capture.published);
}

test "legacy URL completions require an established unique candidate before replay" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try appendLegacyUrlServerForTest(&runtime);
    const Capture = struct {
        alloc: Allocator,
        available: bool = false,
        consumed: usize = 0,
        published: usize = 0,

        fn accept(
            _: *anyopaque,
            _: tool_mcp_runtime.InputOrigin,
            _: []const u8,
        ) tool_mcp_runtime.LegacyUrlAcceptTransition {
            return .missing;
        }

        fn consume(
            raw: *anyopaque,
            _: tool_mcp_runtime.LegacyUrlCompletion,
        ) tool_mcp_runtime.LegacyUrlConsumeTransition {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!self.available) return .missing;
            self.consumed += 1;
            return .{ .consumed = self.alloc.dupe(u8, "acp-early") catch null };
        }

        fn publish(raw: *anyopaque, id: []u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.alloc.free(id);
            self.published += 1;
        }
    };
    var capture = Capture{ .alloc = alloc };
    runtime.setLegacyUrlCompletionSink(.{
        .context = @ptrCast(&capture),
        .accept = Capture.accept,
        .consume = Capture.consume,
        .publish = Capture.publish,
    });
    const source = legacy_url_test_source;
    const generation = runtime.completions.runtime_generation;
    const completions = &runtime.completions;

    // A valid-looking completion is still unknown until the corresponding
    // request or URL-required response establishes its id.
    try routeLegacyCompletionIdForTest(&runtime, source, "direct");
    try std.testing.expectEqual(@as(usize, 0), completions.early_legacy_url_completions.items.len);
    try std.testing.expectEqual(@as(usize, 0), completions.legacy_url_completion_candidates.items.len);

    // HTTP response and notification streams can race. A bounded operation
    // window retains the frame only until the exact response candidate arrives.
    const window_generation = try beginLegacyUrlWindowForTest(&runtime, source, generation);
    defer completions.endLegacyUrlCompletionWindow(source, generation, window_generation);
    try routeLegacyCompletionIdForTest(&runtime, source, "direct");
    try std.testing.expectEqual(@as(usize, 1), completions.early_legacy_url_completions.items.len);
    const direct_ids = [_][]const u8{"direct"};
    try registerLegacyUrlCandidatesForTest(&runtime, source, generation, window_generation, &direct_ids);
    try std.testing.expectEqual(@as(usize, 0), completions.early_legacy_url_completions.items.len);
    try std.testing.expectEqual(
        LegacyUrlCompletionCandidate.Status.early,
        completions.legacy_url_completion_candidates.items[0].status,
    );

    capture.available = true;
    runtime.reconcileLegacyUrlCompletion(legacyUrlOriginForTest(&runtime, 1), "direct", completions.sink.?);
    try std.testing.expectEqual(@as(usize, 1), capture.consumed);
    try std.testing.expectEqual(@as(usize, 1), capture.published);
    try std.testing.expectEqual(
        LegacyUrlCompletionCandidate.Status.handled,
        completions.legacy_url_completion_candidates.items[0].status,
    );

    // Late duplicates cannot create replayable state, and the server-context
    // uniqueness rule prevents the id from being issued again.
    try routeLegacyCompletionIdForTest(&runtime, source, "direct");
    try std.testing.expectEqual(@as(usize, 0), completions.early_legacy_url_completions.items.len);
    try std.testing.expectError(
        error.McpDuplicateElicitationId,
        registerLegacyUrlCandidatesForTest(&runtime, source, generation, window_generation, &direct_ids),
    );

    capture.available = false;
    try routeLegacyCompletionIdForTest(&runtime, source, "expired");
    try std.testing.expectEqual(@as(usize, 1), completions.early_legacy_url_completions.items.len);
    completions.early_legacy_url_completions.items[0].deadline_ms = -1;
    const expired_ids = [_][]const u8{"expired"};
    try registerLegacyUrlCandidatesForTest(&runtime, source, generation, window_generation, &expired_ids);
    try std.testing.expectEqual(@as(usize, 0), completions.early_legacy_url_completions.items.len);
    try std.testing.expectEqual(
        LegacyUrlCompletionCandidate.Status.issued,
        completions.legacy_url_completion_candidates.items[1].status,
    );

    try routeLegacyCompletionIdForTest(&runtime, source, "url-required");
    try std.testing.expectEqual(@as(usize, 1), completions.early_legacy_url_completions.items.len);
    const ids = [_][]const u8{"url-required"};
    try registerLegacyUrlCandidatesForTest(&runtime, source, generation, window_generation, &ids);
    var completed = [_]bool{false};
    var waiter = legacyUrlWaiterForTest(&runtime, &ids, &completed, 1);
    try registerLegacyUrlWaiterForTest(&runtime, &waiter);
    defer completions.unregisterLegacyUrlWaiter(&waiter);
    try std.testing.expect(completed[0]);
    try std.testing.expectEqual(
        tool_mcp_runtime.LegacyUrlCompletionStatus.completed,
        waiter.signal.status.load(.acquire),
    );
    try std.testing.expect(!completions.earlyLegacyUrlCompletionRecordedLocked(legacyUrlOriginForTest(&runtime, 1), "url-required"));

    // Candidate tombstones are never evicted by transient early-frame pressure.
    var id_buffer: [64]u8 = undefined;
    var candidate_index: usize = completions.legacy_url_completion_candidates.items.len;
    while (candidate_index < max_legacy_url_completion_candidates) : (candidate_index += 1) {
        const id = try std.fmt.bufPrint(&id_buffer, "candidate-{d}", .{candidate_index});
        const candidate_ids = [_][]const u8{id};
        try registerLegacyUrlCandidatesForTest(&runtime, source, generation, window_generation, &candidate_ids);
    }
    var unknown_index: usize = 0;
    while (unknown_index <= max_early_legacy_url_completions_per_window) : (unknown_index += 1) {
        const id = try std.fmt.bufPrint(&id_buffer, "unknown-{d}", .{unknown_index});
        try routeLegacyCompletionIdForTest(&runtime, source, id);
    }
    try std.testing.expectEqual(
        max_early_legacy_url_completions_per_window,
        completions.early_legacy_url_completions.items.len,
    );
    try std.testing.expectEqual(
        max_legacy_url_completion_candidates,
        completions.legacy_url_completion_candidates.items.len,
    );
    try std.testing.expectError(
        error.McpDuplicateElicitationId,
        registerLegacyUrlCandidatesForTest(&runtime, source, generation, window_generation, &direct_ids),
    );
}

test "legacy URL provisional completions cannot cross concurrent operation windows" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try appendLegacyUrlServerForTest(&runtime);
    const source = legacy_url_test_source;
    const completions = &runtime.completions;
    const first_window = try beginLegacyUrlWindowForTest(&runtime, source, 0);
    var first_active = true;
    defer if (first_active) completions.endLegacyUrlCompletionWindow(source, 0, first_window);

    try routeLegacyCompletionIdForTest(&runtime, source, "cross-window");
    try std.testing.expectEqual(@as(usize, 1), completions.early_legacy_url_completions.items.len);
    var provisional_buffer: [64]u8 = undefined;
    var provisional_index: usize = 1;
    while (provisional_index < max_early_legacy_url_completions_per_window) : (provisional_index += 1) {
        const id = try std.fmt.bufPrint(&provisional_buffer, "first-window-{d}", .{provisional_index});
        try routeLegacyCompletionIdForTest(&runtime, source, id);
    }
    try std.testing.expectEqual(
        max_early_legacy_url_completions_per_window,
        completions.early_legacy_url_completions.items.len,
    );

    const second_window = try beginLegacyUrlWindowForTest(&runtime, source, 0);
    var second_active = true;
    defer if (second_active) completions.endLegacyUrlCompletionWindow(source, 0, second_window);
    const ids = [_][]const u8{"cross-window"};
    try registerLegacyUrlCandidatesForTest(&runtime, source, 0, second_window, &ids);
    try std.testing.expectEqual(
        LegacyUrlCompletionCandidate.Status.issued,
        completions.legacy_url_completion_candidates.items[0].status,
    );
    try std.testing.expectEqual(
        max_early_legacy_url_completions_per_window,
        completions.early_legacy_url_completions.items.len,
    );

    try routeLegacyCompletionIdForTest(&runtime, source, "second-window");
    try std.testing.expectEqual(
        max_early_legacy_url_completions_per_window + 1,
        completions.early_legacy_url_completions.items.len,
    );
    const second_ids = [_][]const u8{"second-window"};
    try registerLegacyUrlCandidatesForTest(&runtime, source, 0, second_window, &second_ids);
    try std.testing.expectEqual(
        LegacyUrlCompletionCandidate.Status.early,
        completions.legacy_url_completion_candidates.items[1].status,
    );
    try std.testing.expectEqual(
        max_early_legacy_url_completions_per_window,
        completions.early_legacy_url_completions.items.len,
    );

    completions.endLegacyUrlCompletionWindow(source, 0, second_window);
    second_active = false;
    try std.testing.expectEqual(
        max_early_legacy_url_completions_per_window,
        completions.early_legacy_url_completions.items.len,
    );
    completions.endLegacyUrlCompletionWindow(source, 0, first_window);
    first_active = false;
    try std.testing.expectEqual(@as(usize, 0), completions.early_legacy_url_completions.items.len);
    completions.cancelLegacyUrlWaitersForServer("server", 2);
    try std.testing.expectEqual(@as(usize, 0), completions.legacy_url_completion_candidates.items.len);
}

test "late completion after cancellation cannot satisfy same-id reuse" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try appendLegacyUrlServerForTest(&runtime);
    const source = legacy_url_test_source;
    const completions = &runtime.completions;
    const window = try beginLegacyUrlWindowForTest(&runtime, source, 0);
    var window_active = true;
    defer if (window_active) completions.endLegacyUrlCompletionWindow(source, 0, window);
    const ids = [_][]const u8{"cancelled-id"};
    try registerLegacyUrlCandidatesForTest(&runtime, source, 0, window, &ids);
    var completed = [_]bool{false};
    var waiter = legacyUrlWaiterForTest(&runtime, &ids, &completed, 1);
    try registerLegacyUrlWaiterForTest(&runtime, &waiter);
    waiter.signal.status.store(.cancelled, .release);
    completions.unregisterLegacyUrlWaiter(&waiter);

    try routeLegacyCompletionIdForTest(&runtime, source, "cancelled-id");
    try std.testing.expect(!completed[0]);
    try std.testing.expectEqual(
        LegacyUrlCompletionCandidate.Status.early,
        completions.legacy_url_completion_candidates.items[0].status,
    );

    completions.endLegacyUrlCompletionWindow(source, 0, window);
    window_active = false;
    const next_window = try beginLegacyUrlWindowForTest(&runtime, source, 0);
    defer completions.endLegacyUrlCompletionWindow(source, 0, next_window);
    try std.testing.expectError(
        error.McpDuplicateElicitationId,
        registerLegacyUrlCandidatesForTest(&runtime, source, 0, next_window, &ids),
    );
}

test "legacy URL waiter registration is serialized with auth invalidation" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try appendLegacyUrlServerForTest(&runtime);
    const ids = [_][]const u8{"same-id"};
    var completed = [_]bool{false};
    var waiter = legacyUrlWaiterForTest(&runtime, &ids, &completed, 4);
    waiter.binding.auth_generation = 4;
    try std.testing.expectError(error.Cancelled, registerLegacyUrlWaiterForTest(&runtime, &waiter));

    waiter.binding.auth_generation = 5;
    try registerLegacyUrlWaiterForTest(&runtime, &waiter);
    server_auth.advanceAuthGeneration(runtime.servers.items[0]);
    try std.testing.expectEqual(
        tool_mcp_runtime.LegacyUrlCompletionStatus.cancelled,
        waiter.signal.status.load(.acquire),
    );
    try std.testing.expect(waiter.signal.wake.load(.acquire));
    runtime.completions.unregisterLegacyUrlWaiter(&waiter);
}

test "logout rollback preserves active legacy completion authority" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try appendLegacyUrlServerForTest(&runtime);
    const server = runtime.servers.items[0];
    const ids = [_][]const u8{"rollback-id"};
    const source = legacy_url_test_source;
    const completions = &runtime.completions;
    try registerLegacyUrlCandidatesForTest(&runtime, source, completions.runtime_generation, null, &ids);
    var completed = [_]bool{false};
    var waiter = legacyUrlWaiterForTest(&runtime, &ids, &completed, 4);
    try registerLegacyUrlWaiterForTest(&runtime, &waiter);
    defer completions.unregisterLegacyUrlWaiter(&waiter);

    var detached = server_auth.detachAuthForLogout(server);
    defer detached.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 5), server.auth_generation.load(.acquire));
    try std.testing.expectEqual(
        tool_mcp_runtime.LegacyUrlCompletionStatus.pending,
        waiter.signal.status.load(.acquire),
    );
    try routeLegacyCompletionIdForTest(&runtime, source, "rollback-id");
    try std.testing.expect(!completed[0]);
    try std.testing.expectEqual(
        LegacyUrlCompletionCandidate.Status.logout_fenced,
        completions.legacy_url_completion_candidates.items[0].status,
    );

    server_auth.restoreAuthAfterLogout(server, &detached);
    runtime.replayLogoutFencedLegacyUrlCompletions(server.config.name);
    try std.testing.expect(completed[0]);
    try std.testing.expectEqual(
        tool_mcp_runtime.LegacyUrlCompletionStatus.completed,
        waiter.signal.status.load(.acquire),
    );
}

test "logout rollback preserves early legacy completion authority" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try appendLegacyUrlServerForTest(&runtime);
    const server = runtime.servers.items[0];
    const source = legacy_url_test_source;
    const completions = &runtime.completions;
    const generation = completions.runtime_generation;
    const ids = [_][]const u8{"early-rollback-id"};
    const window = try beginLegacyUrlWindowForTest(&runtime, source, generation);
    var window_active = true;
    defer if (window_active) completions.endLegacyUrlCompletionWindow(source, generation, window);

    var detached = server_auth.detachAuthForLogout(server);
    defer detached.deinit(alloc);
    try routeLegacyCompletionIdForTest(&runtime, source, "early-rollback-id");
    try std.testing.expectEqual(@as(usize, 1), completions.early_legacy_url_completions.items.len);
    try std.testing.expect(completions.early_legacy_url_completions.items[0].logout_fenced);
    try registerLegacyUrlCandidatesForTest(&runtime, source, generation, window, &ids);
    try std.testing.expectEqual(
        LegacyUrlCompletionCandidate.Status.logout_fenced,
        completions.legacy_url_completion_candidates.items[0].status,
    );

    var completed = [_]bool{false};
    var waiter = legacyUrlWaiterForTest(&runtime, &ids, &completed, 4);
    try registerLegacyUrlWaiterForTest(&runtime, &waiter);
    defer completions.unregisterLegacyUrlWaiter(&waiter);
    try std.testing.expect(!completed[0]);
    try std.testing.expectEqual(
        tool_mcp_runtime.LegacyUrlCompletionStatus.pending,
        waiter.signal.status.load(.acquire),
    );

    server_auth.restoreAuthAfterLogout(server, &detached);
    runtime.replayLogoutFencedLegacyUrlCompletions(server.config.name);
    try std.testing.expect(completed[0]);
    try std.testing.expectEqual(
        tool_mcp_runtime.LegacyUrlCompletionStatus.completed,
        waiter.signal.status.load(.acquire),
    );
    try std.testing.expectEqual(
        LegacyUrlCompletionCandidate.Status.handled,
        completions.legacy_url_completion_candidates.items[0].status,
    );
    completions.endLegacyUrlCompletionWindow(source, generation, window);
    window_active = false;

    // A completion journaled before the fence is fenced when its candidate registers.
    const pre_fence_ids = [_][]const u8{"pre-fence-rollback-id"};
    const pre_fence_window = try beginLegacyUrlWindowForTest(&runtime, source, generation);
    var pre_fence_window_active = true;
    defer if (pre_fence_window_active) completions.endLegacyUrlCompletionWindow(source, generation, pre_fence_window);
    try routeLegacyCompletionIdForTest(&runtime, source, "pre-fence-rollback-id");
    try std.testing.expectEqual(@as(usize, 1), completions.early_legacy_url_completions.items.len);
    try std.testing.expect(!completions.early_legacy_url_completions.items[0].logout_fenced);

    var pre_fence_detached = server_auth.detachAuthForLogout(server);
    defer pre_fence_detached.deinit(alloc);
    try registerLegacyUrlCandidatesForTest(&runtime, source, generation, pre_fence_window, &pre_fence_ids);
    try std.testing.expectEqual(
        LegacyUrlCompletionCandidate.Status.early,
        completions.legacy_url_completion_candidates.items[1].status,
    );
    var pre_fence_completed = [_]bool{false};
    var pre_fence_waiter = legacyUrlWaiterForTest(&runtime, &pre_fence_ids, &pre_fence_completed, 5);
    try registerLegacyUrlWaiterForTest(&runtime, &pre_fence_waiter);
    defer completions.unregisterLegacyUrlWaiter(&pre_fence_waiter);
    try std.testing.expectEqual(
        LegacyUrlCompletionCandidate.Status.logout_fenced,
        completions.legacy_url_completion_candidates.items[1].status,
    );
    try std.testing.expect(!pre_fence_completed[0]);
    server_auth.restoreAuthAfterLogout(server, &pre_fence_detached);
    runtime.replayLogoutFencedLegacyUrlCompletions(server.config.name);
    try std.testing.expect(pre_fence_completed[0]);
    try std.testing.expectEqual(
        tool_mcp_runtime.LegacyUrlCompletionStatus.completed,
        pre_fence_waiter.signal.status.load(.acquire),
    );
    completions.endLegacyUrlCompletionWindow(source, generation, pre_fence_window);
    pre_fence_window_active = false;

    // A committed logout discards fenced authority instead of replaying it.
    const committed_ids = [_][]const u8{"early-committed-id"};
    const committed_window = try beginLegacyUrlWindowForTest(&runtime, source, generation);
    defer completions.endLegacyUrlCompletionWindow(source, generation, committed_window);
    var committed_detached = server_auth.detachAuthForLogout(server);
    defer committed_detached.deinit(alloc);
    try routeLegacyCompletionIdForTest(&runtime, source, "early-committed-id");
    try registerLegacyUrlCandidatesForTest(&runtime, source, generation, committed_window, &committed_ids);
    var committed = [_]bool{false};
    var committed_waiter = legacyUrlWaiterForTest(&runtime, &committed_ids, &committed, 6);
    try registerLegacyUrlWaiterForTest(&runtime, &committed_waiter);
    defer completions.unregisterLegacyUrlWaiter(&committed_waiter);
    try std.testing.expect(!committed[0]);
    server_auth.advanceAuthGeneration(server);
    try std.testing.expectEqual(
        tool_mcp_runtime.LegacyUrlCompletionStatus.cancelled,
        committed_waiter.signal.status.load(.acquire),
    );
    try std.testing.expect(!committed[0]);
    try std.testing.expectEqual(@as(usize, 0), completions.legacy_url_completion_candidates.items.len);
    try std.testing.expectEqual(@as(usize, 0), completions.early_legacy_url_completions.items.len);
    server.auth_logout_in_progress.store(false, .release);
}

test "logout releases completion arbitration before draining active legacy HTTP" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    const client = try alloc.create(legacy_streamable_http.Client);
    client.* = .{
        .owner_allocator = alloc,
        .url = "",
        .static_headers = &.{},
        .version = .v2025_11_25,
        .session_id = null,
    };
    try runtime.appendOwnedServer(.{
        .config = .{ .name = try alloc.dupe(u8, "server") },
        .legacy_http = client,
        .state = .init(.ready),
        .connection_generation = 2,
        .catalog_generation = 3,
        .auth_generation = .init(5),
    });
    try std.testing.expect(client.acquireUse());
    var lease_active = true;

    const ids = [_][]const u8{"same-id"};
    var completed = [_]bool{false};
    var waiter = legacyUrlWaiterForTest(&runtime, &ids, &completed, 4);
    try registerLegacyUrlWaiterForTest(&runtime, &waiter);
    var waiter_registered = true;

    const Logout = struct {
        runtime: *McpRuntime,
        server: *McpServer,
        detached: *std.Io.Event,
        finished: *std.atomic.Value(bool),

        fn run(self: @This()) void {
            var transport = server_auth.detachTransportForLogout(&self.runtime.completions, self.server);
            self.detached.set(std.testing.io);
            transport.deinit(false);
            self.finished.store(true, .release);
        }
    };
    var detached: std.Io.Event = .unset;
    var finished = std.atomic.Value(bool).init(false);
    const thread = try io_mod.spawnThread(.{}, Logout.run, .{Logout{
        .runtime = &runtime,
        .server = runtime.servers.items[0],
        .detached = &detached,
        .finished = &finished,
    }});
    var joined = false;
    defer {
        if (waiter_registered) runtime.completions.unregisterLegacyUrlWaiter(&waiter);
        if (lease_active) client.releaseUse();
        if (!joined) thread.join();
    }

    try detached.waitTimeout(std.testing.io, test_wait_timeout);
    try std.testing.expect(!finished.load(.acquire));
    try std.testing.expectEqual(
        tool_mcp_runtime.LegacyUrlCompletionStatus.cancelled,
        waiter.signal.status.load(.acquire),
    );

    const Capture = struct {
        accepted: usize = 0,

        fn accept(
            raw: *anyopaque,
            _: tool_mcp_runtime.InputOrigin,
            _: []const u8,
        ) tool_mcp_runtime.LegacyUrlAcceptTransition {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.accepted += 1;
            return .awaiting_completion;
        }

        fn consume(
            _: *anyopaque,
            _: tool_mcp_runtime.LegacyUrlCompletion,
        ) tool_mcp_runtime.LegacyUrlConsumeTransition {
            return .missing;
        }

        fn publish(_: *anyopaque, _: []u8) void {}
    };
    var capture = Capture{};
    try std.testing.expect(runtime.acceptLegacyUrlCompletion(legacyUrlOriginForTest(&runtime, 4), "acp-id", .{
        .context = @ptrCast(&capture),
        .accept = Capture.accept,
        .consume = Capture.consume,
        .publish = Capture.publish,
    }) == null);
    try std.testing.expectEqual(@as(usize, 0), capture.accepted);

    runtime.completions.unregisterLegacyUrlWaiter(&waiter);
    waiter_registered = false;
    client.releaseUse();
    lease_active = false;
    thread.join();
    joined = true;
    try std.testing.expect(finished.load(.acquire));
}

test "legacy URL waiter publication is allocator-safe and retirement wakes it" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var failed_runtime = McpRuntime.init(failing.allocator());
    defer failed_runtime.deinit();
    const ids = [_][]const u8{"one"};
    var completed = [_]bool{false};
    var failed_waiter = legacyUrlWaiterForTest(&failed_runtime, &ids, &completed, 1);
    try std.testing.expectError(
        error.OutOfMemory,
        registerLegacyUrlWaiterUncheckedForTest(&failed_runtime, &failed_waiter),
    );
    try std.testing.expectEqual(@as(usize, 0), failed_runtime.completions.legacy_url_waiters.items.len);

    var runtime = McpRuntime.init(std.testing.allocator);
    var waiter = failed_waiter;
    try registerLegacyUrlWaiterUncheckedForTest(&runtime, &waiter);
    runtime.retireAndWait();
    try std.testing.expectEqual(
        tool_mcp_runtime.LegacyUrlCompletionStatus.cancelled,
        waiter.signal.status.load(.acquire),
    );
    try std.testing.expect(waiter.signal.wake.load(.acquire));
    runtime.completions.unregisterLegacyUrlWaiter(&waiter);
    runtime.deinit();
}

test "runtime retirement cancels a committed stdio tool call before waiting for its lease" {
    test_config.setForTest(&.{ .mcp_protocol_version = modern_protocol_version });
    defer test_config.restoreForTest();
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires POSIX shell process groups");
    var signal: TestWriteSignal = undefined;
    signal.install("\"method\":\"tools/call\"");
    defer signal.deinit();

    const alloc = std.testing.allocator;
    const shell_server =
        \\while IFS= read -r line; do
        \\  id=${line#*'"id":'}
        \\  id=${id%%,*}
        \\  case "$line" in
        \\    *'"method":"server/discover"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":0,"result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{}}}}'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","ttlMs":60000,"tools":[{"name":"echo","description":"Echo","inputSchema":{"type":"object"}}]}}\n' "$id"
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      ;;
        \\    *'"method":"notifications/cancelled"'*)
        \\      exit 0
        \\      ;;
        \\    *)
        \\      exit 3
        \\      ;;
        \\  esac
        \\done
    ;

    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    var config = try shellMcpConfigForTest(alloc, "retire", shell_server);
    config.operation_timeout_ms = 60_000;
    try runtime.addServer(config);
    runtime.connectAll(.{});
    try std.testing.expect(runtime.hasTool("mcp_retire_echo"));

    const Call = struct {
        runtime: *McpRuntime,
        caller_cancel: *std.atomic.Value(bool),
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            if (!self.runtime.acquireUse()) {
                self.err = error.McpRuntimeUnavailable;
                return;
            }
            defer self.runtime.releaseUse();
            const result = self.runtime.callToolByNameWithOptions(
                std.testing.allocator,
                "mcp_retire_echo",
                "{}",
                tool_result_limits.default_max_tool_result_bytes,
                .{ .cancel_flag = self.caller_cancel },
            ) catch |err| {
                self.err = err;
                return;
            };
            if (result) |value| {
                var owned = value;
                owned.deinit(std.testing.allocator);
            }
        }
    };

    var caller_cancel = std.atomic.Value(bool).init(false);
    var call = Call{ .runtime = &runtime, .caller_cancel = &caller_cancel };
    const call_thread = try io_mod.spawnThread(.{}, Call.run, .{&call});
    var joined = false;
    defer if (!joined) {
        caller_cancel.store(true, .release);
        call_thread.join();
    };

    const dispatcher = runtime.servers.items[0].dispatcher.?;
    try signal.committed.waitTimeout(std.testing.io, test_wait_timeout);
    const Retirement = struct {
        runtime: *McpRuntime,
        finished: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            self.runtime.retireAndWait();
            self.finished.set(std.testing.io);
        }
    };
    var retirement = Retirement{ .runtime = &runtime };
    const retirement_thread = try io_mod.spawnThread(.{}, Retirement.run, .{&retirement});
    defer {
        caller_cancel.store(true, .release);
        retirement_thread.join();
    }
    try retirement.finished.waitTimeout(std.testing.io, test_wait_timeout);
    call_thread.join();
    joined = true;

    try std.testing.expectEqual(error.Cancelled, call.err.?);
    try std.testing.expect(!caller_cancel.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), dispatcher.pendingRequestCount());
}

test "MCP oversized frame result is structured and bounded" {
    const alloc = std.testing.allocator;
    const cap_bytes = mcpResponseFrameCap(1024);

    const result = try tool_result.frame_too_large_result(
        alloc,
        "filesystem",
        "mcp_filesystem_dump",
        cap_bytes,
    );
    defer alloc.free(result);

    try std.testing.expect(result.len <= 1024);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result, .{});
    defer parsed.deinit();

    try std.testing.expectEqualStrings("filesystem", parsed.value.object.get("server").?.string);
    try std.testing.expectEqualStrings("mcp_filesystem_dump", parsed.value.object.get("tool").?.string);
    const err = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("response_frame_too_large", err.get("kind").?.string);
    try std.testing.expectEqual(@as(i64, @intCast(cap_bytes)), err.get("cap_bytes").?.integer);
}

test "response payload classification enforces modern result types and envelope shape" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { json: []const u8, protocol: StdioProtocol, expected: ?anyerror }{
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"complete\",\"tools\":[]}}", .protocol = .modern, .expected = null },
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[]}}", .protocol = .legacy, .expected = null },
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[]}}", .protocol = .modern, .expected = error.McpMissingResultType },
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"input_required\"}}", .protocol = .modern, .expected = error.McpUnsupportedResultType },
        .{ .json = "{\"id\":1,\"result\":{\"resultType\":\"complete\"}}", .protocol = .modern, .expected = error.McpInvalidJson },
        .{ .json = "{\"jsonrpc\":\"1.0\",\"id\":1,\"result\":{\"resultType\":\"complete\"}}", .protocol = .modern, .expected = error.McpInvalidJson },
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":1}", .protocol = .modern, .expected = error.McpInvalidJson },
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"complete\"},\"error\":{\"code\":-1,\"message\":\"ambiguous\"}}", .protocol = .modern, .expected = error.McpInvalidJson },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.json, .{});
        defer parsed.deinit();
        if (case.expected) |expected| {
            try std.testing.expectError(expected, classifyResponsePayload(parsed.value, case.protocol));
        } else switch (try classifyResponsePayload(parsed.value, case.protocol)) {
            .complete => {},
            .protocol_error => return error.TestUnexpectedResult,
        }
    }

    var unsupported = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32022,\"message\":\"Unsupported protocol version\",\"data\":{\"supported\":[\"2026-07-28\"],\"requested\":\"1900-01-01\"}}}",
        .{},
    );
    defer unsupported.deinit();
    switch (try classifyResponsePayload(unsupported.value, .modern)) {
        .complete => return error.TestUnexpectedResult,
        .protocol_error => |protocol_error| {
            try std.testing.expectEqual(unsupported_protocol_version_code, protocol_error.code);
            try std.testing.expectEqualStrings("Unsupported protocol version", protocol_error.message);
            const data = protocol_error.data orelse return error.TestExpectedEqual;
            try std.testing.expectEqualStrings("1900-01-01", data.object.get("requested").?.string);
            try std.testing.expectEqualStrings(modern_protocol_version, data.object.get("supported").?.array.items[0].string);
        },
    }
}

test "legacy stdio initialization accepts supported counters and rejects unknown versions" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { json: []const u8, expected: union(enum) { observed: LegacyInitializeObservation, failed: anyerror } }{
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{},\"serverInfo\":{\"name\":\"legacy\",\"version\":\"1\"}}}",
            .expected = .{ .observed = .{ .accepted = .v2024_11_05 } },
        },
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":0,\"error\":{\"code\":-32602,\"message\":\"Unsupported protocol version\",\"data\":{\"supported\":[\"2024-11-05\"],\"requested\":\"2025-11-25\"}}}",
            .expected = .{ .observed = .{ .unsupported = .v2024_11_05 } },
        },
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":0,\"error\":{\"code\":-32602,\"message\":\"Invalid client capabilities\"}}",
            .expected = .{ .failed = error.McpInitFailed },
        },
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2030-01-01\",\"capabilities\":{},\"serverInfo\":{\"name\":\"future\",\"version\":\"1\"}}}",
            .expected = .{ .failed = error.McpUnsupportedProtocolVersion },
        },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.json, .{});
        defer parsed.deinit();
        switch (case.expected) {
            .observed => |expected| try std.testing.expectEqual(
                expected,
                try classifyLegacyInitializeResponse(parsed.value, .v2025_11_25),
            ),
            .failed => |err| try std.testing.expectError(
                err,
                classifyLegacyInitializeResponse(parsed.value, .v2025_11_25),
            ),
        }
    }
}

test "discovery classification separates modern negotiation from legacy fallback" {
    const Expected = union(enum) {
        modern,
        legacy: LegacyVersion,
        protocol_error: i64,
        invalid: anyerror,
    };
    const cases = [_]struct { json: []const u8, expected: Expected }{
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"resultType\":\"complete\",\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{\"tools\":{}}}}",
            .expected = .modern,
        },
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":0,\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}",
            .expected = .{ .legacy = .v2025_11_25 },
        },
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":0,\"error\":{\"code\":-32602,\"message\":\"Missing modern request metadata\"}}",
            .expected = .{ .legacy = .v2025_11_25 },
        },
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":0,\"error\":{\"code\":-32022,\"message\":\"Unsupported protocol version\",\"data\":{\"supported\":[\"2024-11-05\"],\"requested\":\"2026-07-28\"}}}",
            .expected = .{ .legacy = .v2024_11_05 },
        },
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":0,\"error\":{\"code\":-32022,\"message\":\"Unsupported protocol version\",\"data\":{\"supported\":[\"2025-11-25\"],\"requested\":\"2026-07-28\"}}}",
            .expected = .{ .legacy = .v2025_11_25 },
        },
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":0,\"error\":{\"code\":-32022,\"message\":\"Unsupported protocol version\",\"data\":{\"supported\":[\"2024-11-05\",1],\"requested\":\"2026-07-28\"}}}",
            .expected = .{ .protocol_error = unsupported_protocol_version_code },
        },
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":0,\"error\":{\"code\":-32022,\"message\":\"Unsupported protocol version\",\"data\":{\"supported\":[\"2024-11-05\"],\"requested\":\"2025-11-25\"}}}",
            .expected = .{ .protocol_error = unsupported_protocol_version_code },
        },
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":0,\"error\":{\"code\":-32021,\"message\":\"Missing required client capability\",\"data\":{\"capability\":\"roots\"}}}",
            .expected = .{ .protocol_error = missing_required_client_capability_code },
        },
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"resultType\":\"complete\",\"supportedVersions\":[\"2025-11-25\"],\"capabilities\":{}}}",
            .expected = .{ .legacy = .v2025_11_25 },
        },
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{}}}",
            .expected = .{ .invalid = error.McpMissingResultType },
        },
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{}}",
            .expected = .{ .invalid = error.McpMissingResultType },
        },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.json, .{});
        defer parsed.deinit();
        switch (case.expected) {
            .invalid => |err| try std.testing.expectError(err, classifyDiscoveryResponse(parsed.value)),
            .modern => try std.testing.expectEqual(DiscoveryOutcome.modern, try classifyDiscoveryResponse(parsed.value)),
            .legacy => |version| switch (try classifyDiscoveryResponse(parsed.value)) {
                .legacy_fallback => |actual| try std.testing.expectEqual(version, actual),
                else => return error.TestUnexpectedResult,
            },
            .protocol_error => |code| switch (try classifyDiscoveryResponse(parsed.value)) {
                .modern_protocol_error => |protocol_error| try std.testing.expectEqual(code, protocol_error.code),
                else => return error.TestUnexpectedResult,
            },
        }
    }
}

fn shellMcpConfigForTest(alloc: Allocator, name: []const u8, script: []const u8) !McpServerConfig {
    const owned_name = try mem_utils.dupe(alloc, name);
    errdefer mem_utils.free(alloc, owned_name);
    const command = try mem_utils.dupe(alloc, "sh");
    errdefer mem_utils.free(alloc, command);
    const args = try alloc.alloc([]const u8, 2);
    errdefer mem_utils.free(alloc, args);
    args[0] = try mem_utils.dupe(alloc, "-c");
    errdefer mem_utils.free(alloc, args[0]);
    args[1] = try mem_utils.dupe(alloc, script);
    errdefer mem_utils.free(alloc, args[1]);
    return .{
        .name = owned_name,
        .command = command,
        .args = args,
    };
}

fn shellMcpConfigWithModeForTest(
    alloc: Allocator,
    name: []const u8,
    script: []const u8,
    mode: []const u8,
) !McpServerConfig {
    var config = try shellMcpConfigForTest(alloc, name, script);
    errdefer config.deinit(alloc);
    const args = try alloc.alloc([]const u8, 3);
    errdefer mem_utils.free(alloc, args);
    args[0] = config.args[0];
    args[1] = config.args[1];
    args[2] = try mem_utils.dupe(alloc, mode);
    errdefer mem_utils.free(alloc, args[2]);
    mem_utils.free(alloc, config.args);
    config.args = args;
    return config;
}

const resource_resolution_shell_server =
    \\mode=$0
    \\while IFS= read -r line; do
    \\  id=${line#*'"id":'}
    \\  id=${id%%,*}
    \\  case "$line" in
    \\    *'"method":"server/discover"'*)
    \\      printf '%s\n' '{"jsonrpc":"2.0","id":0,"result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{},"resources":{}}}}'
    \\      ;;
    \\    *'"method":"tools/list"'*)
    \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","ttlMs":60000,"tools":[]}}\n' "$id"
    \\      ;;
    \\    *'"method":"resources/list"'*)
    \\      if [ "$mode" = exact ]; then
    \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","ttlMs":60000,"resources":[{"uri":"memory://exact","name":"exact"}]}}\n' "$id"
    \\      else
    \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","ttlMs":60000,"resources":[]}}\n' "$id"
    \\      fi
    \\      ;;
    \\    *'"method":"resources/templates/list"'*)
    \\      case "$mode" in
    \\        exact) exit 7 ;;
    \\        invalid) printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","nextCursor":"","resourceTemplates":[]}}\n' "$id" ;;
    \\        cancel) : ;;
    \\        missing) printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","ttlMs":60000,"resourceTemplates":[]}}\n' "$id" ;;
    \\        *) exit 9 ;;
    \\      esac
    \\      ;;
    \\    *'"method":"notifications/cancelled"'*)
    \\      ;;
    \\    *'"method":"resources/read"'*'memory://exact'*)
    \\      if [ "$mode" != exact ]; then exit 8; fi
    \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","contents":[{"uri":"memory://exact","text":"exact-resource"}]}}\n' "$id"
    \\      ;;
    \\    *'"method":"resources/read"'*)
    \\      exit 8
    \\      ;;
    \\    *)
    \\      exit 3
    \\      ;;
    \\  esac
    \\done
;

fn acceptResourceInputForTest(
    context: *anyopaque,
    alloc: Allocator,
    origin: tool_mcp_runtime.InputOrigin,
    required: tool_mcp_runtime.InputRequired,
) anyerror![]const u8 {
    const calls: *usize = @ptrCast(@alignCast(context));
    calls.* += 1;
    if (std.mem.find(u8, required.input_requests_json, "confirm") == null or
        required.request_state_json == null)
    {
        return error.TestUnexpectedResult;
    }
    if (!std.mem.eql(u8, origin.server_name, "mrtr-cache") or
        origin.operation != .resources_read)
    {
        return error.TestUnexpectedResult;
    }
    return mem_utils.dupe(alloc, "{\"confirm\":{\"action\":\"accept\",\"content\":{\"confirmed\":true}}}");
}

fn expectResourceText(result: ResourceReadResult, expected: []const u8) !void {
    try std.testing.expectEqual(@as(usize, 1), result.contents.len);
    switch (result.contents[0].data) {
        .text => |text| try std.testing.expectEqualStrings(expected, text),
        .blob => return error.TestUnexpectedResult,
    }
}

fn expectTestProcessExited(pid: std.posix.pid_t) !void {
    if (comptime builtin.os.tag == .linux) {
        const result = std.os.linux.pidfd_open(pid, 0);
        switch (std.os.linux.errno(result)) {
            .SUCCESS => {},
            .SRCH => return,
            .NOSYS => return test_tier.skip(.platform_unsupported, "kernel lacks pidfd process-exit notifications"),
            else => return error.TestProcessExitWatchFailed,
        }
        const fd: std.posix.fd_t = @intCast(result);
        defer _ = std.c.close(fd);
        var pollfds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        while (true) {
            const count = std.c.poll(&pollfds, pollfds.len, 2_000);
            if (count > 0) {
                try std.testing.expect(pollfds[0].revents & std.posix.POLL.IN != 0);
                return;
            }
            if (count == 0) return error.TestProcessStillRunning;
            if (std.posix.errno(count) != .INTR) return error.TestProcessExitWatchFailed;
        }
    } else if (comptime builtin.os.tag == .macos or builtin.os.tag == .freebsd or builtin.os.tag == .netbsd or builtin.os.tag == .openbsd or builtin.os.tag == .dragonfly) {
        const fd = std.c.kqueue();
        if (fd < 0) return error.TestProcessExitWatchFailed;
        defer _ = std.c.close(fd);
        const change = std.c.Kevent{
            .ident = @intCast(pid),
            .filter = std.c.EVFILT.PROC,
            .flags = std.c.EV.ADD | std.c.EV.ONESHOT,
            .fflags = std.c.NOTE.EXIT,
            .data = 0,
            .udata = 0,
        };
        var event: [1]std.c.Kevent = undefined;
        const timeout = std.c.timespec{ .sec = 2, .nsec = 0 };
        const count = std.c.kevent(fd, @ptrCast(&change), 1, &event, 1, &timeout);
        if (count < 0 and std.posix.errno(count) == .SRCH) return;
        if (count != 1) return error.TestProcessStillRunning;
        if (event[0].flags & std.c.EV.ERROR != 0) {
            if (event[0].data == @intFromEnum(std.posix.E.SRCH)) return;
            return error.TestProcessExitWatchFailed;
        }
        try std.testing.expect(event[0].fflags & std.c.NOTE.EXIT != 0);
    } else {
        return test_tier.skip(.platform_unsupported, "process-exit notifications require pidfd or kqueue");
    }
}

test "server_transport.connectServer completes NDJSON handshake against a real stdio server" {
    test_config.setForTest(&.{ .mcp_protocol_version = modern_protocol_version });
    defer test_config.restoreForTest();
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    const alloc = std.testing.allocator;
    const shell_server =
        \\trap '' TERM
        \\sleep 60 &
        \\grandchild=$!
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"server/discover"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":0,"error":{"code":-32601,"message":"Method not found"}}'
        \\      ;;
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":0,"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"shell","version":"0"},"instructions":"%s"}}\n' "$grandchild"
        \\      ;;
        \\    *'"method":"notifications/initialized"'*)
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"echo","description":"Echo text","inputSchema":{"type":"object","properties":{"text":{"type":"string"}}}}]}}'
        \\      ;;
        \\    *)
        \\      exit 3
        \\      ;;
        \\  esac
        \\done
    ;

    var server = McpServer{ .config = try shellMcpConfigForTest(alloc, "ndjson", shell_server) };
    defer server.deinit(alloc);

    var used = tool_names.Registry.init(alloc);
    defer used.deinit();

    try server_transport.connectServer(alloc, &server, .{}, &used, .{});

    try std.testing.expectEqual(ServerState.ready, server.state.load(.acquire));
    try std.testing.expectEqual(StdioProtocol.legacy, server.stdio_protocol);
    try std.testing.expectEqual(@as(usize, 1), server.tool_catalog.tools.items.len);
    try std.testing.expectEqualStrings("echo", server.tool_catalog.tools.items[0].original_name);
    try std.testing.expectEqualStrings("mcp_ndjson_echo", server.tool_catalog.tools.items[0].prefixed_name);
    const grandchild_pid = try std.fmt.parseInt(std.posix.pid_t, server.instructions.?, 10);

    server.disconnect();
    try expectTestProcessExited(grandchild_pid);
}

test "server identity projection preserves independently optional modern fields" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        json: []const u8,
        name: ?[]const u8,
        version: ?[]const u8,
    }{
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"_meta\":{\"io.modelcontextprotocol/serverInfo\":{\"name\":\"modern-meta\",\"version\":\"2.0.0\"}}}}",
            .name = "modern-meta",
            .version = "2.0.0",
        },
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"_meta\":{\"io.modelcontextprotocol/serverInfo\":{\"name\":\"AWSKnowledgeMCP\",\"version\":\"\"}}}}",
            .name = "AWSKnowledgeMCP",
            .version = null,
        },
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"serverInfo\":{\"name\":\"name-only\"}}}",
            .name = "name-only",
            .version = null,
        },
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"serverInfo\":{\"version\":\"1.2.3\"}}}",
            .name = null,
            .version = "1.2.3",
        },
        .{
            .json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}",
            .name = null,
            .version = null,
        },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.json, .{});
        defer parsed.deinit();
        const identity = try parseServerIdentity(parsed.value);
        if (case.name) |expected| {
            try std.testing.expectEqualStrings(expected, identity.name.?);
        } else {
            try std.testing.expect(identity.name == null);
        }
        if (case.version) |expected| {
            try std.testing.expectEqualStrings(expected, identity.version.?);
        } else {
            try std.testing.expect(identity.version == null);
        }
    }

    var invalid = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"serverInfo\":{\"name\":1}}}",
        .{},
    );
    defer invalid.deinit();
    try std.testing.expectError(
        error.McpInvalidResult,
        parseServerIdentity(invalid.value),
    );
}

test "modern MCP calls delegate unsupported schema assertions to the server" {
    test_config.setForTest(&.{ .mcp_protocol_version = modern_protocol_version });
    defer test_config.restoreForTest();
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    const alloc = std.testing.allocator;
    const shell_server =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"server/discover"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":0,"result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{}}}}'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","ttlMs":60000,"tools":[{"name":"local","inputSchema":{"type":"object","properties":{"email":{"type":"string"}},"required":["email"]}},{"name":"provider_pattern","inputSchema":{"type":"object","properties":{"email":{"type":"string","pattern":"^(?!\\.)(?!.*\\.\\.)[A-Za-z0-9_+.-]+@[A-Za-z0-9.-]+$"}},"required":["email"]},"outputSchema":{"type":"object","properties":{"email":{"type":"string","pattern":"^(?!\\.)(?!.*\\.\\.)[A-Za-z0-9_+.-]+@[A-Za-z0-9.-]+$"}},"required":["email"]}}]}}'
        \\      ;;
        \\    *'"method":"tools/call"'*'"email":"person@example.com"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"resultType":"complete","content":[{"type":"text","text":"accepted"}],"structuredContent":{"email":"person@example.com"}}}'
        \\      ;;
        \\    *'"method":"tools/call"'*'"name":"local"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":2,"error":{"code":-32602,"message":"email required by server"}}'
        \\      ;;
        \\    *)
        \\      exit 3
        \\      ;;
        \\  esac
        \\done
    ;

    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(try shellMcpConfigForTest(alloc, "provider", shell_server));
    runtime.connectAll(.{});

    const server = runtime.servers.items[0];
    try std.testing.expectEqual(ServerState.ready, server.state.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), server.tool_catalog.tools.items.len);
    const valid = try runtime.validateToolArgumentsByNameWithAccess(
        alloc,
        "mcp_provider_provider_pattern",
        \\{"email":"person@example.com"}
    ,
        .unrestricted,
    );
    switch (valid) {
        .valid => |generation| try std.testing.expectEqual(runtime.generation, generation),
        .invalid, .not_available => return error.TestUnexpectedResult,
    }
    var rejected = (try runtime.callToolByName(
        alloc,
        "mcp_provider_local",
        "{}",
        tool_result_limits.default_max_tool_result_bytes,
    )).?;
    defer rejected.deinit(alloc);
    try std.testing.expectEqual(tool_mcp_runtime.CallStatus.protocol_failure, rejected.status);
    try std.testing.expect(std.mem.find(u8, rejected.model_output, "email required by server") != null);

    const result = (try runtime.callToolByName(
        alloc,
        "mcp_provider_provider_pattern",
        \\{"email":"person@example.com"}
    ,
        tool_result_limits.default_max_tool_result_bytes,
    )).?;
    defer alloc.free(result.model_output);
    try std.testing.expect(std.mem.find(u8, result.model_output, "accepted") != null);

    server.disconnect();
}

test "resource reads resolve through catalogs and propagate template catalog errors" {
    test_config.setForTest(&.{ .mcp_protocol_version = modern_protocol_version });
    defer test_config.restoreForTest();
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    const alloc = std.testing.allocator;
    const cases = [_]struct { mode: []const u8, uri: []const u8, expected: ?anyerror }{
        .{ .mode = "exact", .uri = "memory://exact", .expected = null },
        .{ .mode = "invalid", .uri = "memory://missing", .expected = error.DuplicateCursor },
        .{ .mode = "missing", .uri = "memory://missing", .expected = error.McpResourceNotFound },
    };
    for (cases) |case| {
        var runtime = McpRuntime.init(alloc);
        defer runtime.deinit();
        try runtime.addServer(try shellMcpConfigWithModeForTest(alloc, case.mode, resource_resolution_shell_server, case.mode));
        runtime.connectAll(.{});
        try std.testing.expectEqual(ServerState.ready, runtime.servers.items[0].state.load(.acquire));
        if (case.expected) |expected| {
            try std.testing.expectError(expected, runtime.readResource(alloc, case.mode, case.uri, .{}));
        } else {
            var result = try runtime.readResource(alloc, case.mode, case.uri, .{});
            defer result.deinit(alloc);
            try expectResourceText(result, "exact-resource");
        }
    }
}

test "resource template discovery cancellation is not converted to not found" {
    test_config.setForTest(&.{ .mcp_protocol_version = modern_protocol_version });
    defer test_config.restoreForTest();
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    var signal: TestWriteSignal = undefined;
    signal.install("\"method\":\"resources/templates/list\"");
    defer signal.deinit();
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(try shellMcpConfigWithModeForTest(
        alloc,
        "cancel-template-pages",
        resource_resolution_shell_server,
        "cancel",
    ));
    runtime.connectAll(.{});
    try std.testing.expectEqual(ServerState.ready, runtime.servers.items[0].state.load(.acquire));
    var resources = try runtime.listResources(alloc, "cancel-template-pages", false, null, .unrestricted);
    resources.deinit(alloc);

    var cancel_flag = std.atomic.Value(bool).init(false);
    signal.cancel_flag = &cancel_flag;
    try std.testing.expectError(
        error.Cancelled,
        runtime.readResource(
            alloc,
            "cancel-template-pages",
            "memory://missing",
            .{ .cancel_flag = &cancel_flag },
        ),
    );
}

fn resourceTemplateSnapshotServerForTest(
    templates: []resources_feature.Template,
) McpServer {
    const digest = catalog_freshness.authIdentity(&.{});
    const template_metadata = catalog_freshness.SnapshotMetadata{
        .key = catalog_freshness.authPartition(.public, digest),
        .connection_generation = 0,
        .catalog_generation = 1,
        .fetched_at_ms = 1,
        .expires_at_ms = std.math.maxInt(u64),
        .scope = .public,
        .content_digest = digest,
    };
    return .{
        .config = .{ .name = "allocation-fixture" },
        .resource_catalog = .{
            .catalog = .{
                .items = &.{},
                .fetched_at_ms = 1,
                .expires_at_ms = std.math.maxInt(u64),
                .cache_scope = .public,
            },
            .metadata = catalog_freshness.SnapshotMetadata{
                .key = catalog_freshness.authPartition(.public, digest),
                .connection_generation = 0,
                .catalog_generation = 1,
                .fetched_at_ms = 1,
                .expires_at_ms = std.math.maxInt(u64),
                .scope = .public,
                .content_digest = digest,
            },
            .available = true,
        },
        .resource_template_catalog = .{
            .catalog = .{
                .items = templates,
                .fetched_at_ms = 1,
                .expires_at_ms = std.math.maxInt(u64),
                .cache_scope = .public,
            },
            .metadata = template_metadata,
            .available = true,
        },
    };
}

fn resourceReadPublicationServerForTest(
    descriptors: []resources_feature.Descriptor,
) McpServer {
    const digest = catalog_freshness.authIdentity(&.{});
    const metadata = catalog_freshness.SnapshotMetadata{
        .key = catalog_freshness.authPartition(.public, digest),
        .connection_generation = 1,
        .catalog_generation = 1,
        .fetched_at_ms = 1,
        .expires_at_ms = std.math.maxInt(u64),
        .scope = .public,
        .content_digest = digest,
    };
    return .{
        .config = .{ .name = "resource-read-publication" },
        .connection_generation = 1,
        .stdio_protocol = .modern,
        .negotiated_protocol_version = modern_protocol_version,
        .resource_catalog = .{
            .catalog = .{
                .items = descriptors,
                .fetched_at_ms = 1,
                .expires_at_ms = std.math.maxInt(u64),
                .cache_scope = .public,
            },
            .metadata = metadata,
            .available = true,
        },
    };
}

fn resourceReadPublicationSnapshotForTest(
    server: *const McpServer,
) FeatureIdentitySnapshot {
    return .{
        .server_name = @constCast(server.config.name),
        .identity = @constCast("memory://owned"),
        .kind = .resource,
        .auth_partition = server.resource_catalog.metadata.?.key,
        .connection_generation = server.connection_generation,
        .catalog_generation = server.resource_catalog.metadata.?.catalog_generation,
    };
}

fn fetchedResourceReadForTest(
    alloc: Allocator,
    cache_eligible: bool,
) !FetchedResourceRead {
    const contents = try alloc.alloc(resources_feature.ResourceContent, 1);
    errdefer mem_utils.free(alloc, contents);
    const uri = try mem_utils.dupe(alloc, "memory://owned");
    errdefer mem_utils.free(alloc, uri);
    const text = try mem_utils.dupe(alloc, "owned contents");
    contents[0] = .{ .uri = uri, .data = .{ .text = text } };
    return .{
        .result = .{
            .contents = contents,
            .cache = .{ .ttl_ms = 60_000, .ttl_present = true, .scope = .public },
            .cache_eligible = cache_eligible,
        },
        .auth_identity = null,
        .received_at_ms = 1,
    };
}

fn deinitResourceReadCacheForTest(server: *McpServer, alloc: Allocator) void {
    for (server.resource_read_cache.items) |*entry| entry.deinit(alloc);
    server.resource_read_cache.deinit(alloc);
    server.resource_read_cache = .empty;
}

fn checkResourceReadFinishAllocationFailures(
    alloc: Allocator,
    cache_eligible: bool,
) !void {
    var descriptors = [_]resources_feature.Descriptor{.{
        .uri = @constCast("memory://owned"),
        .name = @constCast("owned"),
    }};
    var server = resourceReadPublicationServerForTest(&descriptors);
    defer deinitResourceReadCacheForTest(&server, alloc);
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    const snapshot = resourceReadPublicationSnapshotForTest(&server);
    const fetched = try fetchedResourceReadForTest(alloc, cache_eligible);
    var result = try feature_operations.finishFetchedResourceRead(
        runtime.featureCatalogs(.{}),
        alloc,
        &server,
        &snapshot,
        "memory://owned",
        fetched,
        test_env.awakeTimestamp(std.math.maxInt(i64)),
        null,
        .unrestricted,
    );
    defer result.deinit(alloc);
    try std.testing.expectEqual(
        @as(usize, @intFromBool(cache_eligible)),
        server.resource_read_cache.items.len,
    );
    try expectResourceText(result, "owned contents");
}

test "resource read publication cancellation and deadline release fetched contents" {
    var descriptors = [_]resources_feature.Descriptor{.{
        .uri = @constCast("memory://owned"),
        .name = @constCast("owned"),
    }};
    var server = resourceReadPublicationServerForTest(&descriptors);
    defer deinitResourceReadCacheForTest(&server, std.testing.allocator);
    var runtime = McpRuntime.init(std.testing.allocator);
    defer runtime.deinit();
    const snapshot = resourceReadPublicationSnapshotForTest(&server);
    var cancel = std.atomic.Value(bool).init(true);
    try std.testing.expectError(
        error.Cancelled,
        feature_operations.finishFetchedResourceRead(
            runtime.featureCatalogs(.{}),
            std.testing.allocator,
            &server,
            &snapshot,
            "memory://owned",
            try fetchedResourceReadForTest(std.testing.allocator, true),
            test_env.awakeTimestamp(std.math.maxInt(i64)),
            &cancel,
            .unrestricted,
        ),
    );
    try std.testing.expectError(
        error.McpRequestTimedOut,
        feature_operations.finishFetchedResourceRead(
            runtime.featureCatalogs(.{}),
            std.testing.allocator,
            &server,
            &snapshot,
            "memory://owned",
            try fetchedResourceReadForTest(std.testing.allocator, true),
            test_env.awakeTimestamp(-1),
            null,
            .unrestricted,
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), server.resource_read_cache.items.len);
}

test "resource read finalization releases every allocation failure with and without caching" {
    for ([_]bool{ true, false }) |cache_eligible| {
        try std.testing.checkAllAllocationFailures(
            std.testing.allocator,
            checkResourceReadFinishAllocationFailures,
            .{cache_eligible},
        );
    }
}

fn expectTemplateSnapshotError(
    expected: anyerror,
    template: []const u8,
    uri: []const u8,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: ?*std.atomic.Value(bool),
) !void {
    var templates = [_]resources_feature.Template{.{
        .uri_template = @constCast(template),
        .name = @constCast("value"),
    }};
    var server = resourceTemplateSnapshotServerForTest(&templates);
    var runtime = McpRuntime.init(std.testing.allocator);
    defer runtime.deinit();
    try std.testing.expectError(
        expected,
        feature_snapshot.snapshotResourceIdentityWithTemplates(
            &runtime.catalog_mutex,
            std.testing.allocator,
            &server,
            uri,
            deadline,
            cancel_flag,
        ),
    );
    try lockRwUntil(&runtime.catalog_mutex, test_env.awakeTimestamp(std.math.maxInt(i64)), null);
    runtime.catalog_mutex.unlock(io_mod.getIo());
}

test "resource template matching bounds work honors operation control and releases the catalog lock" {
    const future = test_env.awakeTimestamp(std.math.maxInt(i64));
    var cancelled = std.atomic.Value(bool).init(true);
    try expectTemplateSnapshotError(
        error.McpResourceTemplateMatchLimitExceeded,
        "memory://{value}" ++ ("a" ** 2047) ++ "b",
        "memory://" ++ ("a" ** 4096),
        future,
        null,
    );
    try expectTemplateSnapshotError(error.Cancelled, "memory://{value}", "memory://accepted", future, &cancelled);
    try expectTemplateSnapshotError(error.McpRequestTimedOut, "memory://{value}", "memory://accepted", test_env.awakeTimestamp(-1), null);
}

test "MRTR-derived resource reads are never reused from the URI cache" {
    test_config.setForTest(&.{ .mcp_protocol_version = modern_protocol_version });
    defer test_config.restoreForTest();
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    const alloc = std.testing.allocator;
    const shell_server =
        \\read_count=0
        \\while IFS= read -r line; do
        \\  id=${line#*'"id":'}
        \\  id=${id%%,*}
        \\  case "$line" in
        \\    *'"method":"server/discover"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":0,"result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{},"resources":{}}}}'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","ttlMs":60000,"tools":[]}}\n' "$id"
        \\      ;;
        \\    *'"method":"resources/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","ttlMs":60000,"resources":[{"uri":"memory://mrtr","name":"mrtr"}]}}\n' "$id"
        \\      ;;
        \\    *'"method":"resources/templates/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","ttlMs":60000,"resourceTemplates":[]}}\n' "$id"
        \\      ;;
        \\    *'"method":"resources/read"'*)
        \\      read_count=$((read_count + 1))
        \\      case "$line" in
        \\        *'"inputResponses"'*)
        \\          printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","ttlMs":60000,"contents":[{"uri":"memory://mrtr","text":"completed-%s"}]}}\n' "$id" "$read_count"
        \\          ;;
        \\        *)
        \\          printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"input_required","inputRequests":{"confirm":{"method":"elicitation/create","params":{"message":"Continue?","requestedSchema":{"type":"object","properties":{"confirmed":{"type":"boolean"}}}}}},"requestState":{"round":%s}}}\n' "$id" "$read_count"
        \\          ;;
        \\      esac
        \\      ;;
        \\    *)
        \\      exit 3
        \\      ;;
        \\  esac
        \\done
    ;

    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(try shellMcpConfigForTest(alloc, "mrtr-cache", shell_server));
    runtime.connectAll(.{});
    try std.testing.expectEqual(ServerState.ready, runtime.servers.items[0].state.load(.acquire));

    var responder_calls: usize = 0;
    const responder = tool_mcp_runtime.InputResponder{
        .context = &responder_calls,
        .capabilities = .{ .form = true },
        .callback = acceptResourceInputForTest,
    };
    var first = try runtime.readResource(
        alloc,
        "mrtr-cache",
        "memory://mrtr",
        .{ .input_responder = responder },
    );
    defer first.deinit(alloc);
    try expectResourceText(first, "completed-2");

    var second = try runtime.readResource(
        alloc,
        "mrtr-cache",
        "memory://mrtr",
        .{ .input_responder = responder },
    );
    defer second.deinit(alloc);
    try expectResourceText(second, "completed-4");
    try std.testing.expectEqual(@as(usize, 2), responder_calls);
}

test "stale resource cache never masks input-required or cancellation" {
    test_config.setForTest(&.{ .mcp_protocol_version = modern_protocol_version });
    defer test_config.restoreForTest();
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    var signal: TestWriteSignal = undefined;
    signal.install("\"method\":\"resources/read\"");
    defer signal.deinit();
    const alloc = std.testing.allocator;
    const shell_server =
        \\mrtr_reads=0
        \\cancel_reads=0
        \\while IFS= read -r line; do
        \\  id=${line#*'"id":'}
        \\  id=${id%%,*}
        \\  case "$line" in
        \\    *'"method":"server/discover"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":0,"result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{},"resources":{}}}}'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","ttlMs":60000,"tools":[]}}\n' "$id"
        \\      ;;
        \\    *'"method":"resources/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","ttlMs":60000,"resources":[{"uri":"memory://mrtr-stale","name":"mrtr"},{"uri":"memory://cancel-stale","name":"cancel"}]}}\n' "$id"
        \\      ;;
        \\    *'"method":"resources/templates/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","ttlMs":60000,"resourceTemplates":[]}}\n' "$id"
        \\      ;;
        \\    *'"method":"resources/read"'*'memory://mrtr-stale'*)
        \\      mrtr_reads=$((mrtr_reads + 1))
        \\      if [ "$mrtr_reads" -eq 1 ]; then
        \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","ttlMs":0,"contents":[{"uri":"memory://mrtr-stale","text":"stale-mrtr"}]}}\n' "$id"
        \\      else
        \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"input_required","inputRequests":{"confirm":{"method":"elicitation/create","params":{"message":"Continue?","requestedSchema":{"type":"object","properties":{"confirmed":{"type":"boolean"}}}}}},"requestState":"mrtr-stale"}}\n' "$id"
        \\      fi
        \\      ;;
        \\    *'"method":"resources/read"'*'memory://cancel-stale'*)
        \\      cancel_reads=$((cancel_reads + 1))
        \\      if [ "$cancel_reads" -eq 1 ]; then
        \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","ttlMs":0,"contents":[{"uri":"memory://cancel-stale","text":"stale-cancel"}]}}\n' "$id"
        \\      else
        \\        :
        \\      fi
        \\      ;;
        \\    *'"method":"notifications/cancelled"'*)
        \\      ;;
        \\    *)
        \\      exit 3
        \\      ;;
        \\  esac
        \\done
    ;

    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(try shellMcpConfigForTest(alloc, "stale-controls", shell_server));
    runtime.connectAll(.{});
    try std.testing.expectEqual(ServerState.ready, runtime.servers.items[0].state.load(.acquire));

    var initial_mrtr = try runtime.readResource(
        alloc,
        "stale-controls",
        "memory://mrtr-stale",
        .{},
    );
    defer initial_mrtr.deinit(alloc);
    try expectResourceText(initial_mrtr, "stale-mrtr");
    try std.testing.expectError(
        error.McpInputRequired,
        runtime.readResource(alloc, "stale-controls", "memory://mrtr-stale", .{}),
    );

    var initial_cancel = try runtime.readResource(
        alloc,
        "stale-controls",
        "memory://cancel-stale",
        .{},
    );
    defer initial_cancel.deinit(alloc);
    try expectResourceText(initial_cancel, "stale-cancel");

    var cancel_flag = std.atomic.Value(bool).init(false);
    signal.cancel_flag = &cancel_flag;
    try std.testing.expectError(
        error.Cancelled,
        runtime.readResource(
            alloc,
            "stale-controls",
            "memory://cancel-stale",
            .{ .cancel_flag = &cancel_flag },
        ),
    );
}

test "modern stdio tool discovery consumes every page and publishes deterministic order" {
    test_config.setForTest(&.{ .mcp_protocol_version = modern_protocol_version });
    defer test_config.restoreForTest();
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    const alloc = std.testing.allocator;
    const shell_server =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"server/discover"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":0,"result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{}},"instructions":"Use echo.","_meta":{"io.modelcontextprotocol/serverInfo":{"name":"modern-identity"}}}}'
        \\      ;;
        \\    *'"method":"tools/list"'*'"cursor":"page-2"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"resultType":"complete","tools":[{"name":"alpha","title":"Alpha","inputSchema":{"type":"object"}}]}}'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","nextCursor":"page-2","tools":[{"name":"zeta","title":"Zeta","inputSchema":{"type":"object"},"outputSchema":{"type":"object"},"annotations":{"readOnlyHint":true},"icons":[{"src":"data:image/png;base64,AA=="}],"_meta":{"vendor":"fixture"}}]}}'
        \\      ;;
        \\    *)
        \\      exit 3
        \\      ;;
        \\  esac
        \\done
    ;

    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(try shellMcpConfigForTest(alloc, "pages", shell_server));
    runtime.connectAll(.{});

    const server = runtime.servers.items[0];
    try std.testing.expectEqual(ServerState.ready, server.state.load(.acquire));
    try std.testing.expectEqualStrings("Use echo.", server.instructions.?);
    try std.testing.expectEqualStrings("modern-identity", server.negotiated_server_name.?);
    try std.testing.expectEqual(@as(?[]u8, null), server.negotiated_server_version);
    try std.testing.expectEqual(@as(usize, 2), server.tool_catalog.tools.items.len);
    try std.testing.expectEqualStrings("alpha", server.tool_catalog.tools.items[0].original_name);
    try std.testing.expectEqualStrings("zeta", server.tool_catalog.tools.items[1].original_name);
    try std.testing.expectEqualStrings("Zeta", server.tool_catalog.tools.items[1].title.?);
    try std.testing.expect(server.tool_catalog.tools.items[1].output_schema_json != null);
    try std.testing.expect(server.tool_catalog.tools.items[1].annotations_json != null);
    try std.testing.expect(server.tool_catalog.tools.items[1].icons_json != null);
    try std.testing.expect(server.tool_catalog.tools.items[1].metadata_json != null);

    server.disconnect();
}

test "modern discovery accepts a response before write completion without legacy fallback" {
    test_config.setForTest(&.{ .mcp_protocol_version = modern_protocol_version });
    defer test_config.restoreForTest();
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    var signal: TestWriteSignal = undefined;
    signal.install("\"method\":\"server/discover\"");
    defer signal.deinit();
    var release_write: std.Io.Event = .unset;
    signal.release_write = &release_write;
    signal.read_needle = "supportedVersions";
    const alloc = std.testing.allocator;
    const shell_server =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      exit 2
        \\      ;;
        \\    *'"method":"server/discover"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":0,"result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{}}}}'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","tools":[]}}'
        \\      ;;
        \\    *)
        \\      exit 3
        \\      ;;
        \\  esac
        \\done
    ;

    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(try shellMcpConfigForTest(alloc, "delayed-modern", shell_server));
    runtime.startDiscovery(.{});
    defer release_write.set(std.testing.io);
    try signal.committed.waitTimeout(std.testing.io, test_wait_timeout);
    try signal.received.waitTimeout(std.testing.io, test_wait_timeout);
    try std.testing.expect(runtime.isDiscovering());
    release_write.set(std.testing.io);
    runtime.discovery_thread.?.join();
    runtime.discovery_thread = null;

    const server = runtime.servers.items[0];
    try std.testing.expectEqual(ServerState.ready, server.state.load(.acquire));
    try std.testing.expectEqual(StdioProtocol.modern, server.stdio_protocol);

    server.disconnect();
}

test "stdio discovery negotiates declared 2025-11 legacy elicitation" {
    test_config.setForTest(&.{ .mcp_protocol_version = modern_protocol_version });
    defer test_config.restoreForTest();
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    const alloc = std.testing.allocator;
    const shell_server =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"server/discover"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":0,"error":{"code":-32022,"message":"Unsupported protocol version","data":{"supported":["2025-11-25"],"requested":"2026-07-28"}}}'
        \\      ;;
        \\    *'"method":"initialize"'*'"protocolVersion":"2025-11-25"'*'"elicitation":{"form":{},"url":{}}'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":0,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{}}}}'
        \\      ;;
        \\    *'"method":"notifications/initialized"'*)
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"tools":[]}}'
        \\      ;;
        \\    *)
        \\      exit 3
        \\      ;;
        \\  esac
        \\done
    ;

    var runtime = McpRuntime.initWithElicitation(alloc, .{ .form = true, .url = true });
    defer runtime.deinit();
    try runtime.addServer(try shellMcpConfigForTest(alloc, "no-mutual-version", shell_server));
    runtime.connectAll(.{});

    const server = runtime.servers.items[0];
    try std.testing.expectEqual(ServerState.ready, server.state.load(.acquire));
    try std.testing.expectEqualStrings(legacy_2025_11_protocol_version, server.negotiated_protocol_version);
    try std.testing.expectEqual(StdioProtocol.legacy, server.stdio_protocol);
}

test "malformed modern discovery response does not fall back to legacy" {
    test_config.setForTest(&.{ .mcp_protocol_version = modern_protocol_version });
    defer test_config.restoreForTest();
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    const alloc = std.testing.allocator;
    const shell_server =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"server/discover"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":0,"result":{"supportedVersions":["2026-07-28"],"capabilities":{"tools":{}}}}'
        \\      ;;
        \\    *'"method":"initialize"'*)
        \\      exit 2
        \\      ;;
        \\    *)
        \\      exit 3
        \\      ;;
        \\  esac
        \\done
    ;

    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(try shellMcpConfigForTest(alloc, "malformed-modern", shell_server));
    runtime.connectAll(.{});

    const server = runtime.servers.items[0];
    try std.testing.expectEqual(ServerState.failed, server.state.load(.acquire));
    try std.testing.expectEqualStrings("McpMissingResultType", server.last_error.?);
}

test "McpRuntime cancels blocked stdio discovery without exposing partial state" {
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    var signal: TestWriteSignal = undefined;
    signal.install("\"method\":\"initialize\"");
    defer signal.deinit();
    const alloc = std.testing.allocator;

    const args = try alloc.alloc([]const u8, 1);
    args[0] = try alloc.dupe(u8, "{}");

    var runtime = McpRuntime.init(alloc);
    var runtime_deinitialized = false;
    defer if (!runtime_deinitialized) runtime.deinit();
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "pending"),
        .command = try alloc.dupe(u8, "awk"),
        .args = args,
    });

    runtime.startDiscovery(.{});
    try signal.committed.waitTimeout(std.testing.io, test_wait_timeout);
    try std.testing.expect(runtime.isDiscovering());
    try std.testing.expect(!runtime.hasTool("mcp_pending_echo"));

    const listing = try runtime.listServersAndToolsLocalized(alloc, .en);
    defer alloc.free(listing);
    try std.testing.expect(std.mem.find(u8, listing, "state=connecting") != null);
    try std.testing.expect(std.mem.find(u8, listing, "command") == null);

    var results = try runtime.searchTools(alloc, "echo", 5, .{}, .{}, .unrestricted);
    defer results.deinit(alloc);
    try std.testing.expectEqualStrings(
        "{\"tools\":[],\"count\":0,\"state\":\"discovering\",\"retryable\":true}",
        results.model_output,
    );

    const Shutdown = struct {
        runtime: *McpRuntime,
        finished: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            self.runtime.deinit();
            self.finished.set(std.testing.io);
        }
    };
    var shutdown = Shutdown{ .runtime = &runtime };
    const thread = try io_mod.spawnThread(.{}, Shutdown.run, .{&shutdown});
    const completion = shutdown.finished.waitTimeout(std.testing.io, test_wait_timeout);
    thread.join();
    runtime_deinitialized = true;
    try completion;
}

test "caller cancellation interrupts blocked candidate connection" {
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    var signal: TestWriteSignal = undefined;
    signal.install("\"method\":\"initialize\"");
    defer signal.deinit();
    const Connector = struct {
        runtime: *McpRuntime,
        cancel: *std.atomic.Value(bool),
        finished: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            defer self.finished.set(std.testing.io);
            self.runtime.connectAllCancellable(.{}, self.cancel);
        }
    };

    const alloc = std.testing.allocator;
    const args = try alloc.alloc([]const u8, 1);
    args[0] = try alloc.dupe(u8, "{}");
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "candidate"),
        .command = try alloc.dupe(u8, "awk"),
        .args = args,
        .startup_timeout_ms = 60_000,
    });
    var cancel = std.atomic.Value(bool).init(false);
    var connector = Connector{ .runtime = &runtime, .cancel = &cancel };
    const thread = try io_mod.spawnThread(.{}, Connector.run, .{&connector});
    var joined = false;
    defer if (!joined) {
        cancel.store(true, .release);
        thread.join();
    };
    try signal.committed.waitTimeout(std.testing.io, test_wait_timeout);
    cancel.store(true, .release);
    try connector.finished.waitTimeout(std.testing.io, test_wait_timeout);
    thread.join();
    joined = true;

    try std.testing.expectEqual(ServerState.disconnected, runtime.servers.items[0].state.load(.acquire));
    try std.testing.expect(runtime.servers.items[0].last_error == null);
    // Cancellation is not a startup failure and never spends a restart.
    try std.testing.expectEqual(@as(u8, 0), runtime.servers.items[0].restart_attempts);
}

test "MCP health terminal-encodes external identity and omits secret-bearing configuration" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "unsafe\x1b[31m-name"),
        .transport = .http,
        .url = try alloc.dupe(u8, "https://user:secret@example.test/mcp?token=hidden"),
        .headers = try alloc.dupe(mcp_contract.McpHttpHeader, &.{.{
            .name = try alloc.dupe(u8, "Authorization"),
            .value = try alloc.dupe(u8, "Bearer hidden"),
        }}),
        .enabled = false,
    });
    const output = try runtime.listServersAndToolsLocalized(alloc, .en);
    defer alloc.free(output);
    try std.testing.expect(std.mem.find(u8, output, "\\x1b") != null);
    for ([_][]const u8{ "secret", "token", "Authorization", "Bearer", "example.test" }) |forbidden| {
        try std.testing.expect(std.mem.find(u8, output, forbidden) == null);
    }
}

test "required startup failure retains semantic ownership after runtime teardown" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    var runtime_deinitialized = false;
    defer if (!runtime_deinitialized) runtime.deinit();
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "required-raw-name"),
        .command = try alloc.dupe(u8, "unused"),
        .required = true,
        .enabled = false,
    });
    const failure = (try runtime.requiredStartupFailureText(alloc, 0)).?;
    defer failure.deinit(alloc);
    try std.testing.expectEqualStrings("required_startup_prefix", failure.concat[0].catalog.id);
    try std.testing.expectEqualStrings("required-raw-name", failure.concat[0].catalog.args[0].string);
    try std.testing.expectEqualStrings("enable_required", failure.concat[1].catalog.id);
    runtime.deinit();
    runtime_deinitialized = true;
    inline for (.{ i18n.Locale.en, i18n.Locale.zh, i18n.Locale.ja }) |locale| {
        const rendered = try failure.render(alloc, locale);
        defer alloc.free(rendered);
        const expected = try messages.allocFormat(alloc, locale, .required_startup_failure, .{
            "required-raw-name", messages.text(locale, .enable_required),
        });
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, rendered);
    }
}

test "required startup semantic failure is absent for optional servers" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "optional"),
        .command = try alloc.dupe(u8, "unused"),
        .enabled = false,
    });
    try std.testing.expect(try runtime.requiredStartupFailureText(alloc, 0) == null);
}

test "required startup semantic failure releases every partial allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkRequiredStartupFailureTextAllocationFailures, .{});
}

fn checkRequiredStartupFailureTextAllocationFailures(alloc: Allocator) !void {
    const owner = std.testing.allocator;
    var runtime = McpRuntime.init(owner);
    defer runtime.deinit();
    try runtime.addServer(.{
        .name = try owner.dupe(u8, "required"),
        .command = try owner.dupe(u8, "unused"),
        .required = true,
        .enabled = false,
    });
    const failure = (try runtime.requiredStartupFailureText(alloc, 0)).?;
    failure.deinit(alloc);
}
test "MCP health cache age is independent of the presentation clock" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "cached"),
        .transport = .http,
        .url = try alloc.dupe(u8, "https://example.test/mcp"),
    });
    const server = runtime.servers.items[0];
    server.state.store(.ready, .release);
    runtime.discovery_state.store(.complete, .release);
    try parseAndStoreTools(alloc, server, .{},
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[]}}
    , &runtime.tool_aliases);
    server.tool_catalog.metadata.?.expires_at_ms = 61_000;
    var fresh = try runtime.snapshotHealthAt(alloc, std.math.maxInt(u64), 1_000);
    defer fresh.deinit(alloc);
    try std.testing.expectEqual(health.CacheFreshness.fresh, fresh.servers[0].cache_freshness);
    server.tool_catalog.metadata.?.expires_at_ms = 1;
    var stale = try runtime.snapshotHealthAt(alloc, 0, 1_000);
    defer stale.deinit(alloc);
    try std.testing.expectEqual(health.CacheFreshness.stale, stale.servers[0].cache_freshness);
}

test "model catalog reports deferred ask servers without connecting and counts only visible tools" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "required"),
        .transport = .http,
        .url = try alloc.dupe(u8, "https://required.example/mcp"),
        .required = true,
    });
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "optional"),
        .transport = .http,
        .url = try alloc.dupe(u8, "https://optional.example/mcp"),
    });
    runtime.discovery_state.store(.complete, .seq_cst);
    runtime.servers.items[0].state.store(.ready, .release);

    var used = tool_names.Registry.init(alloc);
    defer used.deinit();
    const response =
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"one","inputSchema":{"type":"object"}},{"name":"two","inputSchema":{"type":"object"}}]}}
    ;
    try parseAndStoreTools(alloc, runtime.servers.items[0], .{}, response, &used);

    var denied_rules = [_]types.PermissionRule{.{
        .permission = @constCast("mcp_required_two"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    var before = try runtime.snapshotModelCatalog(
        alloc,
        .{ .rules = &denied_rules },
        true,
    );
    defer before.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), before.servers.len);
    try std.testing.expectEqual(model_catalog.Availability.ready, before.servers[0].availability);
    try std.testing.expectEqual(@as(?usize, 1), before.servers[0].tool_count);
    try std.testing.expectEqual(model_catalog.Availability.available_on_demand, before.servers[1].availability);
    try std.testing.expectEqual(@as(?usize, null), before.servers[1].tool_count);
    try std.testing.expectEqual(ServerState.disconnected, runtime.servers.items[1].state.load(.acquire));
    try std.testing.expectEqual(DiscoveryState.idle, runtime.servers.items[1].startup_state.load(.acquire));

    runtime.servers.items[1].state.store(.ready, .release);
    try parseAndStoreTools(alloc, runtime.servers.items[1], .{}, response, &used);
    runtime.servers.items[1].startup_state.store(.complete, .release);
    var after = try runtime.snapshotModelCatalog(alloc, .{}, true);
    defer after.deinit(alloc);

    try std.testing.expectEqual(model_catalog.Availability.ready, after.servers[1].availability);
    try std.testing.expectEqual(@as(?usize, 2), after.servers[1].tool_count);
}

test "MCP health reads only lock-free state during discovery" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "active"),
        .command = try alloc.dupe(u8, "fixture"),
    });
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "disabled"),
        .command = try alloc.dupe(u8, "fixture"),
        .enabled = false,
        .required = true,
    });

    const active = runtime.servers.items[0];
    active.state.store(.ready, .release);
    active.negotiated_server_name = try alloc.dupe(u8, "published-name");
    active.negotiated_server_version = try alloc.dupe(u8, "1.0.0");
    active.negotiated_protocol_version = "2025-06-18";
    active.catalog_generation = 7;
    active.restart_attempts = 3;
    active.last_successful_discovery_ms = 41;
    active.auth_credentials_present.store(true, .release);
    runtime.servers.items[1].state.store(.ready, .release);

    var idle = try runtime.snapshotHealth(alloc, 40);
    try std.testing.expectEqual(health.ConnectionState.disconnected, idle.servers[0].connection);
    try std.testing.expectEqual(@as(?[]u8, null), idle.servers[0].negotiated_name);
    idle.deinit(alloc);

    runtime.discovery_state.store(.loading, .seq_cst);

    var loading = try runtime.snapshotHealth(alloc, 42);
    defer loading.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), loading.servers.len);
    const loading_active = loading.servers[0];
    try std.testing.expectEqual(health.ConnectionState.connecting, loading_active.connection);
    try std.testing.expectEqual(health.AuthenticationState.authenticated, loading_active.authentication);
    try std.testing.expectEqual(@as(?[]u8, null), loading_active.negotiated_name);
    try std.testing.expectEqual(@as(?[]u8, null), loading_active.negotiated_version);
    try std.testing.expectEqual(@as(?[]u8, null), loading_active.protocol_version);
    try std.testing.expectEqual(health.CapabilityCounts{}, loading_active.counts);
    try std.testing.expectEqual(health.CacheFreshness.unavailable, loading_active.cache_freshness);
    try std.testing.expectEqual(health.SubscriptionState.unavailable, loading_active.subscription);
    try std.testing.expectEqual(@as(u64, 0), loading_active.catalog_generation);
    try std.testing.expectEqual(@as(u8, 0), loading_active.retry_attempt);
    try std.testing.expectEqual(@as(?u64, null), loading_active.retry_in_ms);
    try std.testing.expectEqual(@as(?u64, null), loading_active.last_successful_discovery_ms);
    try std.testing.expectEqual(@as(?[]u8, null), loading_active.failure);
    try std.testing.expectEqual(health.ConnectionState.disabled, loading.servers[1].connection);
    try std.testing.expectEqualStrings(
        "Enable this required server or mark it optional.",
        loading.servers[1].failure.?,
    );

    const SnapshotAttempt = struct {
        runtime: *McpRuntime,
        finished: std.Io.Event = .unset,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            defer self.finished.set(std.testing.io);
            var snapshot = self.runtime.snapshotHealth(std.heap.page_allocator, 42) catch |err| {
                self.err = err;
                return;
            };
            snapshot.deinit(std.heap.page_allocator);
        }
    };
    runtime.catalog_mutex.lockUncancelable(std.testing.io);
    active.status_lock.lockUncancelable(std.testing.io);
    var locks_held = true;
    defer if (locks_held) {
        active.status_lock.unlock(std.testing.io);
        runtime.catalog_mutex.unlock(std.testing.io);
    };
    var attempt = SnapshotAttempt{ .runtime = &runtime };
    const thread = try io_mod.spawnThread(.{}, SnapshotAttempt.run, .{&attempt});
    const completion = attempt.finished.waitTimeout(std.testing.io, test_wait_timeout);
    active.status_lock.unlock(std.testing.io);
    runtime.catalog_mutex.unlock(std.testing.io);
    locks_held = false;
    thread.join();
    try completion;
    try std.testing.expect(attempt.err == null);

    runtime.discovery_state.store(.complete, .seq_cst);
    var published = try runtime.snapshotHealth(alloc, 43);
    defer published.deinit(alloc);
    try std.testing.expectEqual(health.ConnectionState.failed, published.servers[0].connection);
    try std.testing.expectEqual(health.AuthenticationState.authenticated, published.servers[0].authentication);
    try std.testing.expectEqualStrings("published-name", published.servers[0].negotiated_name.?);
    try std.testing.expectEqualStrings("1.0.0", published.servers[0].negotiated_version.?);
    try std.testing.expectEqualStrings("2025-06-18", published.servers[0].protocol_version.?);
    try std.testing.expectEqual(@as(u64, 7), published.servers[0].catalog_generation);
    try std.testing.expectEqual(@as(?u64, 41), published.servers[0].last_successful_discovery_ms);
}

test "McpRuntime publishes and calls ready servers while another server is connecting" {
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    const alloc = std.testing.allocator;

    const ready_server =
        \\/"method":"server\/discover"/ { print "{\"jsonrpc\":\"2.0\",\"id\":0,\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}"; fflush(); next }
        \\/"method":"initialize"/ { print "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"awk\",\"version\":\"0\"}}}"; fflush(); next }
        \\/"method":"tools\/list"/ { print "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"echo\",\"description\":\"Echo text\",\"inputSchema\":{\"type\":\"object\"}}]}}"; fflush() }
        \\/"method":"tools\/call"/ { print "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ready worked\"}]}}"; fflush() }
    ;
    const ready_args = try alloc.alloc([]const u8, 1);
    ready_args[0] = try alloc.dupe(u8, ready_server);
    const pending_args = try alloc.alloc([]const u8, 1);
    pending_args[0] = try alloc.dupe(u8, "{}");

    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "ready"),
        .command = try alloc.dupe(u8, "awk"),
        .args = ready_args,
    });
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "pending"),
        .command = try alloc.dupe(u8, "awk"),
        .args = pending_args,
    });

    runtime.startDiscoveryControlled(.{}, .fromSeconds(60));
    runtime.lifecycle_mutex.lockUncancelable(std.testing.io);
    while (runtime.servers.items[0].startup_state.load(.acquire) != .complete) {
        runtime.lifecycle_cond.waitUncancelable(std.testing.io, &runtime.lifecycle_mutex);
    }
    runtime.lifecycle_mutex.unlock(std.testing.io);

    try std.testing.expect(runtime.isDiscovering());
    try std.testing.expect(runtime.hasTool("mcp_ready_echo"));
    var result = (try runtime.callToolByName(alloc, "mcp_ready_echo", "{}", 4096)).?;
    defer result.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, result.model_output, "ready worked") != null);
    try std.testing.expect(runtime.isDiscovering());
    const pending_names = try runtime.snapshotToolNames(alloc, .{});
    defer {
        for (pending_names) |name| alloc.free(name);
        alloc.free(pending_names);
    }
    try std.testing.expectEqual(@as(usize, 1), pending_names.len);

    runtime.discovery_cancel_requested.store(true, .release);
    runtime.discovery_thread.?.join();
    runtime.discovery_thread = null;
    try std.testing.expect(!runtime.isDiscovering());
    try std.testing.expect(runtime.hasTool("mcp_ready_echo"));
    const names = try runtime.snapshotToolNames(alloc, .{});
    defer {
        for (names) |name| alloc.free(name);
        alloc.free(names);
    }
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("mcp_ready_echo", names[0]);
}

test "McpRuntime continues discovery after one server times out" {
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    const alloc = std.testing.allocator;

    const pending_args = try alloc.alloc([]const u8, 1);
    pending_args[0] = try alloc.dupe(u8, "{}");

    const ready_server =
        \\/"method":"server\/discover"/ { print "{\"jsonrpc\":\"2.0\",\"id\":0,\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}"; fflush(); next }
        \\/"method":"initialize"/ { print "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"awk\",\"version\":\"0\"}}}"; fflush(); next }
        \\/"method":"tools\/list"/ { print "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"echo\",\"description\":\"Echo text\",\"inputSchema\":{\"type\":\"object\"}}]}}"; fflush() }
    ;
    const ready_args = try alloc.alloc([]const u8, 1);
    ready_args[0] = try alloc.dupe(u8, ready_server);

    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "pending"),
        .command = try alloc.dupe(u8, "awk"),
        .args = pending_args,
    });
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "ready"),
        .command = try alloc.dupe(u8, "awk"),
        .args = ready_args,
    });

    runtime.startDiscoveryControlled(.{}, .fromSeconds(2));
    runtime.discovery_thread.?.join();
    runtime.discovery_thread = null;

    try std.testing.expect(!runtime.isDiscovering());
    try std.testing.expectEqual(ServerState.failed, runtime.servers.items[0].state.load(.acquire));
    try std.testing.expectEqualStrings("McpConnectionTimedOut", runtime.servers.items[0].last_error.?);
    try std.testing.expectEqual(ServerState.ready, runtime.servers.items[1].state.load(.acquire));
    try std.testing.expect(runtime.hasTool("mcp_ready_echo"));
}

test "tool name allocation sanitizes truncates deconflicts and reserves registered names" {
    const alloc = std.testing.allocator;
    var used = tool_names.Registry.init(alloc);
    defer used.deinit();

    const long_server = [_]u8{'s'} ** 70;
    const builtin_tools = @import("../../builtins/tools.zig");
    var collision_tool = builtin_tools.mcp_features;
    collision_tool.name = "mcp_select_tool";
    const select_registry = tool_dispatch.Registry{ .tools = &.{collision_tool} };
    const cases = [_]struct {
        registry: tool_dispatch.Registry = .{},
        server: []const u8,
        tool: []const u8,
        expected: []const u8,
    }{
        .{ .server = "git-hub", .tool = "read/file", .expected = "mcp_git-hub_read_file" },
        .{ .server = "", .tool = "", .expected = "mcp_server_tool" },
        .{ .server = "a/b", .tool = "c", .expected = "mcp_a_b_c" },
        .{ .server = "a b", .tool = "c", .expected = "mcp_a_b_c_2" },
        .{ .server = &long_server, .tool = "tool", .expected = "mcp_" ++ ("s" ** 60) },
        .{ .server = &long_server, .tool = "other", .expected = "mcp_" ++ ("s" ** 58) ++ "_2" },
        .{ .registry = select_registry, .server = "select", .tool = "tool", .expected = "mcp_select_tool_2" },
    };
    for (cases) |case| {
        const name = try used.name(alloc, case.registry, case.server, case.tool);
        defer alloc.free(name);
        try std.testing.expectEqualStrings(case.expected, name);
    }
}

test "MCP search keeps the globally strongest matches across servers" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();

    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "first"),
        .command = try alloc.dupe(u8, "fixture"),
    });
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "linear"),
        .command = try alloc.dupe(u8, "fixture"),
    });
    for (runtime.servers.items) |server| server.state.store(.ready, .release);

    var used = tool_names.Registry.init(alloc);
    defer used.deinit();
    try parseAndStoreTools(
        alloc,
        runtime.servers.items[0],
        .{},
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"launch","description":"Deploy Linear infrastructure","inputSchema":{"type":"object"}}]}}
    ,
        &used,
    );
    try parseAndStoreTools(
        alloc,
        runtime.servers.items[1],
        .{},
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"echo","description":"Deploy Linear data","inputSchema":{"type":"object"}}]}}
    ,
        &used,
    );

    var result = try runtime.searchTools(alloc, "linear deploy", 1, .{}, .{}, .unrestricted);
    defer result.deinit(alloc);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.model_output, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "mcp_linear_echo",
        parsed.value.object.get("tools").?.array.items[0].object.get("name").?.string,
    );
    try std.testing.expectEqual(@as(i64, 2), parsed.value.object.get("total_matches").?.integer);
    try std.testing.expect(parsed.value.object.get("more_available").?.bool);
    try std.testing.expect(parsed.value.object.get("next_cursor").? == .string);
}

test "MCP search matches each retained source field and applies server scope" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "git-hub"),
        .command = try alloc.dupe(u8, "fixture"),
    });
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "other"),
        .command = try alloc.dupe(u8, "fixture"),
    });
    for (runtime.servers.items) |server| server.state.store(.ready, .release);
    runtime.servers.items[0].instructions = try alloc.dupe(u8, "workflow guide");

    var used = tool_names.Registry.init(alloc);
    defer used.deinit();
    const response =
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"create_issue","description":"Create ticket","inputSchema":{"type":"object","properties":{"repository_slug":{"type":"string"}}}}]}}
    ;
    try parseAndStoreTools(alloc, runtime.servers.items[0], .{}, response, &used);
    try parseAndStoreTools(alloc, runtime.servers.items[1], .{}, response, &used);

    for ([_][]const u8{ "GIT-HUB", "create_issue", "ticket repository_slug", "workflow ticket", "git-hub repository_slug" }) |query| {
        var result = try runtime.searchTools(alloc, query, 5, .{}, .{}, .unrestricted);
        defer result.deinit(alloc);
        try std.testing.expect(result.notice == null);
        try std.testing.expect(std.mem.find(u8, result.model_output, "\"name\":\"mcp_git-hub_create_issue\"") != null);
        try std.testing.expect(std.mem.find(u8, result.model_output, "\"usage\":[\"mcp\",\"git-hub\",\"create_issue\"]") != null);
    }

    var missing = try runtime.searchTools(alloc, "missing-token", 5, .{}, .{}, .unrestricted);
    defer missing.deinit(alloc);
    try std.testing.expectEqualStrings(
        "{\"tools\":[],\"count\":0,\"total_matches\":0,\"more_available\":false,\"next_cursor\":null}",
        missing.model_output,
    );

    const inventory = try lexical_relevance.prepare("");
    var scoped = try runtime.searchToolsPrepared(
        alloc,
        .{ .query = &inventory, .kind = .mcp, .server = "other", .limit = 20 },
        .{},
        .{},
        .unrestricted,
        null,
        .{},
    );
    defer scoped.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, scoped.model_output, "mcp_other_create_issue") != null);
    try std.testing.expect(std.mem.find(u8, scoped.model_output, "mcp_git-hub_create_issue") == null);

    var unknown = try runtime.searchToolsPrepared(
        alloc,
        .{ .query = &inventory, .kind = .mcp, .server = "absent", .limit = 20 },
        .{},
        .{},
        .unrestricted,
        null,
        .{},
    );
    defer unknown.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, unknown.model_output, "\"state\":\"server_not_found\"") != null);
}

test "MCP search bounds untrusted description and schema fields" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();

    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "bounded"),
        .command = try alloc.dupe(u8, "fixture"),
    });
    runtime.servers.items[0].state.store(.ready, .release);

    var used = tool_names.Registry.init(alloc);
    defer used.deinit();
    try parseAndStoreTools(
        alloc,
        runtime.servers.items[0],
        .{},
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"probe","description":"initial","inputSchema":{"type":"object"}}]}}
    ,
        &used,
    );

    const description = "zearly123 " ++ ("x" ** mcp_tool_description_search_bytes) ++ " zlate987";
    const schema =
        "{\"type\":\"object\",\"properties\":{\"zearly456\":{\"type\":\"string\"},\"padding\":{\"description\":\"" ++
        ("x" ** mcp_tool_schema_search_bytes) ++
        "zlate654\"}}}";
    const tool = &runtime.servers.items[0].tool_catalog.tools.items[0];
    alloc.free(tool.description);
    tool.description = try alloc.dupe(u8, description);
    alloc.free(tool.input_schema_json);
    tool.input_schema_json = try alloc.dupe(u8, schema);

    const cases = [_]struct {
        query: []const u8,
        expected_match: bool,
    }{
        .{ .query = "zearly123 zearly456", .expected_match = true },
        .{ .query = "zlate987 zearly456", .expected_match = false },
        .{ .query = "zearly123 zlate654", .expected_match = false },
        .{ .query = "zlate987 zlate654", .expected_match = false },
    };
    for (cases) |case| {
        var result = try runtime.searchTools(alloc, case.query, 5, .{}, .{}, .unrestricted);
        defer result.deinit(alloc);
        try std.testing.expectEqual(
            case.expected_match,
            std.mem.find(u8, result.model_output, "mcp_bounded_probe") != null,
        );
    }
}

test "MCP search preserves exact identities and scopes authentication guidance" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();

    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "linear"),
        .command = try alloc.dupe(u8, "cmd"),
    });
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "slack"),
        .command = try alloc.dupe(u8, "cmd"),
        .bearer_token_env = try alloc.dupe(u8, "SLACK_TOKEN"),
    });
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "a/b"),
        .command = try alloc.dupe(u8, "cmd"),
        .bearer_token_env = try alloc.dupe(u8, "PUNCTUATED_TOKEN"),
    });
    runtime.servers.items[0].state.store(.ready, .release);
    runtime.servers.items[1].state.store(.failed, .release);
    runtime.servers.items[2].state.store(.failed, .release);

    var used = tool_names.Registry.init(alloc);
    defer used.deinit();
    const response =
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"echo","description":"Echo Linear data","inputSchema":{"type":"object"}},{"name":"read/file","description":"Read a Linear file","inputSchema":{"type":"object"}}]}}
    ;
    try parseAndStoreTools(alloc, runtime.servers.items[0], .{}, response, &used);

    const cases = [_]struct {
        query: []const u8,
        expected_tool: []const u8,
    }{
        .{ .query = "Please use MCP_LINEAR_ECHO for this request", .expected_tool = "mcp_linear_echo" },
        .{ .query = "Please use read/file for this request", .expected_tool = "mcp_linear_read_file" },
    };
    for (cases) |case| {
        var result = try runtime.searchTools(alloc, case.query, 5, .{}, .{}, .unrestricted);
        defer result.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, result.model_output, case.expected_tool) != null);
        try std.testing.expect(std.mem.find(u8, result.model_output, "authentication_required") == null);
    }

    var partial = try runtime.searchTools(alloc, "mcp_linear_echoes", 5, .{}, .{}, .unrestricted);
    defer partial.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, partial.model_output, "authentication_required") == null);

    var noisy = try runtime.searchTools(alloc, "linear issue", 5, .{}, .{}, .unrestricted);
    defer noisy.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, noisy.model_output, "mcp_linear_echo") != null);

    var auth_collision = try runtime.searchTools(alloc, "slack data", 5, .{}, .{}, .unrestricted);
    defer auth_collision.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, auth_collision.model_output, "\"server\":\"slack\"") != null);
    try std.testing.expect(std.mem.find(u8, auth_collision.model_output, "mcp_linear_echo") == null);

    var targeted = try runtime.searchTools(alloc, "authenticate slack now", 5, .{}, .{}, .unrestricted);
    defer targeted.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, targeted.model_output, "\"server\":\"slack\"") != null);
    try std.testing.expect(std.mem.find(u8, targeted.model_output, "SLACK_TOKEN") != null);

    var punctuated = try runtime.searchTools(alloc, "authenticate a/b now", 5, .{}, .{}, .unrestricted);
    defer punctuated.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, punctuated.model_output, "\"server\":\"a/b\"") != null);

    var adjacent = try runtime.searchTools(alloc, "authenticate xa/by now", 5, .{}, .{}, .unrestricted);
    defer adjacent.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, adjacent.model_output, "authentication_required") == null);
}

test "MCP search reports an authorized match beyond the count cap" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "chrome"),
        .command = try alloc.dupe(u8, "fixture"),
    });
    runtime.discovery_state.store(.complete, .seq_cst);
    runtime.servers.items[0].state.store(.ready, .release);

    var response: std.Io.Writer.Allocating = .init(alloc);
    defer response.deinit();
    try response.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[");
    for (0..21) |index| {
        if (index > 0) try response.writer.writeByte(',');
        try response.writer.print(
            "{{\"name\":\"item{d:0>2}\",\"description\":\"Chrome item {d}\",\"inputSchema\":{{\"type\":\"object\"}}}}",
            .{ index, index },
        );
    }
    try response.writer.writeAll("]}}");

    var used = tool_names.Registry.init(alloc);
    defer used.deinit();
    try parseAndStoreTools(
        alloc,
        runtime.servers.items[0],
        .{},
        response.written(),
        &used,
    );

    var broad = try runtime.searchTools(alloc, "chrome", 20, .{}, .{}, .unrestricted);
    defer broad.deinit(alloc);
    var broad_json = try std.json.parseFromSlice(std.json.Value, alloc, broad.model_output, .{});
    defer broad_json.deinit();
    try std.testing.expectEqual(@as(i64, 20), broad_json.value.object.get("count").?.integer);
    try std.testing.expect(broad_json.value.object.get("more_available").?.bool);
    try std.testing.expect(broad_json.value.object.get("next_cursor").? == .string);

    var targeted = try runtime.searchTools(alloc, "item00", 20, .{}, .{}, .unrestricted);
    defer targeted.deinit(alloc);
    var targeted_json = try std.json.parseFromSlice(std.json.Value, alloc, targeted.model_output, .{});
    defer targeted_json.deinit();
    try std.testing.expect(!targeted_json.value.object.get("more_available").?.bool);
    try std.testing.expect(targeted_json.value.object.get("next_cursor").? == .null);
}

test "scoped MCP cached tool and feature operations reject authority revoked after admission" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();

    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "fixture"),
        .command = try alloc.dupe(u8, "cmd"),
    });
    runtime.servers.items[0].state.store(.ready, .release);
    runtime.servers.items[0].capabilities = .{
        .resources = true,
        .resources_subscribe = true,
        .prompts = true,
        .completion = true,
    };

    var used = tool_names.Registry.init(alloc);
    defer used.deinit();
    const response =
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"echo","description":"Echo","inputSchema":{"type":"object"}}]}}
    ;
    try parseAndStoreTools(
        alloc,
        runtime.servers.items[0],
        .{},
        response,
        &used,
    );

    var captured = try runtime.snapshotAccessView(
        alloc,
        "child",
        "parent",
        .{},
        true,
    );
    defer captured.deinit(alloc);
    var live = try captured.clone(alloc);
    defer live.deinit(alloc);
    for (live.tools) |*tool| tool.deinit(alloc);
    alloc.free(live.tools);
    live.tools = try alloc.alloc(access_policy.ToolIdentity, 0);

    var provider = TestLiveView{ .view = &live };
    const access = provider.access(&captured);

    try std.testing.expect(!runtime.hasToolWithAccess("mcp_fixture_echo", access));
    try std.testing.expectError(
        error.McpAuthorityChanged,
        runtime.validateToolArgumentsByNameWithAccess(
            alloc,
            "mcp_fixture_echo",
            "{}",
            access,
        ),
    );
    try std.testing.expectError(
        error.McpAuthorityChanged,
        runtime.toolSchemaJsonByNameWithAccess(
            alloc,
            "mcp_fixture_echo",
            .{},
            .{},
            access,
            null,
            .{},
        ),
    );
    try std.testing.expectError(
        error.McpAuthorityChanged,
        runtime.callToolByNameWithOptions(
            alloc,
            "mcp_fixture_echo",
            "{}",
            1024,
            .{ .access = access },
        ),
    );

    try std.testing.expectError(
        error.McpAuthorityChanged,
        runtime.searchTools(alloc, "echo", 5, .{}, .{}, access),
    );
    try expectFeatureOperationsFail(&runtime, "fixture", access, error.McpAuthorityChanged);
}

test "MCP tool call rejects mismatched expected runtime generation before lookup" {
    var runtime = McpRuntime.init(std.testing.allocator);
    defer runtime.deinit();

    try std.testing.expectError(
        error.McpAuthorityChanged,
        runtime.callToolByNameWithOptions(
            std.testing.allocator,
            "mcp_fixture_echo",
            "{}",
            1024,
            .{ .expected_runtime_generation = runtime.generation + 1 },
        ),
    );
}

test "MCP access snapshot admits feature-only servers independently of tools" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();

    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "features"),
        .command = try alloc.dupe(u8, "cmd"),
    });
    const server = runtime.servers.items[0];
    server.state.store(.ready, .release);
    server.capabilities = .{
        .resources = true,
        .prompts = true,
        .completion = true,
    };

    var used = tool_names.Registry.init(alloc);
    defer used.deinit();
    try parseAndStoreTools(
        alloc,
        server,
        .{},
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[]}}
    ,
        &used,
    );

    var admitted = try runtime.snapshotAccessView(alloc, "child", "parent", .{}, true);
    defer admitted.deinit(alloc);
    try std.testing.expect(admitted.server("features") != null);
    try std.testing.expectEqual(@as(usize, 0), admitted.tools.len);
    try std.testing.expectEqual(
        access_policy.Decision.allow,
        access_policy.authorize(admitted, admitted, .{ .feature_server = "features" }),
    );
    try std.testing.expectEqual(
        access_policy.Decision.reject_tool,
        access_policy.authorize(admitted, admitted, .{ .tool_server = "features" }),
    );

    server.tool_catalog.available = false;
    var independent = try runtime.snapshotAccessView(alloc, "child", "parent", .{}, true);
    defer independent.deinit(alloc);
    try std.testing.expect(independent.server("features") != null);
    try std.testing.expectEqual(@as(usize, 0), independent.tools.len);

    var hidden = try runtime.snapshotAccessView(alloc, "child", "parent", .{}, false);
    defer hidden.deinit(alloc);
    try std.testing.expect(hidden.server("features") == null);
    try std.testing.expectEqual(@as(usize, 0), hidden.tools.len);
}

test "MCP transport precommit rejects MCP view and full authority changes" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "fixture"),
        .command = try alloc.dupe(u8, "cmd"),
    });
    runtime.servers.items[0].state.store(.ready, .release);

    var used = tool_names.Registry.init(alloc);
    defer used.deinit();
    const response =
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"echo","inputSchema":{"type":"object"}}]}}
    ;
    try parseAndStoreTools(alloc, runtime.servers.items[0], .{}, response, &used);

    var captured = try runtime.snapshotAccessView(alloc, "child", "parent", .{}, true);
    defer captured.deinit(alloc);
    var live = try captured.clone(alloc);
    defer live.deinit(alloc);
    var provider = TestLiveView{ .view = &live, .action_authority_generation = 41 };
    const access = provider.access(&captured);

    var operation = try OperationAccessGuard.init(alloc, access, runtime.generation);
    defer operation.deinit();
    try operation.authorize(.{ .tool = "mcp_fixture_echo" });

    live.servers[0].auth_generation += 1;
    var final_guard = ServerAccessPrecommit{
        .authority = .{ .alloc = runtime.alloc, .runtime_generation = runtime.generation, .access = access, .target = .{ .tool_server = "fixture" } },
        .cancel_flag = runtime.servers.items[0].cancellation(),
    };
    var precommit = final_guard.transport();
    try std.testing.expectError(error.McpAuthorityChanged, precommit.acquire());
    try std.testing.expect(!precommit.acquired);

    live.servers[0].auth_generation -= 1;
    provider.action_authority_generation = 42;
    var action_guard = ServerAccessPrecommit{
        .authority = .{ .alloc = runtime.alloc, .runtime_generation = runtime.generation, .access = access, .target = .{ .tool_server = "fixture" } },
        .cancel_flag = runtime.servers.items[0].cancellation(),
    };
    var action_precommit = action_guard.transport();
    try std.testing.expectError(error.McpAuthorityChanged, action_precommit.acquire());
    try std.testing.expect(!action_precommit.acquired);
}

test "MCP authentication guidance requires an observed challenge" {
    const alloc = std.testing.allocator;
    var servers = [_]McpServer{.{
        .config = .{ .name = "plain", .transport = .http, .auth = .{} },
        .state = .init(.failed),
    }};
    var access = try OperationAccessGuard.init(alloc, .unrestricted, 1);
    defer access.deinit();
    try std.testing.expectEqual(@as(?[]u8, null), try renderAuthenticationRequired(alloc, &.{&servers[0]}, &access, "plain"));

    servers[0].auth_challenge_present.store(true, .release);
    for ([_]ServerState{ .failed, .disconnected }) |state| {
        servers[0].state = .init(state);
        const output = (try renderAuthenticationRequired(alloc, &.{&servers[0]}, &access, "plain")).?;
        defer alloc.free(output);
        try std.testing.expect(std.mem.find(u8, output, "/mcp auth plain --open") != null);
    }
}

test "scoped MCP authentication rendering excludes denied servers" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "allowed"),
        .command = try alloc.dupe(u8, "cmd"),
    });
    try runtime.addServer(.{
        .name = try alloc.dupe(u8, "denied"),
        .command = try alloc.dupe(u8, "cmd"),
        .bearer_token_env = try alloc.dupe(u8, "DENIED_SECRET_ENV"),
    });
    for (runtime.servers.items) |server| server.state.store(.ready, .release);

    var used = tool_names.Registry.init(alloc);
    defer used.deinit();
    const response =
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"echo","inputSchema":{"type":"object"}}]}}
    ;
    try parseAndStoreTools(alloc, runtime.servers.items[0], .{}, response, &used);
    try parseAndStoreTools(alloc, runtime.servers.items[1], .{}, response, &used);
    var denied_rules = [_]types.PermissionRule{.{
        .permission = @constCast("mcp_denied_echo"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    var captured = try runtime.snapshotAccessView(
        alloc,
        "child",
        "parent",
        .{ .rules = &denied_rules },
        true,
    );
    defer captured.deinit(alloc);
    runtime.servers.items[1].state.store(.failed, .release);

    var provider = TestLiveView{ .view = &captured };
    const access = provider.access(&captured);
    var scoped = try OperationAccessGuard.init(alloc, access, runtime.generation);
    defer scoped.deinit();
    try std.testing.expect(try renderAuthenticationRequired(
        alloc,
        runtime.servers.items,
        &scoped,
        "denied",
    ) == null);

    var root = try OperationAccessGuard.init(alloc, .unrestricted, runtime.generation);
    defer root.deinit();
    const rendered = (try renderAuthenticationRequired(
        alloc,
        runtime.servers.items,
        &root,
        "denied",
    )).?;
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "denied") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "DENIED_SECRET_ENV") != null);
}

test "MCP server instructions are captured from initialize and exposed only when present" {
    const alloc = std.testing.allocator;
    var used = tool_names.Registry.init(alloc);
    defer used.deinit();

    var server = McpServer{ .config = .{ .name = try alloc.dupe(u8, "github"), .command = try alloc.dupe(u8, "cmd") } };
    defer server.deinit(alloc);

    const init_response =
        \\{"jsonrpc":"2.0","id":0,"result":{"protocolVersion":"2024-11-05","instructions":"Use this server only for GitHub issue workflows. TOKEN=github_pat_1234567890abcdef"}}
    ;
    try server_transport.parseAndStoreServerInstructions(alloc, &server, init_response);
    try std.testing.expect(server.instructions != null);
    try std.testing.expect(std.mem.find(u8, server.instructions.?, "GitHub issue workflows") != null);
    try std.testing.expect(std.mem.find(u8, server.instructions.?, "github_pat_1234567890abcdef") != null);
    try std.testing.expect(std.mem.find(u8, server.instructions.?, "[redacted]") == null);

    const tools_response =
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"create_issue","description":"Create issue","inputSchema":{"type":"object","properties":{}}},{"name":"close_issue","description":"Close issue","inputSchema":{"type":"object","properties":{}}}]}}
    ;
    try parseAndStoreTools(alloc, &server, .{}, tools_response, &used);
    try std.testing.expectEqual(@as(usize, 2), server.tool_catalog.tools.items.len);
    server.state.store(.ready, .release);

    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.appendOwnedServer(server);
    server = .{ .config = .{ .name = try alloc.dupe(u8, "moved"), .command = try alloc.dupe(u8, "moved") } };

    var results = try runtime.searchTools(alloc, "github issue", 5, .{}, .{}, .unrestricted);
    defer results.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, results.model_output, "server_instructions") == null);
    try std.testing.expect(std.mem.find(u8, results.model_output, "GitHub issue workflows") == null);

    var instruction_results = try runtime.searchTools(alloc, "issue workflows", 5, .{}, .{}, .unrestricted);
    defer instruction_results.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, instruction_results.model_output, "mcp_github_create_issue") != null);
    try std.testing.expect(std.mem.find(u8, instruction_results.model_output, "mcp_github_close_issue") != null);

    var schema_result = (try selectToolSchemaForTest(&runtime, alloc, "mcp_github_create_issue", .{})) orelse return error.TestExpectedEqual;
    defer schema_result.deinit(alloc);
    const schema = switch (schema_result) {
        .selected => |payload| payload.model_output,
        .rejected => return error.TestExpectedEqual,
    };
    try std.testing.expect(std.mem.find(u8, schema, "\"name\":\"mcp_github_create_issue\"") != null);
    try std.testing.expect(std.mem.find(u8, schema, "\"inputSchema\"") != null);
    try std.testing.expect(std.mem.find(u8, schema, "Server instructions:") != null);
    try std.testing.expect((try selectToolSchemaForTest(&runtime, alloc, "mcp_missing", .{})) == null);
}

test "MCP selection truncates instructions and rejects an oversized schema atomically" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(.{ .name = try alloc.dupe(u8, "docs"), .command = try alloc.dupe(u8, "cmd") });
    runtime.servers.items[0].state.store(.ready, .release);
    runtime.servers.items[0].instructions = try alloc.dupe(u8, "first line\nsecond line\nthird line");

    var used = tool_names.Registry.init(alloc);
    defer used.deinit();
    const response =
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"lookup","description":"Lookup docs","inputSchema":{"type":"object","properties":{"query":{"type":"string","description":"An exact query that must stay intact"}},"required":["query"]}}]}}
    ;
    try parseAndStoreTools(alloc, runtime.servers.items[0], .{}, response, &used);

    var limits = context_limits.Values{};
    limits.mcp_server_instructions_bytes = .{ .value = .{ .bytes = 11 }, .source = .user_workspace };
    var schema_result = (try selectToolSchemaForTest(&runtime, alloc, "mcp_docs_lookup", limits)) orelse return error.TestExpectedEqual;
    defer schema_result.deinit(alloc);
    const schema = switch (schema_result) {
        .selected => |payload| payload.model_output,
        .rejected => return error.TestExpectedEqual,
    };
    try std.testing.expect(std.mem.find(u8, schema, "first line&#x0a;") != null);
    try std.testing.expect(std.mem.find(u8, schema, "second line") == null);
    try std.testing.expect(std.mem.find(u8, schema, "mcp_server_instructions_bytes") != null);
    try std.testing.expect(std.mem.find(u8, schema, "An exact query that must stay intact") != null);

    limits.mcp_selected_schema_bytes = .{ .value = .{ .bytes = schema.len - 1 }, .source = .command_line };
    var rejected_result = (try selectToolSchemaForTest(&runtime, alloc, "mcp_docs_lookup", limits)) orelse return error.TestExpectedEqual;
    defer rejected_result.deinit(alloc);
    const rejected = switch (rejected_result) {
        .rejected => |payload| payload.model_output,
        .selected => return error.TestExpectedEqual,
    };
    try std.testing.expect(std.mem.find(u8, rejected, "context_limit_rejection") != null);
    try std.testing.expect(std.mem.find(u8, rejected, "inputSchema") == null);
    try std.testing.expect(std.mem.find(u8, rejected, "source\":\"command line") != null);
    try std.testing.expect(try std.json.validate(alloc, rejected));
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rejected, .{});
    defer parsed.deinit();
    const rejection = parsed.value.object.get("context_limit_rejection") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("rejected", rejection.object.get("action").?.string);
}

test "MCP metadata caps encoded descriptions and preserves ready-server tool order" {
    const alloc = std.testing.allocator;
    const bounded = try boundedEncodedScalar(alloc, "<x", 4);
    defer alloc.free(bounded.text);
    try std.testing.expectEqual(@as(usize, 5), bounded.observed_bytes);
    try std.testing.expectEqualStrings("&lt;", bounded.text);

    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(.{ .name = try alloc.dupe(u8, "alpha"), .command = try alloc.dupe(u8, "cmd") });
    try runtime.addServer(.{ .name = try alloc.dupe(u8, "beta"), .command = try alloc.dupe(u8, "cmd") });
    runtime.servers.items[0].state.store(.ready, .release);
    runtime.servers.items[1].state.store(.ready, .release);
    var used = tool_names.Registry.init(alloc);
    defer used.deinit();
    const response_a =
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"one","description":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","inputSchema":{"type":"object","properties":{"secret":{"type":"string"}}}},{"name":"two","description":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","inputSchema":{"type":"object"}}]}}
    ;
    const response_b =
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"three","description":"cccccccccccccccccccccccccccccccccccccccc","inputSchema":{"type":"object"}},{"name":"four","description":"dddddddddddddddddddddddddddddddddddddddd","inputSchema":{"type":"object"}}]}}
    ;
    try parseAndStoreTools(alloc, runtime.servers.items[0], .{}, response_a, &used);
    try parseAndStoreTools(alloc, runtime.servers.items[1], .{}, response_b, &used);

    var limits = context_limits.Values{};
    limits.mcp_description_bytes = .{ .value = .{ .bytes = 12 }, .source = .user_global };
    limits.mcp_search_result_bytes = .{ .value = .{ .bytes = 1024 }, .source = .command_line };
    var results = try runtime.searchTools(alloc, "", 10, .{}, limits, .unrestricted);
    defer results.deinit(alloc);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, results.model_output, .{});
    defer parsed.deinit();

    const expected = [_][]const u8{ "mcp_alpha_one", "mcp_alpha_two", "mcp_beta_three", "mcp_beta_four" };
    const tools = parsed.value.object.get("tools").?.array.items;
    try std.testing.expect(tools.len > 0 and tools.len < expected.len);
    for (tools, 0..) |tool, index| {
        try std.testing.expectEqualStrings(expected[index], tool.object.get("name").?.string);
        try std.testing.expect(tool.object.get("inputSchema") == null);
        try std.testing.expect(tool.object.get("context_limit") != null);
    }
    try std.testing.expectEqual(@as(i64, @intCast(expected.len - tools.len)), parsed.value.object.get("context_limit").?.object.get("omitted_count").?.integer);
    try std.testing.expect(results.notice != null);
    for (expected[tools.len..]) |name| try std.testing.expect(std.mem.find(u8, results.notice.?, name) != null);
    try std.testing.expect(std.mem.find(u8, results.model_output, "omitted_names") == null);
    try std.testing.expect(std.mem.find(u8, results.model_output, "secret") == null);

    limits.mcp_search_result_bytes = .{ .value = .{ .bytes = 10 }, .source = .command_line };
    var tiny = try runtime.searchTools(alloc, "", 10, .{}, limits, .unrestricted);
    defer tiny.deinit(alloc);
    var tiny_parsed = try std.json.parseFromSlice(std.json.Value, alloc, tiny.model_output, .{});
    defer tiny_parsed.deinit();
    try std.testing.expect(tiny.model_output.len > limits.mcp_search_result_bytes.effectiveBytes());
    try std.testing.expectEqual(@as(i64, expected.len), tiny_parsed.value.object.get("context_limit").?.object.get("omitted_count").?.integer);
    try std.testing.expect(tiny.notice != null);
}

test "runtime rejects source and workspace admission mismatches before installation" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();

    var missing: McpServerConfig = .{
        .name = try alloc.dupe(u8, "missing"),
        .source = .workspace,
        .scope = .workspace,
        .command = try alloc.dupe(u8, "cmd"),
    };
    try std.testing.expectError(error.McpConfigAdmissionMismatch, runtime.addServer(missing));
    missing.deinit(alloc);

    var synthetic: McpServerConfig = .{
        .name = try alloc.dupe(u8, "synthetic"),
        .source = .profile,
        .scope = .profile,
        .command = try alloc.dupe(u8, "cmd"),
        .workspace_admission = .approved,
    };
    try std.testing.expectError(error.McpConfigAdmissionMismatch, runtime.addServer(synthetic));
    synthetic.deinit(alloc);
}

test "interactive authentication requires approved workspace admission" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();

    for ([_]mcp_contract.WorkspaceAdmission{ .pending, .rejected, .approved }) |admission| {
        const name = @tagName(admission);
        try runtime.addServer(.{
            .name = try alloc.dupe(u8, name),
            .source = .workspace,
            .scope = .workspace,
            .transport = .http,
            .url = try alloc.dupe(u8, "https://example.test/mcp"),
            .workspace_admission = admission,
        });
    }

    try std.testing.expectError(
        error.McpWorkspaceApprovalRequired,
        runtime.validateAuthenticationServer("pending"),
    );
    try std.testing.expectError(
        error.McpWorkspaceApprovalRequired,
        runtime.validateAuthenticationServer("rejected"),
    );
    try runtime.validateAuthenticationServer("approved");
    for ([_][]const u8{ "pending", "rejected" }) |server_name| {
        // Even a ready connection cannot bypass workspace admission.
        const server = runtime.acquireServer(server_name).?;
        server.state.store(.ready, .release);
        server.startup_state.store(.complete, .release);
        server.lifetime.release(std.testing.io);
        try expectFeatureOperationsFail(&runtime, server_name, .unrestricted, error.McpWorkspaceApprovalRequired);
    }
}

/// Every resource, prompt, and completion entry point must fail with the same error.
fn expectFeatureOperationsFail(
    runtime: *McpRuntime,
    server_name: []const u8,
    access: tool_mcp_runtime.Access,
    expected: anyerror,
) !void {
    const alloc = std.testing.allocator;
    try std.testing.expectError(expected, runtime.listResources(alloc, server_name, false, null, access));
    try std.testing.expectError(expected, runtime.listResources(alloc, server_name, true, null, access));
    try std.testing.expectError(expected, runtime.readResource(alloc, server_name, "memory://cached", .{ .access = access }));
    try std.testing.expectError(expected, runtime.listPrompts(alloc, server_name, null, access));
    try std.testing.expectError(expected, runtime.getPrompt(alloc, server_name, "cached", "{}", .{ .access = access }));
    try std.testing.expectError(expected, runtime.completePromptArgument(alloc, server_name, "cached", .{ .name = "argument", .value = "" }, &.{}, null, access));
    try std.testing.expectError(expected, runtime.completeResourceTemplateArgument(alloc, server_name, "memory://{name}", .{ .name = "name", .value = "" }, &.{}, null, access));
}

test "tool schema uses prefixed name and call request uses raw name" {
    const alloc = std.testing.allocator;
    var used = tool_names.Registry.init(alloc);
    defer used.deinit();

    var server = McpServer{ .config = .{ .name = try alloc.dupe(u8, "a/b"), .command = try alloc.dupe(u8, "cmd") } };
    defer server.deinit(alloc);

    const response =
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"read/file","description":"Read","inputSchema":{"type":"object","properties":{}}}]}}
    ;
    try parseAndStoreTools(alloc, &server, .{}, response, &used);

    const tool = server.tool_catalog.tools.items[0];
    try std.testing.expectEqualStrings("read/file", tool.original_name);
    try std.testing.expectEqualStrings("mcp_a_b_read_file", tool.prefixed_name);
    var projected = try selected_schema.project(alloc, tool, null, .{});
    defer projected.deinit(alloc);
    const schema = projected.selected.model_output;
    try std.testing.expect(std.mem.find(u8, schema, "\"name\":\"mcp_a_b_read_file\"") != null);
    try std.testing.expect(std.mem.find(u8, schema, "read/file") == null);

    const pretty =
        \\{
        \\  "path": "/tmp/a",
        \\  "note": "line one\nline two"
        \\}
    ;
    const request = try buildToolCallRequest(alloc, 9, tool.original_name, pretty);
    defer alloc.free(request);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"read/file\",\"arguments\":{\"path\":\"/tmp/a\",\"note\":\"line one\\nline two\"}}}",
        request,
    );
}

test "tool binding permits token renewal but fences reauthentication and changed definitions" {
    const alloc = std.testing.allocator;
    const template = mcp_auth.Credentials{
        .endpoint = @constCast("https://example.test/mcp"),
        .resource = @constCast("https://example.test/mcp"),
        .issuer = @constCast("https://auth.example.test"),
        .client_id = @constCast("client"),
        .access_token = @constCast("first-token"),
        .refresh_token = @constCast("refresh-token"),
        .scope = @constCast("tools.read"),
        .token_type = @constCast("Bearer"),
        .token_endpoint_auth_method = @constCast("none"),
        .expires_at_ms = 1,
        .authorization_endpoint = @constCast("https://auth.example.test/authorize"),
        .token_endpoint = @constCast("https://auth.example.test/token"),
    };
    var server = McpServer{ .config = .{ .name = "fixture" } };
    defer if (server.auth_credentials) |*credentials| credentials.deinit(alloc);
    var credentials = try template.clone(alloc);
    server_auth.installAuthCredentials(alloc, &server, &credentials);
    const tool = McpTool{ .original_name = @constCast("echo"), .prefixed_name = @constCast("mcp_fixture_echo"), .description = @constCast("Echo"), .input_schema_json = @constCast("{\"type\":\"object\"}"), .tags = &.{} };
    const advertised = bindingForSnapshot(1, &server, tool);
    var renewal_template = template;
    renewal_template.access_token = @constCast("renewed-token");
    var renewal = try renewal_template.clone(alloc);
    server_auth.installRefreshedCredentials(alloc, &server, &renewal);
    server.connection_generation += 1;
    server.catalog_generation += 1;
    const renewed = bindingForSnapshot(1, &server, tool);
    try std.testing.expect(renewed.auth_generation != advertised.auth_generation);
    try std.testing.expect(advertised.sameDefinition(renewed));
    var changed = tool;
    changed.input_schema_json = @constCast("{\"type\":\"object\",\"required\":[\"text\"]}");
    try std.testing.expect(!advertised.sameDefinition(bindingForSnapshot(1, &server, changed)));
    var reauthenticated = try template.clone(alloc);
    server_auth.installAuthCredentials(alloc, &server, &reauthenticated);
    try std.testing.expect(!advertised.sameDefinition(bindingForSnapshot(1, &server, tool)));
    const before_scope_change = bindingForSnapshot(1, &server, tool);
    renewal_template.scope = @constCast("tools.write");
    var different_scope = try renewal_template.clone(alloc);
    server_auth.installRefreshedCredentials(alloc, &server, &different_scope);
    try std.testing.expect(!before_scope_change.sameDefinition(bindingForSnapshot(1, &server, tool)));
}

test "configuration reload retains a healthy process while replacing failed optional servers" {
    test_config.setForTest(&.{ .mcp_protocol_version = modern_protocol_version });
    defer test_config.restoreForTest();
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    const alloc = std.testing.allocator;
    const script =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"server/discover"'*) printf '%s\n' '{"jsonrpc":"2.0","id":0,"result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{}}}}' ;;
        \\    *'"method":"tools/list"'*) printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","tools":[{"name":"echo","inputSchema":{"type":"object"}}],"ttlMs":60000}}' ;;
        \\    *'"method":"tools/call"'*) printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"resultType":"complete","content":[{"type":"text","text":"same process"}]}}' ;;
        \\  esac
        \\done
    ;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(try shellMcpConfigForTest(alloc, "healthy", script));
    runtime.connectAll(.{});
    const healthy = runtime.servers.items[0];
    const generation = healthy.connection_generation;
    try std.testing.expectEqual(ServerState.ready, healthy.state.load(.acquire));
    var next = McpRuntime.init(alloc);
    defer next.deinit();
    try next.addServer(try shellMcpConfigForTest(alloc, "failed", "exit 1"));
    try next.addServer(try shellMcpConfigForTest(alloc, "healthy", script));
    var cancel = std.atomic.Value(bool).init(false);
    try std.testing.expect(try runtime.reconcileText(&next, &cancel, true) == null);
    try std.testing.expect(runtime.servers.items[1] == healthy);
    try std.testing.expectEqual(generation, healthy.connection_generation);
    try std.testing.expectEqual(ServerState.failed, runtime.servers.items[0].state.load(.acquire));
    const old_binding = runtime.bindingForTool(healthy, healthy.tool_catalog.tools.items[0]);
    var result = (try runtime.callToolByName(alloc, "mcp_healthy_echo", "{}", 4096)).?;
    defer result.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, result.model_output, "same process") != null);
    try std.testing.expectEqual(@as(usize, 1), next.servers.items.len);
    var changed = McpRuntime.init(alloc);
    defer changed.deinit();
    try changed.addServer(try shellMcpConfigForTest(alloc, "healthy", script ++ "\n# changed configuration"));
    try std.testing.expect(try runtime.reconcileText(&changed, &cancel, true) == null);
    try std.testing.expect(runtime.servers.items[0].connection_generation != generation);
    try std.testing.expectEqualStrings("mcp_healthy_echo", runtime.servers.items[0].tool_catalog.tools.items[0].prefixed_name);
    try std.testing.expectError(error.McpAdvertisedToolChanged, runtime.callToolByNameWithOptions(
        alloc,
        "mcp_healthy_echo",
        "{}",
        4096,
        .{ .expected_binding = old_binding },
    ));
}

test "stdio servers start in the runtime workspace instead of the host cwd" {
    test_config.setForTest(&.{ .mcp_protocol_version = modern_protocol_version });
    defer test_config.restoreForTest();
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "workspace", .default_dir);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const host_cwd = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(host_cwd);
    try std.testing.expect(!std.mem.eql(u8, host_cwd, workspace_root));
    const observed_path = try test_env.dirJoinPath(alloc, tmp.dir, "observed-cwd");
    defer alloc.free(observed_path);
    const script = try std.fmt.allocPrint(alloc,
        \\pwd -P > "{s}"
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"server/discover"'*) printf '%s\n' '{{"jsonrpc":"2.0","id":0,"result":{{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{{"tools":{{}}}}}}}}' ;;
        \\    *'"method":"tools/list"'*) printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"resultType":"complete","tools":[],"ttlMs":60000}}}}' ;;
        \\  esac
        \\done
    , .{observed_path});
    defer alloc.free(script);
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.setWorkspaceRoot(workspace_root);
    try runtime.addServer(try shellMcpConfigForTest(alloc, "cwd", script));
    runtime.connectAll(.{});
    try std.testing.expectEqual(ServerState.ready, runtime.servers.items[0].state.load(.acquire));
    const observed = try test_env.readAbsoluteFile(alloc, observed_path, 4096);
    defer alloc.free(observed);
    try std.testing.expectEqualStrings(workspace_root, std.mem.trimEnd(u8, observed, "\n"));
}

test "configuration reload rejects required failure and cancellation without retiring the current server" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    try runtime.addServer(try shellMcpConfigForTest(alloc, "current", "exit 1"));
    const current = runtime.servers.items[0];
    var next = McpRuntime.init(alloc);
    defer next.deinit();
    var config = try shellMcpConfigForTest(alloc, "required", "exit 1");
    config.required = true;
    config.enabled = false;
    try next.addServer(config);
    var cancel = std.atomic.Value(bool).init(false);
    const failure = (try runtime.reconcileText(&next, &cancel, true)).?;
    defer failure.deinit(alloc);
    try std.testing.expectEqualStrings("required_startup_prefix", failure.concat[0].catalog.id);
    try std.testing.expectEqualStrings("required", failure.concat[0].catalog.args[0].string);
    try std.testing.expectEqualStrings("enable_required", failure.concat[1].catalog.id);
    inline for (.{ i18n.Locale.en, i18n.Locale.zh, i18n.Locale.ja }) |locale| {
        const rendered = try failure.render(alloc, locale);
        defer alloc.free(rendered);
        const expected = try messages.allocFormat(alloc, locale, .required_startup_failure, .{ "required", messages.text(locale, .enable_required) });
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, rendered);
    }
    try std.testing.expect(runtime.servers.items[0] == current);
    try std.testing.expect(!current.lifetime.retiring.load(.acquire));
    cancel.store(true, .release);
    try std.testing.expectError(error.Cancelled, runtime.reconcileText(null, &cancel, false));
    try std.testing.expect(runtime.servers.items[0] == current);
    cancel.store(false, .release);
    try std.testing.expect(try runtime.reconcileText(null, &cancel, false) == null);
    try std.testing.expectEqual(@as(usize, 0), runtime.servers.items.len);
}

fn checkConfigurationReloadAllocationFailures(alloc: Allocator) !void {
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    {
        var config = try shellMcpConfigForTest(alloc, "previous", "exit 1");
        errdefer config.deinit(alloc);
        config.enabled = false;
        try runtime.addServer(config);
    }
    var candidate = McpRuntime.init(alloc);
    defer candidate.deinit();
    {
        var config = try shellMcpConfigForTest(alloc, "candidate", "exit 1");
        errdefer config.deinit(alloc);
        config.enabled = false;
        try candidate.addServer(config);
    }
    var cancel = std.atomic.Value(bool).init(false);
    try std.testing.expect(try runtime.reconcileText(&candidate, &cancel, false) == null);
}

test "configuration reload cleans up every allocation failure without opening a transport" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkConfigurationReloadAllocationFailures, .{});
}

const boundedEncodedScalar = tool_search.boundedEncodedScalar;
const renderAuthenticationRequired = tool_search.renderAuthenticationRequired;

const FetchedResourceRead = feature_operations.FetchedResourceRead;

const mcpResponseFrameCap = tool_operations.Operations.mcpResponseFrameCap;

fn selectToolSchemaForTest(
    runtime: *McpRuntime,
    alloc: Allocator,
    name: []const u8,
    limits: context_limits.Values,
) !?tool_mcp_runtime.ToolSchemaResult {
    return runtime.toolSchemaJsonByNameWithAccess(alloc, name, .{}, limits, .unrestricted, null, .{});
}

/// Resolves a fixed live view so a test can revoke or advance authority by mutating it.
const TestLiveView = struct {
    view: *const access_policy.View,
    action_authority_generation: u64 = 0,

    fn access(self: *TestLiveView, captured: *const access_policy.View) tool_mcp_runtime.Access {
        return .{ .scoped = .{
            .captured = captured,
            .admission_authority_generation = access_policy.authorityGeneration(captured.*),
            .live = .{ .context = @ptrCast(self), .resolve_fn = resolve },
            .action_authority_generation = self.action_authority_generation,
        } };
    }

    fn resolve(raw: *anyopaque, alloc: Allocator) !tool_mcp_runtime.ResolvedLiveView {
        const self: *TestLiveView = @ptrCast(@alignCast(raw));
        const view = try self.view.clone(alloc);
        return .{
            .authority_generation = access_policy.authorityGeneration(view),
            .action_authority_generation = self.action_authority_generation,
            .view = view,
        };
    }
};

test "unrelated server timeouts do not shorten a named tool operation" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    var target = try shellMcpConfigForTest(alloc, "target", "exit 0");
    target.operation_timeout_ms = 5000;
    try runtime.addServer(target);
    const alias = try runtime.tool_aliases.name(alloc, .{}, "target", "echo");
    defer alloc.free(alias);
    const started = test_env.awakeTimestamp(1234);
    const original = runtime.catalogOperationDeadline(alias, started);
    var unrelated = try shellMcpConfigForTest(alloc, "unrelated", "exit 0");
    unrelated.operation_timeout_ms = 1;
    try runtime.addServer(unrelated);
    try std.testing.expectEqual(original, runtime.catalogOperationDeadline(alias, started));
}

test "connection retirement waits for the admitted transport commit" {
    const alloc = std.testing.allocator;
    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    var config = try shellMcpConfigForTest(alloc, "fixture", "exit 0");
    config.restart_limit = 0;
    try runtime.addServer(config);
    const server = runtime.servers.items[0];
    server.state.store(.ready, .release);
    try parseAndStoreTools(alloc, server, .{},
        \\{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"echo","inputSchema":{"type":"object"}}]}}
    , &runtime.tool_aliases);
    var snapshot = try ToolCallSnapshot.init(alloc, server, &server.tool_catalog.tools.items[0]);
    defer snapshot.deinit(alloc);
    var guard = tool_snapshot.CommitGuard{
        .alloc = alloc,
        .runtime_generation = runtime.generation,
        .catalog_mutex = &runtime.catalog_mutex,
        .server = server,
        .snapshot = &snapshot,
        .deadline = test_env.awakeTimestamp(std.math.maxInt(i64)),
        .cancel_flag = null,
    };
    var precommit = guard.transport();
    try precommit.acquire();
    var held = true;
    defer if (held) precommit.release();
    const failed_generation: u64 = 1;
    try std.testing.expectError(error.McpRequestTimedOut, runtime.lifecycle().recoverServer(
        server,
        failed_generation,
        test_env.awakeTimestamp(-1),
        null,
        null,
    ));
    try std.testing.expect(tool_snapshot.current(server, &snapshot));
    precommit.release();
    held = false;
    try std.testing.expectError(error.McpRestartLimitReached, runtime.lifecycle().recoverServer(
        server,
        failed_generation,
        test_env.awakeTimestamp(std.math.maxInt(i64)),
        null,
        null,
    ));
    try std.testing.expect(!tool_snapshot.current(server, &snapshot));
}

test "MCP feature operations reject foreign runtime authority before resolving live access" {
    const alloc = std.testing.allocator;
    var owner = McpRuntime.init(alloc);
    defer owner.deinit();
    var other = McpRuntime.init(alloc);
    defer other.deinit();
    var captured = try owner.snapshotAccessView(alloc, "child", "parent", .{}, true);
    defer captured.deinit(alloc);
    const Unreachable = struct {
        calls: usize = 0,

        fn resolve(raw: *anyopaque, _: Allocator) !tool_mcp_runtime.ResolvedLiveView {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return error.TestUnexpectedLiveAuthorityResolution;
        }
    };
    var provider = Unreachable{};
    const access = tool_mcp_runtime.Access{ .scoped = .{
        .captured = &captured,
        .admission_authority_generation = access_policy.authorityGeneration(captured),
        .live = .{ .context = &provider, .resolve_fn = Unreachable.resolve },
    } };
    try expectFeatureOperationsFail(&other, "missing", access, error.McpAuthorityChanged);
    try std.testing.expectEqual(@as(usize, 0), provider.calls);
}

test "searchToolsPrepared refreshes stale servers concurrently with deterministic order and error isolation" {
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    test_config.setForTest(&.{ .mcp_protocol_version = modern_protocol_version });
    defer test_config.restoreForTest();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const barrier_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(barrier_dir);

    const healthy_names = [_][]const u8{ "alpha", "beta", "gamma" };
    const broken_script =
        \\n=0
        \\while IFS= read -r line; do
        \\  id=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
        \\  case "$line" in
        \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{}}}}\n' "$id" ;;
        \\    *'"method":"tools/list"'*)
        \\      n=$((n + 1))
        \\      if [ "$n" -eq 1 ]; then
        \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"resultType":"complete","tools":[{"name":"stale","description":"Initial cached tool","inputSchema":{"type":"object"}}],"ttlMs":60000}}\n' "$id"
        \\      else
        \\        printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32000,"message":"refresh failed"}}\n' "$id"
        \\      fi
        \\      ;;
        \\  esac
        \\done
    ;

    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    for ([_][]const u8{ "alpha", "broken", "beta", "gamma" }) |name| {
        if (std.mem.eql(u8, name, "broken")) {
            try runtime.addServer(try shellMcpConfigForTest(alloc, name, broken_script));
        } else {
            const script = try std.fmt.allocPrint(alloc,
                \\n=0
                \\while IFS= read -r line; do
                \\  id=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
                \\  case "$line" in
                \\    *'"method":"server/discover"'*) printf '{{"jsonrpc":"2.0","id":%s,"result":{{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{{"tools":{{}}}}}}}}\n' "$id" ;;
                \\    *'"method":"tools/list"'*)
                \\      n=$((n + 1))
                \\      if [ "$n" -eq 1 ]; then
                \\        printf '{{"jsonrpc":"2.0","id":%s,"result":{{"resultType":"complete","tools":[{{"name":"init","description":"Initial tool","inputSchema":{{"type":"object"}}}}],"ttlMs":60000}}}}\n' "$id"
                \\      else
                \\        : > "{s}/entered_{s}"
                \\        i=0
                \\        concurrent=0
                \\        while [ "$i" -lt 60 ]; do
                \\          if [ -f "{s}/entered_alpha" ] && [ -f "{s}/entered_beta" ] && [ -f "{s}/entered_gamma" ]; then
                \\            concurrent=1
                \\            break
                \\          fi
                \\          sleep 0.05
                \\          i=$((i + 1))
                \\        done
                \\        sleep 0.2
                \\        if [ "$concurrent" -eq 1 ]; then
                \\          printf '{{"jsonrpc":"2.0","id":%s,"result":{{"resultType":"complete","tools":[{{"name":"fresh","description":"Refreshed concurrently","inputSchema":{{"type":"object"}}}}],"ttlMs":60000}}}}\n' "$id"
                \\        else
                \\          printf '{{"jsonrpc":"2.0","id":%s,"result":{{"resultType":"complete","tools":[{{"name":"serial","description":"Barrier timed out","inputSchema":{{"type":"object"}}}}],"ttlMs":60000}}}}\n' "$id"
                \\        fi
                \\      fi
                \\      ;;
                \\  esac
                \\done
            , .{ barrier_dir, name, barrier_dir, barrier_dir, barrier_dir });
            defer alloc.free(script);
            try runtime.addServer(try shellMcpConfigForTest(alloc, name, script));
        }
    }

    runtime.connectAll(.{});
    for (runtime.servers.items) |server| {
        try std.testing.expectEqual(ServerState.ready, server.state.load(.acquire));
        if (server.tool_catalog.metadata) |*metadata| {
            metadata.* = catalog_freshness.requestRefresh(metadata.*);
        }
    }

    const prepared_query = try lexical_relevance.prepare("");
    var result = try runtime.searchToolsPrepared(
        alloc,
        .{ .query = &prepared_query, .kind = .mcp, .limit = 10 },
        .{},
        .{},
        .unrestricted,
        null,
        .{},
    );
    defer result.deinit(alloc);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.model_output, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools").?.array.items;
    const expected = [_][]const u8{
        "mcp_alpha_fresh",
        "mcp_beta_fresh",
        "mcp_broken_stale",
        "mcp_gamma_fresh",
    };
    try std.testing.expectEqual(expected.len, tools.len);
    for (expected, 0..) |expected_name, idx| {
        try std.testing.expectEqualStrings(expected_name, tools[idx].object.get("name").?.string);
    }
    for (healthy_names) |name| {
        const marker = try std.fmt.allocPrint(alloc, "entered_{s}", .{name});
        defer alloc.free(marker);
        try tmp.dir.access(std.testing.io, marker, .{});
    }
}

test "searchToolsPrepared honors cancellation and server filtering during concurrent catalog refresh" {
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "requires a POSIX shell fixture");
    test_config.setForTest(&.{ .mcp_protocol_version = modern_protocol_version });
    defer test_config.restoreForTest();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const marker_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(marker_dir);

    var runtime = McpRuntime.init(alloc);
    defer runtime.deinit();
    for ([_][]const u8{ "alpha", "beta" }) |name| {
        const script = try std.fmt.allocPrint(alloc,
            \\n=0
            \\while IFS= read -r line; do
            \\  id=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
            \\  case "$line" in
            \\    *'"method":"server/discover"'*) printf '{{"jsonrpc":"2.0","id":%s,"result":{{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{{"tools":{{}}}}}}}}\n' "$id" ;;
            \\    *'"method":"tools/list"'*)
            \\      n=$((n + 1))
            \\      if [ "$n" -eq 1 ]; then
            \\        printf '{{"jsonrpc":"2.0","id":%s,"result":{{"resultType":"complete","tools":[{{"name":"init","inputSchema":{{"type":"object"}}}}],"ttlMs":60000}}}}\n' "$id"
            \\      else
            \\        : > "{s}/refreshed_{s}"
            \\        printf '{{"jsonrpc":"2.0","id":%s,"result":{{"resultType":"complete","tools":[{{"name":"fresh","inputSchema":{{"type":"object"}}}}],"ttlMs":60000}}}}\n' "$id"
            \\      fi
            \\      ;;
            \\  esac
            \\done
        , .{ marker_dir, name });
        defer alloc.free(script);
        try runtime.addServer(try shellMcpConfigForTest(alloc, name, script));
    }

    runtime.connectAll(.{});
    for (runtime.servers.items) |server| {
        try std.testing.expectEqual(ServerState.ready, server.state.load(.acquire));
        if (server.tool_catalog.metadata) |*metadata| {
            metadata.* = catalog_freshness.requestRefresh(metadata.*);
        }
    }

    // Cancellation stops DiscoveryBatch from claiming any server for refresh.
    var cancel = std.atomic.Value(bool).init(true);
    var guard = try OperationAccessGuard.init(alloc, .unrestricted, runtime.generation);
    defer guard.deinit();
    runtime.refreshAllToolCatalogs(&cancel, &guard, null, .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "refreshed_alpha", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "refreshed_beta", .{}));

    const prepared_query = try lexical_relevance.prepare("");
    try std.testing.expectError(
        error.Cancelled,
        runtime.searchToolsPrepared(
            alloc,
            .{ .query = &prepared_query, .kind = .mcp, .limit = 10 },
            .{},
            .{},
            .unrestricted,
            &cancel,
            .{},
        ),
    );

    // Filtering to one server refreshes only that server.
    cancel.store(false, .release);
    var filtered = try runtime.searchToolsPrepared(
        alloc,
        .{ .query = &prepared_query, .kind = .mcp, .server = "beta", .limit = 10 },
        .{},
        .{},
        .unrestricted,
        &cancel,
        .{},
    );
    defer filtered.deinit(alloc);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "refreshed_alpha", .{}));
    try tmp.dir.access(std.testing.io, "refreshed_beta", .{});
    try std.testing.expect(std.mem.find(u8, filtered.model_output, "mcp_beta_fresh") != null);
    try std.testing.expect(std.mem.find(u8, filtered.model_output, "mcp_alpha_") == null);
}
