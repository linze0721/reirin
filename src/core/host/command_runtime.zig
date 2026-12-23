//! Stateful slash commands run against the same session owner as turns. The
//! public result is an owned protocol CommandOutcome; intermediate strings live
//! only in the request arena, never in a client or process-global UI state.
//! Snapshot text, when available, comes from the canonical typed CLI renderer;
//! settings and tree presentations remain structured only.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const builtins = @import("../../builtins/commands.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const acp = @import("engine/runtime.zig");
const acp_adapter = @import("acp.zig");
const jsonrpc = @import("../shared/jsonrpc.zig");
const commands = @import("commands.zig");
const session_host = @import("session_host.zig");
const settings = @import("settings.zig");
const queries = @import("queries.zig");
const command_policy = @import("command_policy.zig");
const command_workspace = @import("command_workspace.zig");
const command_services = @import("command_services.zig");
const command_extensions = @import("command_extensions.zig");
const command_wizards = @import("command_wizards.zig");
const crew_runtime = @import("crew.zig");
const config = @import("../config/config_runtime.zig");
const settings_store = @import("../config/settings_store.zig");
const settings_catalog = @import("../config/settings_catalog.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_query = @import("../config/model_query.zig");
const model_catalog = @import("../providers/model_catalog.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const side_agent = @import("../agent/side_agent.zig");
const prompt_completer = @import("../progress/prompt_completer.zig");
const credentials = @import("../auth/credentials.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const i18n = @import("../i18n/i18n.zig");
const messages = @import("../i18n/messages/app_commands.zig");
const output = @import("../output/output_contracts.zig");
const usage_report = @import("../session/usage_report.zig");
const usage_recovery = @import("../session/usage_recovery.zig");
const session_store = @import("../session/session_store.zig");
const session = @import("../session/session.zig");
const session_navigation = @import("../session/session_navigation.zig");
const image_attachments = @import("../images/image_attachments.zig");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");
const io_mod = @import("../shared/io.zig");
const Allocator = std.mem.Allocator;
const SessionHost = session_host.SessionHost;
const Connection = @import("host.zig").Connection;
const ClientKind = @FieldType(@import("host.zig").ClientInfo, "kind");
const Outcome = commands.Outcome;
pub const PendingSettings = [std.meta.fields(settings_catalog.SettingId).len]bool;

/// Caller owns the returned JSON, including when host is null for a client-local
/// command or a picker that does not require an attached session.
pub fn execute(client_kind: @FieldType(@import("host.zig").ClientInfo, "kind"), host: ?*SessionHost, alloc: Allocator, locale: i18n.Locale, line: []const u8) ![]u8 {
    return executeWithClientSections(client_kind, host, alloc, locale, line, null, null);
}

/// `client_sections` is the requesting terminal's own untrusted `/trace` Markdown.
pub fn executeWithClientSections(client_kind: @FieldType(@import("host.zig").ClientInfo, "kind"), host: ?*SessionHost, alloc: Allocator, locale: i18n.Locale, line: []const u8, client_sections: ?[]const u8, connection: ?*Connection) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var context: Context = .{ .host = host, .arena = arena.allocator(), .client_kind = client_kind, .client_sections = client_sections, .connection = connection };
    const scope = if (host) |active| active.environment.bind() else null;
    defer if (scope) |binding| {
        var owned = binding;
        owned.deinit();
    };
    // Like the former composer: every accepted slash command is recall
    // material, recorded before it runs and whatever its outcome.
    if (host) |active| recordAcceptedCommand(active, line);
    // commands.execute owns parsing, pure open/client-local dispatch and encoding.
    // Its allocator is the result allocator; the backend uses our request arena.
    return commands.execute(alloc, locale, line, .{ .ctx = &context, .run_fn = Context.run });
}

/// `_reirin/providers/use`: switches the session's provider through the same admission as
/// `/provider <id>`, without recording a typed command in prompt history.
pub fn useProvider(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, id: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var binding = host.environment.bind();
    defer binding.deinit();
    const outcome = try selectModelOrProvider(host, arena.allocator(), locale, "provider", id);
    return commands.encode(alloc, outcome);
}

/// The services `_reirin/services/run` starts.
pub const Service = enum { review, retro };

/// `_reirin/services/run`: the host handler `/review` or `/retro`
/// dispatches to, without recording a typed command in prompt history. Retro asks
/// its scope through the host's own question, not a client-local picker.
pub fn runService(_: ClientKind, _: *SessionHost, _: Allocator, _: i18n.Locale, _: Service) ![]u8 {
    return error.NotSupported;
}

/// One argument-less slash command through the same dispatch as `command/execute`.
fn runSlash(client_kind: ClientKind, host: *SessionHost, alloc: Allocator, locale: i18n.Locale, kind: command_specs.SlashKind) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var context: Context = .{ .host = host, .arena = arena.allocator(), .client_kind = client_kind, .client_sections = null, .connection = null };
    var binding = host.environment.bind();
    defer binding.deinit();
    return commands.encode(alloc, try Context.run(&context, alloc, locale, kind, ""));
}

/// Durable prompt history for a slash command, honoring the profile setting.
/// Pairing may contain a one-time secret, never recall material.
pub fn recordAcceptedCommand(host: *SessionHost, line: []const u8) void {
    var words = std.mem.tokenizeAny(u8, line, " \t\r\n");
    const head = words.next() orelse return;
    const operation = words.next();
    if (std.mem.eql(u8, head, "/computer") and operation != null and std.mem.eql(u8, operation.?, "pair")) return;
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    host.recordAcceptedPrompt(line, false);
}

/// Called by SessionHost after interaction responses and its maintenance tick.
/// Each service serializes its own state; never hold dispatch_mutex across this.
pub fn poll(host: *SessionHost) !void {
    var binding = host.environment.bind();
    defer binding.deinit();
    try applyPendingSettings(host);
    discardAbandonedNewQuestion(host);
    try command_policy.poll(host);
    try command_services.poll(host);
    try command_extensions.poll(host);
    try command_wizards.poll(host);
}

/// Profile/project persistence is owned by settings.Service. Runtime publication
/// is deferred while a prompt owns its captured config and credential route.
pub fn settingChanged(host: *SessionHost, alloc: Allocator, id_text: []const u8) !void {
    const id = std.meta.stringToEnum(settings_catalog.SettingId, id_text) orelse return error.InvalidParams;
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    var binding = host.environment.bind();
    defer binding.deinit();
    if (id == .sound_level) {
        if (comptime @import("../hosts/target.zig").is_wasm) return;
        if (host.runtime.cfg.minimal_kernel) return;
        try reloadConfiguration(host, alloc, id_text);
        try publishConfig(host);
        return;
    }
    if (id == .permission_mode) {
        // Like `/permissions`: authority changes at once, even mid-turn; the
        // running turn resolves its permission mode per tool call.
        var detailed = try config.loadMergedSettingsDetailedFromHome(alloc, host.runtime.cfg.home_override orelse host.environment.map().get("HOME"), (host.state() orelse return error.SessionNotFound).workspace_root);
        defer detailed.deinit(alloc);
        return command_policy.applyMode(host, effectivePermissionMode(host, detailed.settings.permission_mode), false);
    }
    host.pending_settings[@intFromEnum(id)] = true;
    try applyPendingSettingsLocked(host, alloc);
}

/// Records this session's explicit permission mode selection.
pub fn choosePermissionMode(host: *SessionHost, value: std.json.Value) void {
    const mode = if (value == .string) types.PermissionMode.parse(value.string) else null;
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    host.chosen_permission_mode = mode orelse return;
}

pub fn chosenPermissionMode(host: *SessionHost) ?types.PermissionMode {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    return host.chosen_permission_mode;
}

/// Caller holds dispatch_mutex. An explicit session choice wins over the profile.
fn effectivePermissionMode(host: *SessionHost, saved: ?types.PermissionMode) types.PermissionMode {
    if (host.chosen_permission_mode) |mode| return mode;
    return saved orelse config.default_permission_mode;
}

fn applyPendingSettings(host: *SessionHost) !void {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    try applyPendingSettingsLocked(host, host.alloc);
}

/// Caller holds dispatch_mutex. New roots capture the latest persisted model;
/// detached roots own their model and credentials and are never rewritten.
pub fn applyPendingModelLocked(host: *SessionHost) !void {
    const pending = &host.pending_settings[@intFromEnum(settings_catalog.SettingId.model)];
    if (!pending.* or host.running.load(.acquire) or acp.promptRunning(&host.runtime)) return;
    try reloadConfiguration(host, host.alloc, "model");
    pending.* = false;
    try host.publishConfig();
}

fn applyPendingSettingsLocked(host: *SessionHost, alloc: Allocator) !void {
    try applyPendingModelLocked(host);
    if (host.running.load(.acquire) or acp.promptRunning(&host.runtime) or host.backgrounds.liveness().active()) return;
    acp.reapRuntime(&host.runtime);
    var changed = false;
    for (std.meta.tags(settings_catalog.SettingId)) |id| {
        if (!host.pending_settings[@intFromEnum(id)]) continue;
        try reloadConfiguration(host, alloc, @tagName(id));
        host.pending_settings[@intFromEnum(id)] = false;
        changed = true;
    }
    if (changed) try host.publishConfig();
}

const Context = struct {
    host: ?*SessionHost,
    arena: Allocator,
    client_kind: @FieldType(@import("host.zig").ClientInfo, "kind"),
    client_sections: ?[]const u8,
    connection: ?*Connection,

    fn run(raw: *anyopaque, _: Allocator, locale: i18n.Locale, kind: command_specs.SlashKind, args: []const u8) !Outcome {
        const self: *Context = @ptrCast(@alignCast(raw));
        const alloc = self.arena;
        switch (kind) {
            .version => return .{ .text = build_options.version },
            .quit, .copy => return .none,
            .help => return .{ .open = .{ .surface = .help } },
            .resume_session => return .{ .open = .{ .surface = .session_picker } },
            .usage => if (self.client_kind == .tui) return .{ .open = .{ .surface = .usage } },
            .image => if (args.len == 0) return .{ .text = @import("../i18n/messages/app_input.zig").text(locale, .image_clipboard_unsupported) },
            else => {},
        }
        const host = self.host orelse return error.SessionNotFound;
        return switch (kind) {
            .status => statusOutcome(host, alloc, locale),
            .usage => usageOutcome(host, alloc, locale, self.client_kind != .tui),
            .permissions, .allowlist => command_policy.execute(host, alloc, locale, kind, args),
            .computer, .workspace => command_workspace.execute(host, alloc, locale, kind, args),
            .update, .compact, .undo => command_services.execute(host, alloc, locale, kind, args),
            .mcp, .skills => command_extensions.execute(host, alloc, locale, kind, args, self.client_kind),
            .provider => if (std.mem.eql(u8, args, "add"))
                command_wizards.execute(host, alloc, locale, kind, args)
            else
                selectModelOrProvider(host, alloc, locale, "provider", args),
            .model => selectModelOrProvider(host, alloc, locale, "model", args),
            .new_session => newSession(host, alloc, locale, self.connection),
            .rename_session => rename(host, alloc, locale, args),
            .fork_session, .session_tree => treeCommand(host, alloc, kind, args),
            .image => if (std.mem.eql(u8, args, "clear")) clearImages(host, alloc, locale) else attachImage(host, alloc, args),
            .trace => trace(host, alloc, locale, self.client_sections),
            .fast => toggleFast(host, alloc, locale),
            .notifications => sound(host, alloc, locale, args),
            .settings => settingsCommand(host, alloc, locale, args, .forClient(self.client_kind)),
            .crew => blk: {
                if (!std.mem.eql(u8, args, "--json")) return error.InvalidParams;
                // The CLI's persisted progress snapshot; the live picture is
                // `_reirin/crew/get` for the crew view and desktop.
                host.crew.ensureLoaded();
                var facts: @import("../crew/collector.zig").Snapshot = .{};
                host.crew.snapshot(&facts);
                const json = try (output.CrewSnapshot{ .locale = locale, .workspace_root = host.state().?.workspace_root, .standing = &facts.standing }).renderProgressJson(alloc);
                break :blk .{ .snapshot = .{ .snapshot_type = "crew", .json = json, .text = json } };
            },
            .help, .resume_session, .whiteboard, .quit, .copy, .version => unreachable,
        };
    }
};

fn snapshot(kind: []const u8, json: []const u8) Outcome {
    return .{ .snapshot = .{ .snapshot_type = kind, .json = json } };
}

fn requireIdle(host: *SessionHost) !void {
    if (host.running.load(.acquire) or acp.promptRunning(&host.runtime) or host.backgrounds.liveness().active()) return error.SessionBusy;
    acp.reapRuntime(&host.runtime);
}

fn statusOutcome(host: *SessionHost, alloc: Allocator, locale: i18n.Locale) !Outcome {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    return commands.snapshotOutcome(alloc, "status", try statusSnapshot(host, alloc, locale));
}

/// Caller holds dispatch_mutex until the borrowed session fields are rendered.
fn statusSnapshot(host: *SessionHost, alloc: Allocator, locale: i18n.Locale) !output.StatusSnapshot {
    const active = host.state() orelse return error.SessionNotFound;
    const auth: auth_runtime.StatusSnapshot = .{
        .provider = active.provider,
        .active_source = active.credential_source,
        .provider_configured = active.provider.isSelected(),
    };
    const connected = try credentials.connectedProviders(alloc, host.runtime.configured_providers);
    const definition = host.runtime.configured_providers.get(active.provider.label());
    return .{
        .locale = locale,
        .model = active.model,
        .provider = active.provider,
        .provider_endpoint = if (definition) |provider| provider.base_url else null,
        .version = build_options.version,
        .auth = auth,
        .auth_help = auth.missingHelp(),
        .connected_providers = connected,
        .permission_mode = active.permission_mode,
        .workspace_root = active.workspace_root,
        .history_turns = active.session_rt.agent.history.items.len,
        .session_permission_grants = active.session_grants.len,
        .agent_step_limit = active.agent_step_limit,
    };
}

fn usageOutcome(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, include_labels: bool) !Outcome {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    var report = try usageReport(host, alloc, .days_30);
    defer report.deinit(alloc);
    return commands.snapshotOutcome(alloc, "usage", output.UsageSnapshot{ .locale = locale, .report = &report, .include_labels = include_labels });
}

/// Caller holds dispatch_mutex while sampling the session and side services.
fn usageReport(host: *SessionHost, alloc: Allocator, scope: usage_report.Scope) !usage_report.Snapshot {
    var report = if (scope == .session) try sessionUsage(host, alloc) else try profileUsage(host, alloc, scope);
    errdefer report.deinit(alloc);
    const active = host.state() orelse return error.SessionNotFound;
    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    report.history_turns = session.rawHistoryTurnCount(active.session_rt.agent.history.items);
    active.session_write_mutex.unlock(io_mod.getIo());
    report.origins.set(.planner, host.runtime.side_services.plannerUsage());
    return report;
}

/// Caller owns the bare canonical UsageSnapshot JSON. Profile scopes also work
/// without a session, using the requesting connection's captured home directory.
pub fn usageSnapshot(host: ?*SessionHost, alloc: Allocator, locale: i18n.Locale, scope: usage_report.Scope, captured_home: ?[]const u8, include_labels: bool) ![]u8 {
    var report = if (host) |owner| blk: {
        owner.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer owner.dispatch_mutex.unlock(io_mod.getIo());
        var binding = owner.environment.bind();
        defer binding.deinit();
        break :blk try usageReport(owner, alloc, scope);
    } else blk: {
        if (scope == .session) return error.SessionNotFound;
        const home = captured_home orelse return error.HomeNotSet;
        var profile: @import("../session/profile_usage_runtime.zig").Runtime = .{};
        defer profile.deinit(alloc);
        if (try profile.initialize(alloc, home) == .unavailable) return profile.lastError() orelse error.ProfileUsageUnavailable;
        break :blk try profileUsageFromRuntime(&profile, alloc, home, scope);
    };
    defer report.deinit(alloc);
    return (output.UsageSnapshot{ .locale = locale, .report = &report, .include_dashboard_details = true, .include_labels = include_labels }).renderJson(alloc);
}

fn sessionUsage(host: *SessionHost, alloc: Allocator) !usage_report.Snapshot {
    const active = host.state() orelse return error.SessionNotFound;
    return if (host.runtime.dispatch_subagent_host) |children| children_report: {
        const snapshots = try children.childUsageSnapshots(alloc);
        defer {
            for (snapshots) |*child| child.deinit(alloc);
            alloc.free(snapshots);
        }
        break :children_report try active.session_rt.usage.reportSnapshotIncluding(alloc, snapshots);
    } else try active.session_rt.usage.reportSnapshot(alloc);
}

fn profileUsage(host: *SessionHost, alloc: Allocator, scope: usage_report.Scope) !usage_report.Snapshot {
    const active = host.state() orelse return error.SessionNotFound;
    const home = host.runtime.cfg.home_override orelse host.environment.map().get("HOME") orelse return error.HomeNotSet;
    if (try active.session_rt.ensureProfileUsageReadable(host.alloc, home) == .unavailable) return active.session_rt.profile_usage.lastError() orelse error.ProfileUsageUnavailable;
    return profileUsageFromRuntime(&active.session_rt.profile_usage, alloc, home, scope);
}

fn profileUsageFromRuntime(profile: *@import("../session/profile_usage_runtime.zig").Runtime, alloc: Allocator, home: []const u8, scope: usage_report.Scope) !usage_report.Snapshot {
    var recovery = try usage_recovery.collectFromHomeConservative(alloc, home);
    defer recovery.deinit(alloc);
    return profile.snapshot(alloc, scope, @max(io_mod.milliTimestamp(), 0), .{
        .facts = recovery.facts,
        .incidents = recovery.incidents,
        .pending = recovery.pending,
        .unknown_pending = recovery.unknown_pending,
    });
}

/// Caller holds `host.dispatch_mutex`. Snapshots the active provider and
/// credential, releases `dispatch_mutex` across the synchronous HTTP fetch,
/// and commits the refreshed catalog only if the session route is unchanged.
fn refreshModelCatalogForOptionsUnlocked(host: *SessionHost) !void {
    if (comptime @import("../hosts/target.zig").is_wasm) return;
    if (host.runtime.cfg.minimal_kernel) return;
    const active = host.state() orelse return;
    const provider = host.runtime.cfg.provider_set.select(active.provider).model_catalog orelse return;
    std.debug.assert(host.runtime.active_prompt == null);

    const now = io_mod.milliTimestamp();
    const current_access: credentials.CatalogAccess = if (host.runtime.cfg.auth_mode == .host_managed)
        .host_managed
    else
        credentials.catalogAccessForCredential(active.credential_source, active.api_key);
    const requested = model_catalog.AccessMetadata.init(current_access);
    const resolver = &host.runtime.capability_resolver;
    const access_changed = !std.meta.eql(resolver.provider_id, provider.provider_id) or
        resolver.requested_access == null or !std.meta.eql(resolver.requested_access.?, requested);
    const expired = if (provider.refresh_interval_ms) |interval|
        now < resolver.last_attempt_ms or now - resolver.last_attempt_ms >= interval
    else
        false;
    if (resolver.state != .idle and !access_changed and !expired) return;

    const expected_provider = active.provider;
    const expected_credential_source = active.credential_source;
    const api_key_copy = try host.alloc.dupe(u8, active.api_key);
    defer {
        std.crypto.secureZero(u8, api_key_copy);
        host.alloc.free(api_key_copy);
    }
    const endpoint_copy = try host.alloc.dupe(u8, host.runtime.cfg.gateway_models_path);
    defer host.alloc.free(endpoint_copy);
    const fetch_access: credentials.CatalogAccess = if (host.runtime.cfg.auth_mode == .host_managed)
        .host_managed
    else
        credentials.catalogAccessForCredential(expected_credential_source, api_key_copy);

    var result: model_catalog.FetchResult = undefined;
    {
        host.dispatch_mutex.unlock(io_mod.getIo());
        defer host.dispatch_mutex.lockUncancelable(io_mod.getIo());
        var cancel_flag = std.atomic.Value(bool).init(false);
        result = model_catalog.fetchWithPublicFallback(provider, host.runtime.alloc, .{
            .access = fetch_access,
            .endpoint = endpoint_copy,
            .cancel_flag = &cancel_flag,
        });
    }

    if (host.running.load(.acquire) or acp.promptRunning(&host.runtime) or host.backgrounds.liveness().active()) {
        if (result == .loaded) model_catalog.freeModelCatalog(host.runtime.alloc, &result.loaded.catalog);
        return;
    }
    const current = host.state() orelse {
        if (result == .loaded) model_catalog.freeModelCatalog(host.runtime.alloc, &result.loaded.catalog);
        return;
    };
    if (!current.provider.eql(expected_provider) or
        current.credential_source != expected_credential_source or
        !std.mem.eql(u8, current.api_key, api_key_copy))
    {
        if (result == .loaded) model_catalog.freeModelCatalog(host.runtime.alloc, &result.loaded.catalog);
        return;
    }

    switch (result) {
        .loaded => |*loaded| {
            host.runtime.capability_resolver.adoptOwnedCatalog(host.runtime.alloc, provider, fetch_access, &loaded.catalog);
        },
        .failed => |failed| {
            if (failed.failure.category == .cancellation) return error.Cancelled;
            const committed_resolver = &host.runtime.capability_resolver;
            const committed_access_changed = !std.meta.eql(committed_resolver.provider_id, provider.provider_id) or
                committed_resolver.requested_access == null or !std.meta.eql(committed_resolver.requested_access.?, requested);
            committed_resolver.last_attempt_ms = io_mod.milliTimestamp();
            committed_resolver.requested_access = requested;
            committed_resolver.provider_id = provider.provider_id;
            if (committed_access_changed) {
                if (committed_resolver.catalog.items.len > 0) telemetry.log(.warn, "gateway", .{}, "dropping model catalog after access changed entries={d}", .{committed_resolver.catalog.items.len});
                model_catalog.freeModelCatalog(host.runtime.alloc, &committed_resolver.catalog);
                committed_resolver.catalog = .empty;
            }
            if (committed_resolver.catalog.items.len == 0) committed_resolver.state = .failed;
            telemetry.log(.err, "gateway", .{}, "model catalog refresh failed category={t} retained={}", .{ failed.failure.category, committed_resolver.state == .ready });
        },
    }
}

/// The model list and slash model selection share the session's actual provider
/// catalog. Refresh is serialized with ACP config changes, not duplicated.
pub fn modelsList(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, query: ?[]const u8) ![]u8 {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    var binding = host.environment.bind();
    defer binding.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    if (host.runtime.model_cache == null and !host.running.load(.acquire) and !acp.promptRunning(&host.runtime) and !host.backgrounds.liveness().active()) {
        acp.reapRuntime(&host.runtime);
        try refreshModelCatalogForOptionsUnlocked(host);
    }
    // As main's /model: other providers' catalogs load when the menu asks, not on every switch.
    try @import("startup.zig").warmModels(host);
    if (host.state() == null) return error.SessionNotFound;
    const value = try modelSnapshot(host, arena.allocator(), locale);
    return queries.modelsList(alloc, value, query);
}

/// Results borrow neither the asynchronous file index nor a skill catalog lease.
pub fn complete(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, kind: queries.CompletionKind, query: []const u8, limit: ?usize, refresh_files: bool) ![]u8 {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    var binding = host.environment.bind();
    defer binding.deinit();
    const active = host.state() orelse return error.SessionNotFound;
    if (kind == .file) {
        const scope = host.runtime.workspace_access.scope(active.workspace_root);
        return host.file_completions.query(host.alloc, alloc, scope, host.workspace_epoch, query, limit, refresh_files);
    }
    var catalog = host.runtime.skills.acquireCatalog();
    defer catalog.deinit();
    var context: queries.CompletionContext = .{ .commands = builtins.slash_registry, .skills = catalog.items, .locale = locale };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    if (kind == .model) {
        if (host.runtime.model_cache == null and !host.running.load(.acquire) and !acp.promptRunning(&host.runtime) and !host.backgrounds.liveness().active()) {
            acp.reapRuntime(&host.runtime);
            try refreshModelCatalogForOptionsUnlocked(host);
        }
        try @import("startup.zig").warmModels(host);
        if (host.state() == null) return error.SessionNotFound;
        context.models = try modelSnapshot(host, arena.allocator(), locale);
        context.loading = context.models.loading;
    }
    return queries.complete(alloc, context, kind, query, limit);
}

/// Run on the registry's side-job executor. All borrowed session facts and the
/// credential are copied before releasing the session lock for the model call.
pub fn suggest(host: *SessionHost, alloc: Allocator) ![]u8 {
    var binding = host.environment.bind();
    defer binding.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const request_alloc = arena.allocator();
    var context: prompt_completer.NextPromptContext = .{};
    var route: side_agent.Route = undefined;
    var session_id: []const u8 = undefined;
    {
        host.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer host.dispatch_mutex.unlock(io_mod.getIo());
        const active = host.state() orelse return error.SessionNotFound;
        session_id = try request_alloc.dupe(u8, active.session_id);
        route = try side_agent.Route.init(alloc, .{
            .stream_provider = host.runtime.cfg.provider_set.select(active.provider).agent_stream_or_unavailable(),
            .model = active.model,
            .api_key = active.api_key,
            .account_id = active.account_id,
            .credential_source = active.credential_source,
            .capabilities = try resolveCapabilities(host, request_alloc, active.model),
        });
        errdefer route.deinit(alloc);
        if (host.drafts) |*store| {
            var current = try store.snapshot(request_alloc);
            defer current.deinit();
            if (current.draft.text.len > 4 * 1024) return error.InvalidParams;
            context.draft = try request_alloc.dupe(u8, current.draft.text);
        }
        active.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer active.session_write_mutex.unlock(io_mod.getIo());
        var turns = std.mem.reverseIterator(active.session_rt.agent.history.items);
        while (turns.next()) |turn| switch (turn) {
            .compacted_summary => {},
            inline .assistant, .interrupted => |entry, tag| {
                context.request = try request_alloc.dupe(u8, entry.user.text);
                context.notes = try request_alloc.dupe(u8, if (tag == .assistant) entry.assistant else entry.assistant orelse "");
                if (entry.execution.checklist) |checklist| context.checklist = try types.dupeTurnChecklist(request_alloc, checklist);
                break;
            },
        };
    }
    defer route.deinit(alloc);
    return queries.suggest(alloc, .{
        .context = context,
        .route = .{ .stream_provider = route.stream_provider, .model = route.model, .api_key = route.api_key, .account_id = route.account_id, .credential_source = route.credential_source, .provider_options = route.provider_options, .capabilities = route.capabilities },
        .cancel_flag = &host.query_cancel,
        .telemetry_ctx = .{ .session_id = session_id },
        .session_id = session_id,
    });
}

fn modelSnapshot(host: *SessionHost, alloc: Allocator, locale: i18n.Locale) !output.ModelListSnapshot {
    // The caller supplies a request arena: cached catalogs own every projected
    // string, including peer-qualified ids, until this request is encoded.
    var sources: []const []const u8 = &.{};
    var private_models_hidden = false;
    var public_only_reason: ?credentials.CatalogPublicOnlyReason = null;
    var access_level: @FieldType(output.ModelListSnapshot, "access_level") = null;
    var credential_source: ?credentials.Source = null;
    var loading = false;
    const active_provider = host.state().?.provider;
    const entries = if (comptime @import("../hosts/target.zig").is_wasm) host.runtime.capability_resolver.catalogEntries() orelse &.{} else if (host.runtime.model_cache) |*cache| cached: {
        const catalog_snapshot = try cache.snapshotCatalog(alloc);
        private_models_hidden = catalog_snapshot.private_models_hidden;
        public_only_reason = catalog_snapshot.public_only_reason;
        access_level = catalog_snapshot.access_level;
        credential_source = catalog_snapshot.credential_source;
        loading = catalog_snapshot.loading;
        if (catalog_snapshot.catalog.items.len != 0) {
            if (catalog_snapshot.active_provider == null) {
                if (host.runtime.capability_resolver.catalogEntries()) |fallback| {
                    if (fallback.len != 0) {
                        const combined = try alloc.alloc(model_catalog.ModelCatalogEntry, fallback.len + catalog_snapshot.catalog.items.len);
                        @memcpy(combined[0..fallback.len], fallback);
                        @memcpy(combined[fallback.len..], catalog_snapshot.catalog.items);
                        const combined_sources = try alloc.alloc([]const u8, combined.len);
                        const active_label = if (active_provider.isSelected()) active_provider.label() else "";
                        for (combined_sources[0..fallback.len]) |*src| src.* = active_label;
                        @memcpy(combined_sources[fallback.len..], catalog_snapshot.sources);
                        sources = combined_sources;
                        break :cached combined;
                    }
                }
            }
            sources = catalog_snapshot.sources;
            break :cached catalog_snapshot.catalog.items;
        }
        break :cached host.runtime.capability_resolver.catalogEntries() orelse &.{};
    } else host.runtime.capability_resolver.catalogEntries() orelse &.{};
    const ids = try alloc.alloc([]const u8, entries.len);
    for (entries, ids) |entry, *id| id.* = entry.id;
    return .{ .locale = locale, .ids = ids, .details = entries, .sources = sources, .provider = active_provider, .private_models_hidden = private_models_hidden, .public_only_reason = public_only_reason, .access_level = access_level, .credential_source = credential_source, .loading = loading };
}

// ACP has already implemented credential staging, provider binding, model
// persistence and capability checks. Capture its response instead of maintaining
// a second mutation path or forwarding an uncorrelated RPC response to clients.
const RpcCapture = struct {
    alloc: Allocator,
    failed: ?[]const u8 = null,

    fn receive(raw: ?*anyopaque, line: []const u8) !void {
        const self: *RpcCapture = @ptrCast(@alignCast(raw.?));
        const parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, std.mem.trimEnd(u8, line, "\r\n"), .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidSessionResponse;
        if (parsed.value.object.get("error")) |failure| {
            const message = if (failure == .object) failure.object.get("message") else null;
            self.failed = try self.alloc.dupe(u8, if (message != null and message.? == .string) message.?.string else "Session command failed");
        }
    }
};

fn setConfigLocked(host: *SessionHost, alloc: Allocator, id: []const u8, value: []const u8) !?[]const u8 {
    const active = host.state() orelse return error.SessionNotFound;
    const params = try std.json.Stringify.valueAlloc(alloc, .{ .sessionId = active.session_id, .configId = id, .value = value }, .{});
    var capture: RpcCapture = .{ .alloc = alloc };
    const previous = host.runtime.writer;
    host.runtime.writer = jsonrpc.Writer.initCallback(&capture, RpcCapture.receive);
    defer host.runtime.writer = previous;
    var message: jsonrpc.Message = .{ .id = .{ .integer = 0 }, .method = "session/set_config_option", .params_raw = params };
    try acp_adapter.dispatchMessage(&host.runtime, &message);
    return capture.failed;
}

fn selectModel(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, raw: []const u8, comptime view: enum { notice, settings }, presentation: settings.Presentation) !Outcome {
    const accepted = blk: {
        host.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer host.dispatch_mutex.unlock(io_mod.getIo());
        const value = std.mem.trim(u8, raw, " \t\r\n");
        if (value.len == 0) return error.InvalidParams;
        const active = host.state() orelse return error.SessionNotFound;
        // Only an exact match from the active catalog can disambiguate a bare
        // namespaced ID; a fuzzy hit cannot rescue a mistyped provider.
        const candidate = config.resolveModelArgument(host.runtime.configured_providers, value);
        const catalog_ids = if ((candidate.provider orelse active.provider).eql(active.provider))
            (try modelSnapshot(host, alloc, locale)).ids
        else
            &.{};
        const argument = try settings.resolveModelWrite(host.runtime.configured_providers, active.provider, value, catalog_ids);
        const provider = argument.provider orelse active.provider;
        const selected = model_query.resolve(catalog_ids, argument.model) orelse argument.model;
        // Exactly the picker convention: persist desired state now, not the
        // canonical session preferences still owned by an executing root.
        const result = try settingService(host, alloc, presentation).setResolvedModel(locale, provider, selected);
        host.pending_settings[@intFromEnum(settings_catalog.SettingId.model)] = true;
        break :blk .{ .result = result, .deferred = host.running.load(.acquire) or acp.promptRunning(&host.runtime) };
    };
    // Registry propagation must not nest session dispatch leases. Standalone
    // hosts use the same setting notification and boundary application.
    if (host.setting_changed_fn) |notify| {
        try notify(host.new_session_context.?, host, "model");
    } else try settingChanged(host, alloc, "model");
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, accepted.result, .{});
    defer parsed.deinit();
    const model = for (parsed.value.object.get("rows").?.array.items) |row| {
        if (std.mem.eql(u8, row.object.get("id").?.string, "model")) break row.object.get("value").?.string;
    } else return error.InvalidSessionResponse;
    const prefix = if (accepted.deferred) messages.text(locale, .model_next) else messages.text(locale, .model_switched);
    const text = try std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, model });
    // `/settings model <id>` carries the same line as `/model <id>`: a
    // settings snapshot without text is not a renderable command outcome.
    if (view == .settings) return .{ .snapshot = .{ .snapshot_type = "settings", .json = accepted.result, .text = text } };
    return .{ .text = text };
}

fn selectModelOrProvider(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, id: []const u8, raw: []const u8) !Outcome {
    if (comptime !@import("../hosts/target.zig").is_wasm) {
        if (std.mem.eql(u8, id, "model") and !host.runtime.cfg.browser_terminal) return selectModel(host, alloc, locale, raw, .notice, .display);
    }
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0) return error.InvalidParams;
    if (acp.supportsNativeAdmission(&host.runtime)) {
        if (std.mem.eql(u8, id, "provider")) {
            const current = host.state() orelse return error.SessionNotFound;
            const same = std.mem.eql(u8, current.provider.label(), value);
            const policy = @import("../auth/auth_transition.zig");
            switch (policy.decideProviderSwitch(.{
                .current = current.provider,
                .target = if (same) current.provider else @import("../config/model_provider.zig").parse(value) orelse return error.InvalidParams,
                .target_credential_ready = same and current.credential_source != null,
                .stream_active = host.running.load(.acquire),
                .queued_prompts = host.backgrounds.liveness().queued,
            })) {
                .no_change => {
                    const text = @import("../i18n/localized_text.zig").format(.app_auth, "already_using", &.{.{ .string = value }});
                    return .{ .text = try text.render(alloc, locale) };
                },
                .busy => return error.SessionBusy,
                .prepare => return command_wizards.switchProviderLocked(host, alloc, locale, value, null),
            }
        }
    }
    try requireIdle(host);
    var selected = value;
    if (std.mem.eql(u8, id, "model")) {
        const argument = config.resolveModelArgument(host.runtime.configured_providers, value);
        const active = host.state() orelse return error.SessionNotFound;
        if (argument.provider == null or argument.provider.?.eql(active.provider)) {
            try refreshModelCatalogForOptionsUnlocked(host);
            try requireIdle(host);
            const current_active = host.state() orelse return error.SessionNotFound;
            if (argument.provider == null or argument.provider.?.eql(current_active.provider)) {
                const catalog = try modelSnapshot(host, alloc, locale);
                selected = model_query.resolve(catalog.ids, argument.model) orelse argument.model;
            }
        }
    }
    const previous_provider = host.state().?.provider;
    const previous_model = try alloc.dupe(u8, host.state().?.model);
    if (try setConfigLocked(host, alloc, id, selected)) |failure| return .{ .text = failure };
    const active = host.state().?;
    const model_changed = !previous_provider.eql(active.provider) or !std.mem.eql(u8, previous_model, active.model);
    if (model_changed and active.fast_mode) try commitFast(host, false);
    const patch: config.UserSettingsPatch = if (std.mem.eql(u8, id, "provider"))
        .{ .provider = active.provider, .fast_mode = if (model_changed) false else null }
    else
        .{ .provider = if (!previous_provider.eql(active.provider)) active.provider else null, .model_preference = .{ .provider = active.provider, .model = active.model }, .fast_mode = if (model_changed) false else null };
    persistProfile(host, patch) catch |err| {
        try publishConfig(host);
        return .{ .text = try std.fmt.allocPrint(alloc, "{s}: {s}; profile settings were not saved ({s})", .{ id, active.model, @errorName(err) }) };
    };
    try publishConfig(host);
    return .{ .text = try std.fmt.allocPrint(alloc, "{s}{s}", .{ messages.text(locale, .model_switched), active.model }) };
}

fn persistProfile(host: *SessionHost, patch: config.UserSettingsPatch) !void {
    // The terminal's accepted model/mode changes use the existing SDK callbacks
    // in the config mutation owner, never a native profile write here.
    if (host.runtime.cfg.browser_terminal) return;
    const home = host.runtime.cfg.home_override orelse io_mod.getenv("HOME") orelse return error.HomeNotSet;
    var store = try settings_store.Store.initFromHome(host.alloc, home, .writable);
    defer store.deinit(host.alloc);
    _ = try store.applyUserPatch(host.alloc, patch);
}

fn newSession(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, connection: ?*Connection) !Outcome {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    if (connection) |client| {
        if (client.info.kind != .acp and host.hasConnection(client.id)) {
            host.new_question_mutex.lockUncancelable(io_mod.getIo());
            defer host.new_question_mutex.unlock(io_mod.getIo());
            if (host.pending_new) |pending| {
                if (pending.connection_id != client.id) return error.InteractionPending;
                return .{ .interaction = pending.id };
            }
            const managed = host.runtime.managed_executions;
            if (managed == null or managed.?.runtime.runningCapturedCount() == 0) return sessionOutcome(try host.newSession(), alloc);
            const copy = @import("../i18n/messages/commands.zig");
            const id = try host.interactions.openQuestions(alloc, &.{.{
                .question = copy.text(locale, .new_background_question),
                .options = &.{
                    .{ .label = copy.text(locale, .new_background_keep) },
                    .{ .label = copy.text(locale, .new_background_stop) },
                },
                .submission = .choice,
            }}, .{ .publish_resolution = false });
            host.pending_new = .{ .connection_id = client.id, .id = id };
            return .{ .interaction = id };
        }
    }
    return sessionOutcome(try host.newSession(), alloc);
}

/// The routing client receives the same SessionSummary as an immediate `/new`.
/// The broker validates the single-choice response before this command acts on it.
pub fn resolveNewQuestion(host: *SessionHost, alloc: Allocator, connection_id: u64, id: []const u8, answer: ?std.json.Value) !?[]const u8 {
    {
        // Normal tool interactions must be answerable without taking the turn's
        // dispatch lock. Only take it to perform session navigation.
        host.new_question_mutex.lockUncancelable(io_mod.getIo());
        defer host.new_question_mutex.unlock(io_mod.getIo());
        const pending = host.pending_new orelse return null;
        if (!std.mem.eql(u8, pending.id, id)) return null;
        if (pending.connection_id != connection_id) return error.InteractionClosed;
        if (answer) |value| {
            try host.interactions.respond(connection_id, id, value);
        } else {
            try host.interactions.cancel(connection_id, id);
        }
        host.pending_new = null;
        host.interactions.discard(id);
    }
    const value = answer orelse return "{}";
    const selected = value.object.get("answers").?.array.items[0].object.get("selected").?.array.items[0].string;
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    var binding = host.environment.bind();
    defer binding.deinit();
    const target = try host.newSession();
    const result = try commands.encode(alloc, try sessionOutcome(target, alloc));
    if (std.mem.eql(u8, selected, "1")) host.runtime.managedExecutions().stopBackgroundProcesses();
    return result;
}

fn discardAbandonedNewQuestion(host: *SessionHost) void {
    host.new_question_mutex.lockUncancelable(io_mod.getIo());
    defer host.new_question_mutex.unlock(io_mod.getIo());
    const pending = host.pending_new orelse return;
    if (host.hasConnection(pending.connection_id)) return;
    host.pending_new = null;
    host.interactions.discard(pending.id);
}

fn sessionOutcome(target: *SessionHost, alloc: Allocator) !Outcome {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try target.summary(&out.writer, null);
    return snapshot("session", try out.toOwnedSlice());
}

fn rename(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, raw: []const u8) !Outcome {
    const title = std.mem.trim(u8, raw, " \t\r\n");
    if (title.len == 0) return error.InvalidParams;
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    try host.rename(title);
    const text = @import("../i18n/localized_text.zig").format(.app_commands, "renamed", &.{.{ .string = title }});
    return .{ .text = try text.render(alloc, locale) };
}

fn treeCommand(host: *SessionHost, alloc: Allocator, kind: command_specs.SlashKind, args: []const u8) !Outcome {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    try requireIdle(host);
    const parsed = try session_navigation.parse_command(if (kind == .fork_session) .fork else .tree, args);
    if (kind == .fork_session) return switch (parsed) {
        .select => |entry| try sessionOutcome(try host.fork(entry), alloc),
        .browse => .{ .open = .{ .surface = .tree } },
        else => error.InvalidParams,
    };
    const action: queries.TreeAction = switch (parsed) {
        .browse => return .{ .open = .{ .surface = .tree } },
        .select => |id| .{ .action = .select, .entry_id = id },
        .label => |label| .{ .action = .label, .entry_id = label.id, .text = label.text },
        .unlabel => |id| .{ .action = .unlabel, .entry_id = id },
        .recover => |backup| if (backup) |id| .{ .action = .recover, .backup_id = id } else return .{ .open = .{ .surface = .tree } },
    };
    if (try host.applyTreeAction(action)) |interaction_id| return .{ .interaction = interaction_id };
    return snapshot("tree", try (try host.sessionQueries(alloc)).tree());
}

fn publishDraft(host: *SessionHost, alloc: Allocator) !void {
    const store = if (host.drafts) |*value| value else return error.SessionPersistenceUnavailable;
    var current = try store.snapshot(alloc);
    defer current.deinit();
    try host.publish(.{ .type = "draft", .draft = current.draft, .origin_connection_id = host.command_connection orelse 0 });
}

fn attachImage(host: *SessionHost, alloc: Allocator, raw: []const u8) !Outcome {
    const active = host.state() orelse return error.SessionNotFound;
    const store = if (host.drafts) |*value| value else return error.SessionPersistenceUnavailable;
    const blobs = host.blobs orelse return error.SessionPersistenceUnavailable;
    const image = try image_attachments.loadUserImageAttachmentWithPolicy(alloc, active.workspace_root, raw, try host.checkpointPolicy());
    defer types.freeImageAttachment(alloc, image);
    var source = try image_attachments.openVisionRegularFile(image.path);
    defer source.file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &source.file, image_attachments.max_image_bytes);
    defer alloc.free(bytes);
    const media_type = @import("../images/image_data.zig").detectMediaTypeFromBytes(bytes) orelse return error.UnsupportedImageType;
    if (!std.mem.eql(u8, media_type, image.media_type)) return error.ImageSnapshotMediaTypeMismatch;
    const ref = try blobs.importImage(image.media_type, std.fs.path.basename(image.path), bytes);
    _ = try store.attachImage(ref);
    try publishDraft(host, alloc);
    return .{ .text = try std.fmt.allocPrint(alloc, "attached image: {s}", .{std.fs.path.basename(image.path)}) };
}

fn clearImages(host: *SessionHost, alloc: Allocator, locale: i18n.Locale) !Outcome {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    const store = if (host.drafts) |*value| value else return error.SessionPersistenceUnavailable;
    var current = try store.snapshot(alloc);
    defer current.deinit();
    _ = try store.update(current.draft.revision, current.draft.text, &.{}, current.draft.skills, current.draft.skill_tokens, current.draft.skill_paths);
    try publishDraft(host, alloc);
    return .{ .text = @import("../i18n/messages/app_input.zig").text(locale, .images_cleared) };
}

fn settingService(host: *SessionHost, alloc: Allocator, presentation: settings.Presentation) settings.Service {
    return .{ .alloc = alloc, .workspace_root = host.state().?.workspace_root, .home_dir = host.runtime.cfg.home_override, .environment = host.environment.map(), .presentation = presentation, .permission_mode = host.chosen_permission_mode, .capabilities = .{ .ctx = host, .resolve_fn = resolveCapabilities } };
}

pub fn resolveCapabilitiesPublic(host: *SessionHost, alloc: Allocator, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
    return resolveCapabilities(host, alloc, model);
}

fn resolveCapabilities(raw: *anyopaque, _: Allocator, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
    const host: *SessionHost = @ptrCast(@alignCast(raw));
    const active = host.state() orelse return .{};
    const bundle = host.runtime.cfg.provider_set.select(active.provider);
    return host.runtime.capability_resolver.available(model, bundle.fallbackModelCapabilities(model));
}

fn toggleFast(host: *SessionHost, alloc: Allocator, locale: i18n.Locale) !Outcome {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    try requireIdle(host);
    const active = host.state().?;
    const enabled = !active.fast_mode;
    if (enabled and !(try resolveCapabilities(host, alloc, active.model)).supports_fast_mode) return .{ .text = messages.text(locale, .fast_unsupported) };
    try persistProfile(host, .{ .fast_mode = enabled });
    try commitFast(host, enabled);
    try publishConfig(host);
    return .{ .text = if (enabled) messages.text(locale, .on) else messages.text(locale, .off) };
}

fn commitFast(host: *SessionHost, enabled: bool) !void {
    const active = host.state() orelse return error.SessionNotFound;
    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    const writer = if (active.writable) |*value| value else return error.SessionPersistenceUnavailable;
    _ = try writer.appendEvent(host.alloc, .{ .preferences_changed = .{ .fast_mode = enabled } }, io_mod.milliTimestamp());
    active.fast_mode = enabled;
    host.runtime.fast_mode = enabled;
}

fn currentSetting(service: settings.Service, alloc: Allocator, locale: i18n.Locale, scope: settings.Scope, id: []const u8) ![]const u8 {
    const bytes = try service.get(scope, locale);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    for (parsed.value.object.get("rows").?.array.items) |row| {
        if (std.mem.eql(u8, row.object.get("id").?.string, id)) return alloc.dupe(u8, row.object.get("value").?.string);
    }
    return error.InvalidParams;
}

fn sound(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, args: []const u8) !Outcome {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    const service = settingService(host, alloc, .display);
    const current = try currentSetting(service, alloc, locale, .profile, "sound_level");
    const value = if (args.len == 0) (if (std.mem.eql(u8, current, "off")) "on" else "off") else args;
    if (!std.mem.eql(u8, value, "on") and !std.mem.eql(u8, value, "off") and !std.mem.eql(u8, value, "max")) return error.InvalidParams;
    _ = try service.set(.profile, locale, "sound_level", .{ .string = value });
    if (comptime !@import("../hosts/target.zig").is_wasm) {
        if (!host.runtime.cfg.minimal_kernel) try reloadConfiguration(host, alloc, "sound_level");
    }
    try publishConfig(host);
    return .{ .text = value };
}

fn settingsCommand(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, args: []const u8, presentation: settings.Presentation) !Outcome {
    var words = std.mem.tokenizeAny(u8, args, " \t");
    var id = words.next() orelse return .{ .open = .{ .surface = .settings } };
    const scope: settings.Scope = if (std.mem.eql(u8, id, "project")) blk: {
        id = words.next() orelse "";
        break :blk .project;
    } else .profile;
    if (std.mem.eql(u8, id, "context") and scope == .project) id = "project_context";
    var value = std.mem.trim(u8, words.rest(), " \t");
    if (comptime !@import("../hosts/target.zig").is_wasm) {
        if (scope == .profile and std.mem.eql(u8, id, "model") and value.len != 0 and !host.runtime.cfg.browser_terminal) return selectModel(host, alloc, locale, value, .settings, presentation);
    }
    if (scope == .profile and std.mem.eql(u8, id, "permission_mode") and value.len != 0) return selectPermissionMode(host, alloc, locale, value, presentation);
    const result, const text, const before, const after = write: {
        host.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer host.dispatch_mutex.unlock(io_mod.getIo());
        try requireIdle(host);
        const service = settingService(host, alloc, presentation);
        if (id.len == 0) return snapshot("settings", try service.get(scope, locale));
        if (value.len == 0) {
            const current = try currentSetting(service, alloc, locale, scope, id);
            if (std.mem.eql(u8, id, "animations")) {
                value = if (std.mem.eql(u8, current, "off")) "subtle" else if (std.mem.eql(u8, current, "subtle")) "full" else "off";
            } else if (std.mem.eql(u8, current, "on") or std.mem.eql(u8, current, "off")) {
                value = if (std.mem.eql(u8, current, "on")) "off" else "on";
            } else return snapshot("settings", try service.get(scope, locale));
        }
        const before = if (scope == .profile and settings.affectsProfile(id)) try service.profile() else null;
        const result = try service.set(scope, locale, id, .{ .string = value });
        try reloadConfiguration(host, alloc, id);
        try publishConfig(host);
        const text = try settingChangeText(alloc, locale, id, value);
        break :write .{ result, text, before, if (before != null) try service.profile() else null };
    };
    if (after) |profile| try settings.announceProfile(alloc, before, profile, host.daemon_event_ctx, host.daemon_event_fn);
    return .{ .snapshot = .{ .snapshot_type = "settings", .json = result, .text = text } };
}

/// Commit the profile change and let live sessions re-resolve their mode.
fn selectPermissionMode(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, value: []const u8, presentation: settings.Presentation) !Outcome {
    const result = blk: {
        host.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer host.dispatch_mutex.unlock(io_mod.getIo());
        try requireIdle(host);
        const result = try settingService(host, alloc, presentation).set(.profile, locale, "permission_mode", .{ .string = value });
        host.chosen_permission_mode = types.PermissionMode.parse(value);
        break :blk result;
    };
    // Registry propagation must not nest session dispatch leases.
    if (host.setting_changed_fn) |notify| {
        try notify(host.new_session_context.?, host, "permission_mode");
    } else try settingChanged(host, alloc, "permission_mode");
    return .{ .snapshot = .{ .snapshot_type = "settings", .json = result, .text = try settingChangeText(alloc, locale, "permission_mode", value) } };
}

/// The human line of a `/settings <id> <value>` change.
fn settingChangeText(alloc: Allocator, locale: i18n.Locale, id: []const u8, value: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    if (std.mem.eql(u8, id, "animations")) {
        try messages.format(&out.writer, locale, .animations_applied, .{value});
        return out.toOwnedSlice();
    }
    try out.writer.print("{s}: {s}", .{ id, value });
    return out.toOwnedSlice();
}

fn reloadConfiguration(host: *SessionHost, alloc: Allocator, changed: []const u8) !void {
    var detailed = try config.loadMergedSettingsDetailedFromHome(alloc, host.runtime.cfg.home_override orelse host.environment.map().get("HOME"), host.state().?.workspace_root);
    defer detailed.deinit(alloc);
    const saved = detailed.settings;
    const defaults: acp.ServerState = .{ .alloc = host.alloc, .cfg = host.runtime.cfg, .writer = host.runtime.writer };
    if (std.mem.eql(u8, changed, "sound_level") or std.mem.eql(u8, changed, "notification_turn_end") or std.mem.eql(u8, changed, "notification_attention_required") or std.mem.eql(u8, changed, "notification_max")) {
        const notifications = @import("engine/startup_config.zig").resolveNotificationPreferences(&saved);
        host.mutex.lockUncancelable(io_mod.getIo());
        host.runtime.notifications = notifications;
        host.mutex.unlock(io_mod.getIo());
    }
    // A settings write must not reset unrelated saved-session preferences.
    if (std.mem.eql(u8, changed, "reply_style")) {
        host.runtime.output_style = saved.reply_style orelse defaults.output_style;
        host.runtime.output_style_explicit = saved.reply_style != null;
    }
    inline for (.{ "effort", "language", "auto_compaction", "snapcompact_overflow", "tool_call_mode", "computer_use", "computer_virtual_desktop", "computer_native_tools", "code_language", "speculation", "file_snapshots", "update_check", "progress_tracker" }) |field| {
        if (std.mem.eql(u8, changed, field)) @field(host.runtime, field) = @field(saved, field) orelse @field(defaults, field);
    }
    if (std.mem.eql(u8, changed, "progress_tracker")) {
        host.runtime.side_services.setPlannerEnabled(host.runtime.progress_tracker);
    }
    if (std.mem.eql(u8, changed, "language")) {
        host.runtime.locale = i18n.resolve_environment(host.runtime.language, host.environment.map().get("LC_ALL"), host.environment.map().get("LC_MESSAGES"), host.environment.map().get("LANG"));
    }
    const active = host.state().?;
    if (std.mem.eql(u8, changed, "model")) {
        const provider = saved.provider orelse active.provider;
        if (config.defaultModel(&saved, provider)) |model| {
            if (provider.isSelected() and (!provider.eql(active.provider) or !std.mem.eql(u8, active.model, model))) {
                if (@import("../hosts/target.zig").is_wasm or host.runtime.cfg.browser_terminal) {
                    const value = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ provider.label(), model });
                    if (try setConfigLocked(host, alloc, "model", value)) |failure| {
                        try host.publish(.{ .type = "notice", .level = "error", .text = failure, .code = "model_change_failed" });
                        return error.SessionRuntimeRejected;
                    }
                } else acp.applyModelPreference(&host.runtime, provider, model) catch |err| {
                    const failure = if (err == error.ProviderCredentialUnavailable) credentials.missing_configured_credential_message else messages.text(host.runtime.locale, .host_error_internal);
                    try host.publish(.{ .type = "notice", .level = "error", .text = failure, .code = "model_change_failed" });
                    return err;
                };
                if (active.fast_mode) try commitFast(host, false);
            }
        }
    }
    if (std.mem.eql(u8, changed, "effort")) {
        const effort = saved.effort orelse .auto;
        if (!active.effort.eql(effort)) {
            if (try setConfigLocked(host, alloc, "effort", effort.label())) |failure| {
                try host.publish(.{ .type = "notice", .level = "error", .text = failure, .code = "effort_change_failed" });
                return error.SessionRuntimeRejected;
            }
        }
    }
    if (std.mem.eql(u8, changed, "fast_mode")) try commitFast(host, saved.fast_mode orelse false);
    if (std.mem.eql(u8, changed, "effort")) active.effort = host.runtime.effort;
    if (std.mem.eql(u8, changed, "review_model")) host.runtime.review_model.set(saved.review_model, host.runtime.cfg.provider_set);
    if (std.mem.eql(u8, changed, "computer_use") and host.runtime.computer_use and active.computer_runtime == null) _ = try acp.configureComputerRuntime(&host.runtime);
    if (std.mem.eql(u8, changed, "computer_virtual_desktop")) {
        if (active.computer_runtime) |runtime| runtime.setVirtualDesktop(host.runtime.computer_virtual_desktop);
    }
    if (std.mem.eql(u8, changed, "compaction")) host.runtime.compaction_strategy = saved.compaction orelse defaults.compaction_strategy;
    if (std.mem.eql(u8, changed, "compaction_trigger_k")) host.runtime.compaction_trigger_k = saved.compaction_trigger_k;
    if (std.mem.eql(u8, changed, "project_context")) host.runtime.context_enabled = saved.context orelse true;
    if (std.mem.eql(u8, changed, "max_agent_steps")) {
        host.runtime.agent_step_limit = saved.max_agent_steps orelse host.runtime.cfg.default_agent_step_limit;
        active.agent_step_limit = host.runtime.agent_step_limit;
    }
    if (std.mem.eql(u8, changed, "max_tool_result_bytes")) {
        host.runtime.max_tool_result_bytes = saved.max_tool_result_bytes orelse host.runtime.cfg.max_tool_result_bytes;
        active.max_tool_result_bytes = host.runtime.max_tool_result_bytes;
    }
}

fn publishConfig(host: *SessionHost) !void {
    try host.publishConfig();
}

/// Keep the CLI artifact and saved-path notice; clients receive its finalized
/// redacted, alias-normalized file bytes through a session-owned blob reference.
fn trace(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, client_sections: ?[]const u8) !Outcome {
    const trace_report = @import("../workspace/trace_report.zig");
    const active = host.state() orelse return error.SessionNotFound;
    var report = std.Io.Writer.Allocating.init(alloc);
    defer report.deinit();
    try report.writer.writeAll(messages.text(locale, .trace_header));
    try report.writer.writeAll(messages.text(locale, .trace_privacy));
    try report.writer.writeAll(messages.text(locale, .trace_summary));
    try report.writer.print("\nversion: {s}\nplatform: {s}/{s}\nsession: {s}\n", .{ build_options.version, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch), active.session_id });
    const status, const usage = blk: {
        host.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer host.dispatch_mutex.unlock(io_mod.getIo());
        const status_json = try (try statusSnapshot(host, alloc, locale)).renderJson(alloc);
        var usage_report_value = try usageReport(host, alloc, .days_30);
        defer usage_report_value.deinit(alloc);
        const usage_json = try (output.UsageSnapshot{ .locale = locale, .report = &usage_report_value }).renderJson(alloc);
        break :blk .{ status_json, usage_json };
    };
    try report.writer.print("\n## Status\n```json\n{s}\n```\n\n## Usage\n```json\n{s}\n```\n", .{ status, usage });
    const title_generation: @import("../session/session_title_generation.zig").LastResult = blk: {
        const title: ?[]const u8 = title: {
            host.mutex.lockUncancelable(io_mod.getIo());
            defer host.mutex.unlock(io_mod.getIo());
            break :title if (host.title_origin == .literal and host.title.len != 0) try alloc.dupe(u8, host.title) else null;
        };
        var state: trace_report.SessionTitle = .{ .setting = true, .title = title, .last = &active.title_generation_last };
        // A finishing turn holds the task mutex while it joins the bounded
        // task; report it as running instead of waiting for the join.
        if (!active.title_task_mutex.tryLock()) {
            state.running = .{ .model = "", .started_at_ms = 0 };
            try trace_report.writeSessionTitleSummary(locale, &report.writer, alloc, active.session_id, state);
            break :blk .{};
        }
        defer active.title_task_mutex.unlock(io_mod.getIo());
        if (active.title_task) |task| state.running = .{ .model = task.model, .started_at_ms = task.started_at_ms };
        try trace_report.writeSessionTitleSummary(locale, &report.writer, alloc, active.session_id, state);
        break :blk active.title_generation_last;
    };
    {
        host.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer host.dispatch_mutex.unlock(io_mod.getIo());
        active.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer active.session_write_mutex.unlock(io_mod.getIo());
        try trace_report.writeToolCallsSummary(locale, &report.writer, alloc, .{ .session_id = active.session_id }, active.session_rt.agent.history.items);
        try trace_report.writeRuntimeContextSummary(locale, &report.writer, alloc, host.environment.map(), active.mcp);
    }
    // Where main writes them: the terminal's Renderer State and Events.
    if (client_sections) |sections| try trace_report.writeClientSections(&report.writer, sections);
    try report.writer.writeAll("\n## Transcript Timeline\n");
    const transcript = blk: {
        host.mutex.lockUncancelable(io_mod.getIo());
        defer host.mutex.unlock(io_mod.getIo());
        var text = std.Io.Writer.Allocating.init(alloc);
        defer text.deinit();
        try text.writer.writeByte('[');
        var emitted = false;
        for (host.transcript.blocks.items) |block| {
            // Native search diagnostics are status-only in the summary above.
            // Their canonical transcript blocks retain private provider payloads.
            if (block.kind == .tool and std.mem.eql(u8, block.name orelse "", "web_search")) continue;
            if (emitted) try text.writer.writeByte(',');
            try std.json.Stringify.value(block, .{}, &text.writer);
            emitted = true;
        }
        try text.writer.writeByte(']');
        break :blk try text.toOwnedSlice();
    };
    try report.writer.writeAll(transcript);
    try trace_report.writeSessionDiagnostics(locale, &report.writer, alloc, .{ .session_id = active.session_id }, &title_generation);
    const masked = try text_utils.maskSecrets(alloc, report.written());
    const path = try trace_report.writeTraceReportFileAt(alloc, masked, host.environment.map().get("TMPDIR") orelse "/tmp", io_mod.milliTimestamp());
    const blobs = host.blobs orelse return error.SessionPersistenceUnavailable;
    const ref = try blobs.importFileForSession(active.session_id, "text/markdown", std.fs.path.basename(path), path);
    var notice = std.Io.Writer.Allocating.init(alloc);
    defer notice.deinit();
    try messages.format(&notice.writer, locale, .trace_saved, .{path});
    return .{ .snapshot = .{
        .snapshot_type = "trace",
        .json = try std.json.Stringify.valueAlloc(alloc, ref, .{}),
        .text = try notice.toOwnedSlice(),
    } };
}

test "host trace exports finalized private native-search-safe file bytes without session persistence" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try home.environ.put("TMPDIR", home.root);
    // Profile state readers reject a umask-created world-readable ~/.reirin.
    try home.tmp.dir.createDir(std.testing.io, ".reirin", io_mod.private_dir_permissions);
    try test_env.writeTempFile(&home.tmp, ".reirin/sessions/command-runtime-test/logs/telemetry.jsonl",
        \\{"type":"span","t":1004,"ms":1,"name":"execute_tool run_command","status":"error","attrs":{"reirin.tool.outcome":"runtime_failed","reirin.subagent_id":3,"gen_ai.tool.call.arguments":"AI_GATEWAY_API_KEY=abcdefghijklmnop zig build","gen_ai.tool.call.result":"PASSWORD=abcdefghijklmnop"}}
        \\{"type":"log","t":1005,"level":"error","scope":"context_compaction","event":"summary_transport_failed","body":"err=HttpError","attrs":{}}
        \\{"type":"log","t":1006,"level":"error","scope":"context_compaction","event":"transaction_failed","body":"stage=summary err=HttpError","attrs":{}}
        \\{"type":"log","t":1007,"level":"info","scope":"context_compaction","event":"provider_start","body":"source_tokens=2000","attrs":{}}
        \\{"type":"log","t":1008,"level":"info","scope":"context_compaction","event":"provider_completed","body":"summary_bytes=120","attrs":{}}
        \\{"type":"log","t":1009,"level":"info","scope":"context_compaction","event":"committed","body":"removed_turns=2","attrs":{}}
    );
    var previous_path_buffer: [telemetry.max_path_bytes]u8 = undefined;
    const previous_path = telemetry.logPathOverride(&previous_path_buffer);
    telemetry.setLogPath("");
    defer telemetry.setLogPath(previous_path);
    var blobs = queries.BlobStore.init(alloc);
    defer blobs.deinit();
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    host.blobs = &blobs;
    var calls = [_]types.ToolCall{.{ .id = "exa_search_0", .name = "exa_search", .arguments_json = "{\"query\":\"PROVIDER_ARGUMENT_SECRET\"}", .provenance = .provider_executed }};
    var results = [_]types.PersistedToolResult{.{ .tool_call_id = @constCast("exa_search_0"), .tool_name = @constCast("exa_search"), .status = .failure, .output = @constCast("PROVIDER_RESULT_SECRET"), .output_bytes = 22, .stored_output_bytes = 22, .provider_native = true }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("search") },
        .assistant = @constCast("fallback=parallel_search legacy=perplexity_search PASSWORD=abcdefghijklmnop"),
        .execution = .{ .tool_steps = &steps },
    } };
    const owned_turn = try types.dupeHistoryTurn(alloc, turn);
    host.state().?.session_rt.agent.history.append(alloc, owned_turn) catch |err| {
        types.freeHistoryTurn(alloc, owned_turn);
        return err;
    };
    try host.transcript.fromHistory(&.{turn});

    const locale: i18n.Locale = .ja;
    const response = try executeWithClientSections(.desktop, host, alloc, locale, "/trace", "\n## Recent Renderer Events\nkind=commit\x1b[2J\n", null);
    defer alloc.free(response);
    const TraceSnapshot = struct {
        kind: enum { snapshot },
        snapshot_type: enum { trace },
        snapshot: @import("drafts.zig").BlobRef,
        text: []const u8,
    };
    const parsed = try std.json.parseFromSlice(TraceSnapshot, alloc, response, .{});
    defer parsed.deinit();
    const ref = parsed.value.snapshot;
    try std.testing.expectEqualStrings("text/markdown", ref.mime_type);
    const name = ref.name orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(name, std.fs.path.basename(name));
    const path = try std.fs.path.join(alloc, &.{ home.root, name });
    defer alloc.free(path);
    var notice = std.Io.Writer.Allocating.init(alloc);
    defer notice.deinit();
    try messages.format(&notice.writer, locale, .trace_saved, .{path});
    try std.testing.expectEqualStrings(notice.written(), parsed.value.text);
    try std.testing.expect(std.mem.find(u8, path, "/reirin-trace-") != null);
    try std.testing.expect(std.mem.endsWith(u8, path, ".md"));
    const report = try test_env.readAbsoluteFile(alloc, path, 256 * 1024);
    defer alloc.free(report);
    var verified = try blobs.getVerified(alloc, ref.blob_id);
    defer verified.deinit(alloc);
    try std.testing.expectEqualStrings("text/markdown", verified.mime_type);
    try std.testing.expectEqual(@as(u64, report.len), ref.size);
    try std.testing.expectEqualSlices(u8, report, verified.bytes);
    try std.testing.expect(std.mem.find(u8, report, messages.text(locale, .trace_summary)) != null);
    try std.testing.expect(std.mem.find(u8, report, messages.text(locale, .trace_compaction)) != null);
    try std.testing.expect(std.mem.find(u8, report, messages.text(locale, .trace_problems)) != null);
    try std.testing.expect(std.mem.find(u8, report, "last=5 failed=2") != null);
    const client_at = std.mem.find(u8, report, "\n## Recent Renderer Events\nkind=commit\\u{1b}[2J\n") orelse return error.TestExpectedEqual;
    try std.testing.expect(client_at < std.mem.find(u8, report, "\n## Transcript Timeline\n").?);
    const telemetry_path = try std.fs.path.join(alloc, &.{ home.home, ".reirin/sessions/command-runtime-test/logs/telemetry.jsonl" });
    defer alloc.free(telemetry_path);
    try std.testing.expect(std.mem.find(u8, report, telemetry_path) != null);
    for ([_][]const u8{ "summary_transport_failed", "transaction_failed", "provider_start", "provider_completed", "committed" }) |event| {
        const marker = try std.fmt.allocPrint(alloc, "event={s}", .{event});
        defer alloc.free(marker);
        try std.testing.expect(std.mem.find(u8, report, marker) != null);
    }
    try std.testing.expect(std.mem.find(u8, report, "name=run_command outcome=runtime_failed duration=1ms source=subagent#3") != null);
    try std.testing.expect(std.mem.find(u8, report, "name=web_search status=err") != null);
    try std.testing.expect(std.mem.find(u8, report, "fallback=web_search legacy=web_search PASSWORD=[redacted]") != null);
    try std.testing.expect(std.mem.find(u8, report, "AI_GATEWAY_API_KEY=[redacted]") != null);
    for ([_][]const u8{ "exa_search", "parallel_search", "perplexity_search", "PROVIDER_ARGUMENT_SECRET", "PROVIDER_RESULT_SECRET", "abcdefghijklmnop" }) |private| {
        try std.testing.expect(std.mem.find(u8, report, private) == null);
    }
    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, path, .{});
    defer file.close(std.testing.io);
    const stat = try file.stat(std.testing.io);
    if (builtin.os.tag != .windows) try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
}

test "unsaved SessionHost destruction releases only its trace blobs after shutdown retains the owner identity" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try test_env.writeTempFile(&home.tmp, "unsaved-trace.md", "unsaved trace bytes");
    const path = try std.fs.path.join(alloc, &.{ home.home, "unsaved-trace.md" });
    defer alloc.free(path);
    var blobs = queries.BlobStore.init(alloc);
    defer blobs.deinit();
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    var host_alive = true;
    defer if (host_alive) host.deinit();
    host.blobs = &blobs;
    try std.testing.expect(host.state().?.writable == null);
    try std.testing.expect(host.state().?.wasm_state == null);
    const trace_blob = try blobs.importFileForSession(host.id(), "text/markdown", "unsaved-trace.md", path);
    const trace_id = try alloc.dupe(u8, trace_blob.blob_id);
    defer alloc.free(trace_id);
    const other = try blobs.importFileForSession("unrelated-session", "text/markdown", "other-trace.md", path);
    const other_id = try alloc.dupe(u8, other.blob_id);
    defer alloc.free(other_id);
    try host.shutdown();
    try std.testing.expect(host.state() == null);
    var before_destruction = try blobs.getVerified(alloc, trace_id);
    defer before_destruction.deinit(alloc);
    try std.testing.expectEqualStrings("unsaved trace bytes", before_destruction.bytes);
    host.deinit();
    host_alive = false;
    try std.testing.expectError(error.BlobNotFound, blobs.getVerified(alloc, trace_id));
    var unrelated = try blobs.getVerified(alloc, other_id);
    defer unrelated.deinit(alloc);
    try std.testing.expectEqualStrings("unsaved trace bytes", unrelated.bytes);
}

test "host usage commands retain planner attribution without changing measured totals" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    var scope = host.environment.bind();
    defer scope.deinit();
    try host.runtime.side_services.configure(alloc);
    const planner = &host.runtime.side_services.planner;
    planner.usage.finishInvocation(try planner.usage.reserveInvocation(.planner), 1, .unbilled);
    {
        var expected = try profileUsage(host, alloc, .days_30);
        defer expected.deinit(alloc);
        expected.history_turns = 0;
        expected.origins.set(.planner, host.runtime.side_services.planner.plannerUsage());
        const result = try execute(.desktop, host, alloc, .en, "/usage");
        defer alloc.free(result);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, result, .{});
        defer parsed.deinit();
        const text = try (output.UsageSnapshot{ .locale = .en, .report = &expected }).renderText(alloc);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(text, parsed.value.object.get("text").?.string);
        const report = parsed.value.object.get("snapshot").?;
        const origins = report.object.get("origins").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), origins.len);
        try std.testing.expectEqualStrings("planner", origins[0].object.get("origin").?.string);
        try std.testing.expect(origins[0].object.get("complete").?.bool);
        const totals = report.object.get("totals").?;
        if (expected.totals) |measured| {
            try std.testing.expectEqual(measured.input_tokens, @as(u64, @intCast(totals.object.get("input_tokens").?.integer)));
            try std.testing.expectEqual(measured.output_tokens, @as(u64, @intCast(totals.object.get("output_tokens").?.integer)));
        } else try std.testing.expect(totals == .null);
    }
}

test "host provider use matches /provider for the current and unknown providers" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    try std.testing.expectError(error.InvalidParams, useProvider(host, alloc, .en, " "));
    // Every id gets exactly what `/provider <id>` gets: the same outcome or the same error.
    for ([_][]const u8{ "anthropic", "not-a-provider!" }) |id| {
        const line = try std.fmt.allocPrint(alloc, "/provider {s}", .{id});
        defer alloc.free(line);
        const typed = useProvider(host, alloc, .en, id);
        defer if (typed) |bytes| alloc.free(bytes) else |_| {};
        const slash = execute(.desktop, host, alloc, .en, line);
        defer if (slash) |bytes| alloc.free(bytes) else |_| {};
        if (slash) |expected| {
            try std.testing.expectEqualStrings(expected, try typed);
        } else |err| try std.testing.expectError(err, typed);
    }
}

test "host command runtime executes client-local commands without session state" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "/copy", "/quit" }) |line| {
        const result = try execute(.desktop, null, alloc, .en, line);
        defer alloc.free(result);
        try std.testing.expectEqualStrings("{\"kind\":\"none\"}", result);
    }
    const version = try execute(.desktop, null, alloc, .en, "/version");
    defer alloc.free(version);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, version, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(build_options.version, parsed.value.object.get("text").?.string);
    try std.testing.expectError(error.SessionNotFound, execute(.desktop, null, alloc, .en, "/status"));
}

test "host command runtime preserves pure picker dispatch and known command parse errors" {
    const alloc = std.testing.allocator;
    const model = try execute(.desktop, null, alloc, .ja, "/model");
    defer alloc.free(model);
    try std.testing.expectEqualStrings("{\"kind\":\"open\",\"open\":\"model_picker\"}", model);
    try std.testing.expectError(error.InvalidParams, execute(.desktop, null, alloc, .en, "/fast on"));
    try std.testing.expectError(error.InvalidParams, execute(.desktop, null, alloc, .en, "/quit extra"));
}

test "host command runtime returns localized unknown commands without disturbing active work" {
    const alloc = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    const host = try testHost(alloc, &environment, "/workspace");
    defer alloc.destroy(host);
    defer host.deinit();
    host.running.store(true, .release);
    defer host.running.store(false, .release);
    const before = host.events.last_seq;
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        for ([_][]const u8{ "/continue", "/not-a-command argument" }) |line| {
            for ([_]?*SessionHost{ null, host }) |target| {
                const result = try execute(.desktop, target, alloc, locale, line);
                defer alloc.free(result);
                const parsed = try std.json.parseFromSlice(std.json.Value, alloc, result, .{});
                defer parsed.deinit();
                try std.testing.expectEqualStrings("text", parsed.value.object.get("kind").?.string);
                try std.testing.expectEqualStrings(messages.text(locale, .unknown_command), parsed.value.object.get("text").?.string);
                try std.testing.expectEqualStrings("error", parsed.value.object.get("level").?.string);
                try std.testing.expectEqual(@as(usize, 3), parsed.value.object.count());
                try std.testing.expect(host.running.load(.acquire));
                try std.testing.expect(!host.state().?.cancel_flag.load(.acquire));
                try std.testing.expectEqual(before, host.events.last_seq);
                try std.testing.expectEqual(@as(usize, 0), host.transcript.blocks.items.len);
                try std.testing.expectEqual(@as(usize, 0), host.state().?.session_rt.agent.history.items.len);
            }
        }
    }
}

test "host command runtime active status and permissions use unprefixed interactive bodies" {
    const alloc = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    const host = try testHost(alloc, &environment, "/workspace");
    defer alloc.destroy(host);
    defer host.deinit();
    host.running.store(true, .release);
    defer host.running.store(false, .release);
    const before = host.events.last_seq;
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        for ([_][]const u8{ "/permissions", "/status" }) |line| {
            const result = try execute(.desktop, host, alloc, locale, line);
            defer alloc.free(result);
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, result, .{});
            defer parsed.deinit();
            const text = parsed.value.object.get("text").?.string;
            try std.testing.expectEqualStrings("snapshot", parsed.value.object.get("kind").?.string);
            for ([_][]const u8{ "[permissions]", "[权限]", "[権限]", "[status]", "[状态]", "[状態]" }) |prefix| {
                try std.testing.expect(std.mem.find(u8, text, prefix) == null);
            }
            if (std.mem.eql(u8, line, "/permissions")) try std.testing.expect(std.mem.endsWith(u8, text, messages.text(locale, .permissions_usage)));
            if (locale == .en) {
                // Main's aligned label rows start on a fresh line below the notice label.
                try std.testing.expect(std.mem.startsWith(u8, text, "\n"));
                var rows = std.mem.splitScalar(u8, text[1..], '\n');
                const first = std.mem.trim(u8, rows.first(), " ");
                if (std.mem.eql(u8, line, "/permissions")) {
                    try std.testing.expect(std.mem.startsWith(u8, first, "Mode ") and std.mem.endsWith(u8, first, " ask"));
                } else {
                    try std.testing.expect(std.mem.startsWith(u8, first, "Model ") and std.mem.endsWith(u8, first, " private-model"));
                }
            }
            try std.testing.expect(host.running.load(.acquire));
            try std.testing.expect(!host.state().?.cancel_flag.load(.acquire));
            try std.testing.expectEqual(before, host.events.last_seq);
        }
    }
}

test "host crew command renders the canonical progress JSON as text" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    var scope = host.environment.bind();
    defer scope.deinit();
    try crew_runtime.initialize(host);
    for ([_]i18n.Locale{ .en, .ja }) |locale| {
        var facts: @import("../crew/collector.zig").Snapshot = .{};
        host.crew.snapshot(&facts);
        // Byte-identical to the CLI's `/crew --json` progress snapshot.
        const expected_json = try (output.CrewSnapshot{ .locale = locale, .workspace_root = home.root, .standing = &facts.standing }).renderProgressJson(alloc);
        defer alloc.free(expected_json);
        const result = try execute(.desktop, host, alloc, locale, "/crew --json");
        defer alloc.free(result);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, result, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("crew", parsed.value.object.get("snapshot_type").?.string);
        try std.testing.expectEqualStrings(expected_json, parsed.value.object.get("text").?.string);
        const value = parsed.value.object.get("snapshot").?;
        const actual_json = try std.json.Stringify.valueAlloc(alloc, value, .{});
        defer alloc.free(actual_json);
        try std.testing.expectEqualStrings(expected_json, actual_json);
        // Live picture fields stay in `_reirin/crew/get`.
        try std.testing.expect(value.object.get("employees") == null);
    }
    const open = try execute(.desktop, host, alloc, .en, "/crew");
    defer alloc.free(open);
    try std.testing.expectEqualStrings("{\"kind\":\"open\",\"open\":\"crew\"}", open);
    try std.testing.expectError(error.InvalidParams, execute(.desktop, host, alloc, .en, "/crew invalid"));
}

fn testHost(alloc: Allocator, environment: *const std.process.Environ.Map, workspace_root: []const u8) !*SessionHost {
    const context = @import("../../builtins/context.zig");
    const host = try alloc.create(SessionHost);
    errdefer alloc.destroy(host);
    host.* = .{
        .alloc = alloc,
        .runtime = acp.runtimeState(alloc, .{
            .default_model = "",
            .default_agent_step_limit = 8,
            .gateway_retry_count = 0,
            .gateway_chat_url = "http://127.0.0.1/unused",
            .gateway_models_path = "/v1/models",
            .provider_set = .{ .host_bundle = .{} },
            .prompt_policy = context.prompt_policy,
            .ignored_list_entries = &.{},
            .max_list_entries = 100,
            .max_read_file_bytes = 64 * 1024,
            .max_read_file_lines = 1000,
            .max_read_file_line_len = 4096,
            .max_command_output_bytes = 64 * 1024,
            .max_tool_result_bytes = 64 * 1024,
            .context_registry = .{ .default_provider = context.provider },
            .mode_registry = @import("../../builtins/modes.zig").registry,
        }, jsonrpc.Writer.init()),
        .environment = try @import("environment.zig").Environment.init(alloc, environment),
        .events = @import("event_log.zig").EventLog.init(alloc),
        .transcript = @import("transcript.zig").TranscriptModel.init(alloc),
        .interactions = @import("interactions.zig").Broker.init(alloc, "command-runtime-test"),
    };
    errdefer host.deinit();
    host.runtime.workspace_root = try alloc.dupe(u8, workspace_root);
    const id = try alloc.dupe(u8, "command-runtime-test");
    errdefer alloc.free(id);
    const model = try alloc.dupe(u8, "private-model");
    host.runtime.active_session = .{
        .session_id = id,
        .model = model,
        .mode = "ask",
        .workspace_root = host.runtime.workspace_root,
        .api_key = "",
        .agent_step_limit = 8,
        .max_tool_result_bytes = 64 * 1024,
        .fast_mode = false,
        .effort = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{},
        .cancel_flag = .init(false),
        .pending_prompt_id = null,
    };
    return host;
}

test "host command runtime image commands persist shared drafts without losing text or skills" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var blobs = queries.BlobStore.init(alloc);
    defer blobs.deinit();
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    host.blobs = &blobs;
    host.drafts = try @import("drafts.zig").Store.open(alloc, home.root);
    const store = &host.drafts.?;
    _ = try store.update(0, "retain this draft", &.{}, &.{"review"}, null, null);
    try home.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/example.png", .data = "\x89PNG\r\n\x1a\nrest" });

    const attached = try execute(.desktop, host, alloc, .en, "/image example.png");
    defer alloc.free(attached);
    {
        var current = try store.snapshot(alloc);
        defer current.deinit();
        try std.testing.expectEqualStrings("retain this draft", current.draft.text);
        try std.testing.expectEqualStrings("review", current.draft.skills[0]);
        try std.testing.expectEqual(@as(usize, 1), current.draft.attachments.len);
        var borrowed = try blobs.borrow(current.draft.attachments[0].blob_id);
        defer borrowed.deinit();
        const image = borrowed.ref;
        try std.testing.expectEqualStrings("image/png", image.mime_type);
        try std.testing.expectEqualStrings("example.png", image.name.?);
    }
    const cleared = try execute(.desktop, host, alloc, .en, "/image clear");
    defer alloc.free(cleared);
    var current = try store.snapshot(alloc);
    defer current.deinit();
    try std.testing.expectEqual(@as(usize, 0), current.draft.attachments.len);
    try std.testing.expectEqualStrings("retain this draft", current.draft.text);
    try std.testing.expectEqualStrings("review", current.draft.skills[0]);
    try std.testing.expectEqual(@as(u64, 3), current.draft.revision);
}

test "host command runtime settings writes preserve unrelated live session preferences" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    host.state().?.fast_mode = true;
    const result = try execute(.desktop, host, alloc, .en, "/settings animations off");
    defer alloc.free(result);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, result, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("settings", parsed.value.object.get("snapshot_type").?.string);
    // Main's `/settings animations` notice (session_commands.zig animations_applied).
    try std.testing.expectEqualStrings("animations: off", parsed.value.object.get("text").?.string);
    try std.testing.expect(host.state().?.fast_mode);
    var saved = try config.loadMergedSettingsFromHome(alloc, home.home, home.root);
    defer saved.deinit(alloc);
    try std.testing.expectEqual(config.motion_level.MotionLevel.off, saved.animations.?);
    const sound_result = try execute(.desktop, host, alloc, .en, "/sound off");
    defer alloc.free(sound_result);
    var updated = try config.loadMergedSettingsFromHome(alloc, home.home, home.root);
    defer updated.deinit(alloc);
    try std.testing.expectEqual(false, updated.notification_turn_end.?);
}

test "host sound command preserves toggle and off/on/max grammar through persisted settings" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try @import("../shared/test_env.zig").writeTempFile(&home.tmp, ".reirin/settings.json",
        \\{"language":"ja","animations":"off","future":{"keep":true},"notifications":{"turn_end":false,"attention_required":false,"max":false,"future":7}}
    );
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    host.state().?.fast_mode = true;
    host.runtime.fast_mode = true;

    for ([_]struct { line: []const u8, level: []const u8 }{
        .{ .line = "/sound  \t", .level = "on" },
        .{ .line = "/sound", .level = "off" },
        .{ .line = "/sound on", .level = "on" },
        .{ .line = "/sound off", .level = "off" },
        .{ .line = "/sound max", .level = "max" },
        .{ .line = "/sound  \t", .level = "off" },
        .{ .line = "/sound", .level = "on" },
    }) |case| {
        const result = try execute(.desktop, host, alloc, .en, case.line);
        defer alloc.free(result);
        const outcome = try std.json.parseFromSlice(std.json.Value, alloc, result, .{});
        defer outcome.deinit();
        try std.testing.expectEqualStrings("text", outcome.value.object.get("kind").?.string);
        try std.testing.expectEqualStrings(case.level, outcome.value.object.get("text").?.string);

        var saved = try config.loadMergedSettingsFromHome(alloc, home.home, home.root);
        defer saved.deinit(alloc);
        const enabled = !std.mem.eql(u8, case.level, "off");
        try std.testing.expectEqual(enabled, saved.notification_turn_end.?);
        try std.testing.expectEqual(enabled, saved.notification_attention_required.?);
        try std.testing.expectEqual(std.mem.eql(u8, case.level, "max"), saved.notification_max.?);
        try std.testing.expectEqualStrings("ja", saved.language.?.id());
        try std.testing.expectEqual(config.motion_level.MotionLevel.off, saved.animations.?);
        try std.testing.expect(host.state().?.fast_mode);
        try std.testing.expect(host.runtime.fast_mode);
        try std.testing.expectEqualStrings("private-model", host.state().?.model);

        const bytes = try home.tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(65536));
        defer alloc.free(bytes);
        const stored = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer stored.deinit();
        try std.testing.expect(stored.value.object.get("future").?.object.get("keep").?.bool);
        try std.testing.expectEqual(@as(i64, 7), stored.value.object.get("notifications").?.object.get("future").?.integer);
    }

    const before = try home.tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(65536));
    defer alloc.free(before);
    for ([_][]const u8{ "/sound turn-end", "/sound max extra" }) |line| {
        try std.testing.expectError(error.InvalidParams, execute(.desktop, host, alloc, .en, line));
        const after = try home.tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(65536));
        defer alloc.free(after);
        try std.testing.expectEqualStrings(before, after);
        try std.testing.expect(host.state().?.fast_mode);
        try std.testing.expect(host.runtime.fast_mode);
        try std.testing.expectEqualStrings("private-model", host.state().?.model);
    }
}

test "host command runtime status and usage use canonical snapshots" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    try host.state().?.session_rt.appendHistoryEntry(alloc, .{ .compacted_summary = .{ .summary = @constCast("prior context"), .removed_turn_count = 4, .compaction_count = 1 } });
    try host.state().?.session_rt.appendHistoryEntry(alloc, .{ .assistant = .{ .user = .{ .text = @constCast("request") }, .assistant = @constCast("reply") } });
    for ([_]i18n.Locale{ .en, .ja }) |locale| {
        for ([_][]const u8{ "/status", "/usage" }, [_][]const u8{ "status", "usage" }) |line, expected| {
            const result = try execute(.desktop, host, alloc, locale, line);
            defer alloc.free(result);
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, result, .{});
            defer parsed.deinit();
            try std.testing.expectEqualStrings(expected, parsed.value.object.get("snapshot_type").?.string);
            const value = parsed.value.object.get("snapshot").?;
            try std.testing.expectEqualStrings(expected, value.object.get("kind").?.string);
            if (std.mem.eql(u8, expected, "status")) {
                const active = host.state().?;
                const auth: auth_runtime.StatusSnapshot = .{
                    .provider = active.provider,
                    .active_source = active.credential_source,
                    .provider_configured = active.provider.isSelected(),
                };
                const canonical: output.StatusSnapshot = .{
                    .locale = locale,
                    .model = active.model,
                    .provider = active.provider,
                    .version = build_options.version,
                    .auth = auth,
                    .auth_help = auth.missingHelp(),
                    .permission_mode = .ask,
                    .workspace_root = home.root,
                    .history_turns = 2,
                    .session_permission_grants = 0,
                    .agent_step_limit = 8,
                };
                const text = try canonical.renderInteractiveBody(alloc);
                defer alloc.free(text);
                try std.testing.expectEqualStrings(text, parsed.value.object.get("text").?.string);
            } else {
                var report = try profileUsage(host, alloc, .days_30);
                defer report.deinit(alloc);
                report.history_turns = 1;
                try std.testing.expectEqual(@as(i64, 1), value.object.get("history_turns").?.integer);
                report.origins.set(.planner, host.runtime.side_services.planner.plannerUsage());
                const text = try (output.UsageSnapshot{ .locale = locale, .report = &report }).renderText(alloc);
                defer alloc.free(text);
                try std.testing.expectEqualStrings(text, parsed.value.object.get("text").?.string);
            }
        }
    }
}

test "host command runtime defers live settings until the captured prompt settles" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    const result = try settingService(host, alloc, .display).set(.profile, .en, "language", .{ .string = "ja" });
    defer alloc.free(result);
    host.running.store(true, .release);
    try settingChanged(host, alloc, "language");
    try std.testing.expectEqual(i18n.Language.auto, host.runtime.language);
    try std.testing.expect(host.pending_settings[@intFromEnum(settings_catalog.SettingId.language)]);
    host.running.store(false, .release);
    try settingChanged(host, alloc, "language");
    try std.testing.expectEqual(i18n.Language.ja, host.runtime.language);
    try std.testing.expectEqual(i18n.Locale.ja, host.runtime.locale);
    try std.testing.expect(!host.pending_settings[@intFromEnum(settings_catalog.SettingId.language)]);
}

test "host settings commands publish booleans native modes numeric defaults and existing computer runtime independently" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const first = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(first);
    defer first.deinit();
    const second = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(second);
    defer second.deinit();
    inline for (.{"computer_use"}) |id| {
        for ([_]bool{ true, false }) |enabled| {
            const line = try std.fmt.allocPrint(alloc, "/settings {s} {s}", .{ id, if (enabled) "on" else "off" });
            defer alloc.free(line);
            const result = try execute(.desktop, first, alloc, .en, line);
            defer alloc.free(result);
            try std.testing.expectEqual(enabled, @field(first.runtime, id));
            try std.testing.expect(!@field(second.runtime, id));
        }
    }
    const enabled = try execute(.desktop, first, alloc, .en, "/settings computer_use on");
    defer alloc.free(enabled);
    // An already-created controller must observe live preference changes too.
    if (first.state().?.computer_runtime == null) {
        const runtime = try alloc.create(@import("../computer/runtime.zig").Runtime);
        runtime.* = .init(alloc, .{});
        first.state().?.computer_runtime = runtime;
    }
    for ([_][]const u8{ "on", "off" }) |mode| {
        const line = try std.fmt.allocPrint(alloc, "/settings computer_native_tools {s}", .{mode});
        defer alloc.free(line);
        const result = try execute(.desktop, first, alloc, .en, line);
        defer alloc.free(result);
        try std.testing.expectEqualStrings(mode, first.runtime.computer_native_tools.id());
        try std.testing.expectEqual(config.computer_native_tools.ComputerNativeTools.off, second.runtime.computer_native_tools);
    }
    for ([_]bool{ true, false }) |value| {
        const result = try execute(.desktop, first, alloc, .en, if (value) "/settings computer_virtual_desktop on" else "/settings computer_virtual_desktop off");
        defer alloc.free(result);
        try std.testing.expectEqual(value, first.runtime.computer_virtual_desktop);
        try std.testing.expectEqual(value, first.state().?.computer_runtime.?.options.virtual_desktop);
        try std.testing.expect(!second.runtime.computer_virtual_desktop);
    }
    const numeric = try execute(.desktop, first, alloc, .en, "/settings compaction_trigger_k 120");
    defer alloc.free(numeric);
    try std.testing.expectEqual(@as(?u32, 120), first.runtime.compaction_trigger_k);
    try std.testing.expect(second.runtime.compaction_trigger_k == null);
    try std.testing.expectError(error.InvalidParams, execute(.desktop, first, alloc, .en, "/settings compaction_trigger_k invalid"));
    try std.testing.expectEqual(@as(?u32, 120), first.runtime.compaction_trigger_k);
    const reset = try execute(.desktop, first, alloc, .en, "/settings compaction_trigger_k default");
    defer alloc.free(reset);
    try std.testing.expect(first.runtime.compaction_trigger_k == null);
    for ([_][]const u8{ "auto", "anthropic", "openai", "invalid" }) |mode| {
        const line = try std.fmt.allocPrint(alloc, "/settings computer_native_tools {s}", .{mode});
        defer alloc.free(line);
        try std.testing.expectError(error.InvalidParams, execute(.desktop, first, alloc, .en, line));
    }
    try std.testing.expectError(error.InvalidParams, execute(.desktop, first, alloc, .en, "/settings computer_virtual_desktop invalid"));
    try std.testing.expect(!first.runtime.computer_virtual_desktop);
    try std.testing.expect(!first.state().?.computer_runtime.?.options.virtual_desktop);
    first.state().?.permission_mode = .auto;
    first.runtime.context_enabled = false;
    try std.testing.expectEqual(types.PermissionMode.ask, second.state().?.permission_mode);
    try std.testing.expect(second.runtime.context_enabled);
    try std.testing.expect(&first.state().?.session_rt != &second.state().?.session_rt);
}

test "host project settings report typed failures before live publication and reload the merged winner" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    try @import("../shared/test_env.zig").writeTempFile(&home.tmp, "workspace/.reirin.json", "[]");
    try std.testing.expectError(error.InvalidProjectSettingsFormat, execute(.desktop, host, alloc, .en, "/settings project max_agent_steps 25"));
    try std.testing.expectEqual(@as(usize, 8), host.state().?.agent_step_limit);
    try @import("../shared/test_env.zig").writeTempFile(&home.tmp, "workspace/.reirin.json", "{}");
    try std.testing.expectError(error.InvalidParams, execute(.desktop, host, alloc, .en, "/settings project max_tool_result_bytes 1023"));
    try std.testing.expectEqual(@as(usize, 64 * 1024), host.state().?.max_tool_result_bytes);
    const unchanged = try home.tmp.dir.readFileAlloc(std.testing.io, "workspace/.reirin.json", alloc, .limited(65536));
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings("{}", unchanged);
    const profile = try std.fmt.allocPrint(alloc, "{{\"max_agent_steps\":11,\"workspaces\":{{\"{s}\":{{\"max_agent_steps\":13}}}}}}", .{home.root});
    defer alloc.free(profile);
    try @import("../shared/test_env.zig").writeTempFile(&home.tmp, ".reirin/settings.json", profile);
    const changed = try execute(.desktop, host, alloc, .en, "/settings project max_agent_steps 19");
    defer alloc.free(changed);
    try std.testing.expectEqual(@as(usize, 13), host.runtime.agent_step_limit);
    try std.testing.expectEqual(@as(usize, 13), host.state().?.agent_step_limit);
    const bytes = try home.tmp.dir.readFileAlloc(std.testing.io, "workspace/.reirin.json", alloc, .limited(65536));
    defer alloc.free(bytes);
    const saved = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer saved.deinit();
    try std.testing.expectEqual(@as(i64, 19), saved.value.object.get("max_agent_steps").?.integer);
}

test "host language and review selections persist before publication and keep captured turns and conversation independent" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    try host.environment.values.put("LANG", "ja_JP.UTF-8");
    const explicit = try execute(.desktop, host, alloc, .en, "/settings language zh");
    defer alloc.free(explicit);
    try std.testing.expectEqual(i18n.Language.zh, host.runtime.language);
    try std.testing.expectEqual(i18n.Locale.zh, host.runtime.locale);
    const automatic = try execute(.desktop, host, alloc, .en, "/settings language auto");
    defer alloc.free(automatic);
    try std.testing.expectEqual(i18n.Locale.ja, host.runtime.locale);
    const pending = try settingService(host, alloc, .display).set(.profile, .en, "language", .{ .string = "en" });
    defer alloc.free(pending);
    host.running.store(true, .release);
    try settingChanged(host, alloc, "language");
    try std.testing.expectEqual(i18n.Language.auto, host.runtime.language);
    try std.testing.expectEqual(i18n.Locale.ja, host.runtime.locale);
    host.running.store(false, .release);
    try poll(host);
    try std.testing.expectEqual(i18n.Language.en, host.runtime.language);
    try std.testing.expectEqual(i18n.Locale.en, host.runtime.locale);
    const review = try execute(.desktop, host, alloc, .en, "/settings review_model local/chosen-reviewer");
    defer alloc.free(review);
    try std.testing.expectEqualStrings("local/chosen-reviewer", host.runtime.review_model.value().?);
    try std.testing.expectEqualStrings("private-model", host.state().?.model);
    try std.testing.expectEqual(types.ReasoningEffort.auto, host.state().?.effort);
    try home.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "blocked-home", .data = "not a directory" });
    const blocked = try io_mod.dirRealpathAlloc(alloc, home.tmp.dir, "blocked-home");
    defer alloc.free(blocked);
    try host.environment.values.put("HOME", blocked);
    if (execute(.desktop, host, alloc, .en, "/settings review_model unsaved-reviewer")) |unexpected| {
        alloc.free(unexpected);
        return error.TestExpectedWriteFailure;
    } else |_| {}
    try std.testing.expectEqualStrings("local/chosen-reviewer", host.runtime.review_model.value().?);
    try std.testing.expectEqualStrings("private-model", host.state().?.model);
}
