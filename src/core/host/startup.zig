//! Native interactive admission. The session identity and draft exist before a
//! provider or key does; a selected model activates durable session storage.
//! Broker decisions never belong to an attached client.
const std = @import("std");
const engine = @import("engine/runtime.zig");
const interactions = @import("interactions.zig");
const localized = @import("../i18n/localized_text.zig");
const config = @import("../config/config_runtime.zig");
const model_provider = @import("../config/model_provider.zig");
const auth = @import("../auth/auth_runtime.zig");
const provider_keys = @import("../auth/provider_keys.zig");
const provider_add = @import("../app/provider_addition_runtime.zig");
const settings_store = @import("../config/settings_store.zig");
const test_config = @import("../config/test_config.zig");
const io_mod = @import("../shared/io.zig");
const test_tier = @import("test_tier");

pub const Admission = struct {
    pending: interactions.PendingInteraction = .{},
    step: enum { idle, actions, providers, key, wizard } = .idle,
    target: ?[]u8 = null,
    model: ?[]u8 = null,
    cancelled: bool = false,
    last_failure: ?anyerror = null,

    pub fn deinit(self: *Admission, alloc: std.mem.Allocator) void {
        self.pending.cancel();
        if (self.target) |value| alloc.free(value);
        if (self.model) |value| alloc.free(value);
        self.* = .{};
    }

    pub fn active(self: *const Admission) bool {
        return self.step != .idle;
    }

    pub fn ensure(self: *Admission, state: anytype) !bool {
        if (comptime @import("../hosts/target.zig").is_wasm) return true;
        if (!engine.supportsNativeAdmission(&state.host.runtime)) return true;
        if (state.host.runtime.model_requests_blocked) {
            // Submission admission retains this transcript notice's ID with the terminal reply.
            try state.host.notice(localized.text(.app_auth, "repair_settings"), "error", "auth");
            return false;
        }
        if (self.active()) return false;
        self.cancelled = false;
        const current = state.host.state() orelse return error.SessionNotFound;
        if (!current.provider.isSelected()) {
            // Suppress the App Interaction without admitting a model request.
            if (test_config.get().skip_onboarding orelse false) return error.NoProviderConfigured;
            try self.showProviders(state);
            return false;
        }
        if (current.model.len == 0) {
            try self.setTarget(state.alloc, current.provider.label());
            try self.admit(state);
            return !self.active() and current.model.len != 0;
        }
        const ready = engine.selectCredentialForProvider(&state.host.runtime, current.provider) catch |err| {
            if (err == error.OutOfMemory) return err;
            try self.reportFailure(state, current.provider, err);
            try self.setTarget(state.alloc, current.provider.label());
            try self.showActions(state);
            return false;
        };
        if (ready) {
            self.last_failure = null;
            return true;
        }
        // A selected provider's empty credential slot rejects this attempt
        // inline, just like app_auth_runtime; only a broker owns a continuation.
        self.last_failure = null;
        try state.writeDomainNotice(.{ .topic = "auth", .tone = .warning, .body = localized.text(.app_auth, "missing_configured_credential") }, true);
        return false;
    }

    pub fn beginSwitch(self: *Admission, state: anytype, provider: []const u8, requested_model: ?[]const u8) !void {
        if (comptime @import("../hosts/target.zig").is_wasm) return error.InvalidParams;
        if (self.active()) return error.InteractionPending;
        self.cancelled = false;
        self.last_failure = null;
        try refreshProviders(state);
        try self.setTarget(state.alloc, provider);
        if (requested_model) |model| self.model = try state.alloc.dupe(u8, model);
        try self.admit(state);
    }

    fn reportFailure(self: *Admission, state: anytype, provider: model_provider.ProviderId, err: anyerror) !void {
        if (self.last_failure) |previous| {
            if (previous == err) return;
        }
        const body = try preparationFailureText(state.alloc, provider, err);
        defer body.deinit(state.alloc);
        try state.writeDomainNotice(.{ .topic = "auth", .tone = .warning, .body = body }, true);
        self.last_failure = err;
    }

    /// Called under the same dispatch lock as command wizards and root admission.
    pub fn collect(self: *Admission, state: anytype) !void {
        if (comptime @import("../hosts/target.zig").is_wasm) return;
        if (self.step == .idle) return;
        if (self.step == .wizard) {
            if (provider_add.isActive(state)) return;
            if (!try self.refresh(state)) return;
            return self.showProviders(state);
        }
        var response = (self.pending.take(state.alloc) catch |err| switch (err) {
            error.Canceled, error.InteractionClosed => {
                self.step = .idle;
                self.cancelled = true;
                return;
            },
            else => return err,
        }) orelse return;
        defer response.deinit();
        const value = response.value.value.object;
        switch (self.step) {
            .actions, .providers => {
                const selected = value.get("selected").?.array.items[0].string;
                if (std.mem.eql(u8, selected, "cancel")) {
                    self.step = .idle;
                    self.cancelled = true;
                } else if (std.mem.eql(u8, selected, "switch")) {
                    if (!try self.refresh(state)) return;
                    try self.showProviders(state);
                } else if (std.mem.eql(u8, selected, "add")) {
                    self.step = .wizard;
                    try provider_add.Runtime(@TypeOf(state.*)).start(state);
                } else if (std.mem.eql(u8, selected, "key")) {
                    self.step = .key;
                    const prompt = localized.text(.app_auth, "startup_key");
                    try self.open(state, .secret, prompt, .{ .prompt = prompt, .field_label = prompt });
                } else {
                    if (std.mem.eql(u8, selected, "retry") and !try self.refresh(state)) return;
                    if (std.mem.startsWith(u8, selected, "provider:")) try self.setTarget(state.alloc, selected[9..]);
                    try self.admit(state);
                }
            },
            .key => {
                const key = value.get("secret").?.string;
                provider_keys.put(state.alloc, self.target orelse return error.InvalidProvider, key) catch {
                    try state.writeDomainNotice(.{ .topic = "auth", .tone = .@"error", .body = localized.text(.app_auth, "preparation_persistence") }, true);
                    return self.showActions(state);
                };
                try self.admit(state);
            },
            .idle, .wizard => unreachable,
        }
    }

    fn refresh(self: *Admission, state: anytype) !bool {
        refreshProviders(state) catch |err| {
            if (err == error.OutOfMemory) return err;
            try state.writeDomainNotice(.{ .topic = "auth", .tone = .warning, .body = localized.text(.app_auth, "repair_settings") }, true);
            if (self.target != null) try self.showActions(state) else try self.showProviders(state);
            return false;
        };
        return true;
    }

    fn setTarget(self: *Admission, alloc: std.mem.Allocator, id: []const u8) !void {
        const next = try alloc.dupe(u8, id);
        if (self.target) |old| alloc.free(old);
        if (self.model) |old| alloc.free(old);
        self.target = next;
        self.model = null;
    }

    fn admit(self: *Admission, state: anytype) !void {
        const id = self.target orelse return self.showProviders(state);
        const runtime = &state.host.runtime;
        const target = (model_provider.parse(id) orelse return error.InvalidProvider).bind(runtime.configured_providers) catch return self.showProviders(state);
        var prepared = (auth.prepareCredential(state.alloc, target) catch |err| {
            if (err == error.OutOfMemory) return err;
            try self.reportFailure(state, target, err);
            return self.showActions(state);
        }) orelse return self.showActions(state);
        defer prepared.deinit(state.alloc);
        const current = state.host.state() orelse return error.SessionNotFound;
        const requested_model: ?[]const u8 = self.model orelse if (current.provider.same_authority(target) and current.model.len != 0) current.model else null;
        if (try engine.switchActiveSessionProvider(runtime, state.alloc, current, target, requested_model, &prepared)) |failure| {
            try state.writeDomainNotice(.{ .topic = "provider", .tone = .warning, .body = .{ .literal = failure.message } }, true);
            return self.showActions(state);
        }
        self.last_failure = null;
        // The durable session is authoritative even if the profile write fails.
        const home = runtime.cfg.home_override orelse state.host.environment.map().get("HOME") orelse return error.HomeNotSet;
        var store = try settings_store.Store.initFromHome(state.alloc, home, .writable);
        defer store.deinit(state.alloc);
        _ = store.applyUserPatch(state.alloc, .{ .provider = target, .fast_mode = current.fast_mode }) catch {
            try state.writeDomainNotice(.{ .topic = "provider", .tone = .warning, .body = localized.text(.app_auth, "switch_not_saved") }, true);
            self.step = .idle;
            return state.host.publishConfig();
        };
        self.step = .idle;
        try state.host.publishConfig();
    }

    fn showActions(self: *Admission, state: anytype) !void {
        self.step = .actions;
        const prompt = localized.text(.app_auth, "startup_admission");
        const Option = struct { id: []const u8, label: localized.LocalizedText };
        const options = [_]Option{
            .{ .id = "key", .label = localized.text(.app_auth, "startup_key") },
            .{ .id = "retry", .label = localized.text(.app_auth, "startup_retry") },
            .{ .id = "switch", .label = localized.text(.app_auth, "startup_switch") },
            .{ .id = "login", .label = localized.text(.app_auth, "startup_login") },
            .{ .id = "cancel", .label = localized.text(.app_settings, "cancel") },
        };
        try self.open(state, .choice, prompt, .{ .prompt = prompt, .options = &options, .multi = false });
    }

    fn showProviders(self: *Admission, state: anytype) !void {
        self.step = .providers;
        var arena = std.heap.ArenaAllocator.init(state.alloc);
        defer arena.deinit();
        const alloc = arena.allocator();
        const Option = struct { id: []const u8, label: localized.LocalizedText };
        var options: std.ArrayList(Option) = .empty;
        for (state.host.runtime.configured_providers.definitions) |definition| try options.append(alloc, .{
            .id = try std.fmt.allocPrint(alloc, "provider:{s}", .{definition.id}),
            .label = .{ .literal = definition.id },
        });
        try options.append(alloc, .{ .id = "add", .label = localized.text(.app_auth, "startup_add") });
        try options.append(alloc, .{ .id = "login", .label = localized.text(.app_auth, "startup_login") });
        try options.append(alloc, .{ .id = "cancel", .label = localized.text(.app_settings, "cancel") });
        const prompt = localized.text(.app_auth, "startup_provider");
        try self.open(state, .choice, prompt, .{ .prompt = prompt, .options = options.items, .multi = false });
    }

    fn open(self: *Admission, state: anytype, kind: interactions.Kind, title: localized.LocalizedText, payload: anytype) !void {
        const json = try std.json.Stringify.valueAlloc(state.alloc, payload, .{ .emit_null_optional_fields = false });
        defer state.alloc.free(json);
        var parsed = try std.json.parseFromSlice(std.json.Value, state.alloc, json, .{});
        defer parsed.deinit();
        try self.pending.open(&state.host.interactions, .{ .kind = kind, .scope = .{ .app = .provider_credential }, .title = title, .payload = parsed.value });
    }
};

fn refreshProviders(state: anytype) !void {
    const runtime = &state.host.runtime;
    var detailed = try config.loadMergedSettingsDetailedFromHome(state.alloc, runtime.cfg.home_override orelse state.host.environment.map().get("HOME"), runtime.workspace_root);
    defer detailed.deinit(state.alloc);
    for (detailed.diagnostics) |diagnostic| {
        if (diagnostic.layer != .user) continue;
        switch (diagnostic.cause) {
            .malformed_settings, .settings_too_large, .durable_path_unsafe, .invalid_model_id => return error.InvalidProfileConfiguration,
            else => {},
        }
    }
    if (runtime.model_cache) |*cache| cache.resetForProviderChange();
    runtime.capability_resolver.deinit(state.alloc);
    runtime.capability_resolver = .{};
    runtime.configured_providers.deinit(state.alloc);
    runtime.configured_providers = detailed.settings.providers orelse .{};
    detailed.settings.providers = null;
    runtime.cfg.provider_set.definitions = runtime.configured_providers.definitions;
    runtime.cfg.provider_set.search_model = runtime.configured_providers.search_model;
    runtime.cfg.provider_set.vision_model = runtime.configured_providers.vision_model;
    runtime.progress_tracker = detailed.settings.progress_tracker orelse false;
    runtime.side_services.setPlannerEnabled(runtime.progress_tracker);
    try runtime.side_services.configure(state.alloc);
}

/// Product startup jobs use the canonical host owners; no client owns a worker,
/// file index, catalog resolver, MCP discovery task or usage publisher.
pub fn startJobs(host: *@import("session_host.zig").SessionHost) !void {
    if (comptime @import("../hosts/target.zig").is_wasm) return;
    if (host.runtime.cfg.minimal_kernel or host.runtime.cfg.cooperative) return;
    try warmModels(host);
    const current = host.state() orelse return error.SessionNotFound;
    const scope = host.runtime.workspace_access.scope(current.workspace_root);
    try host.file_completions.index.ensureScopeEpoch(host.alloc, scope, host.workspace_epoch);
    host.file_completions.requested_epoch = host.workspace_epoch;
    const assembly = @import("engine/startup_assembly.zig");
    // Fresh sessions only, as main: a resumed conversation keeps its history
    // last in Ctrl-O, so the assembly record never lands after its newest turn.
    const resumed = blk: {
        host.mutex.lockUncancelable(io_mod.getIo());
        defer host.mutex.unlock(io_mod.getIo());
        break :blk host.transcript.turn_number != 0;
    };
    var arena = std.heap.ArenaAllocator.init(host.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Main lists the advertisement order, not every registry entry: some
    // registered tools are never advertised.
    const names = @import("engine/tool_call_presentation.zig").activeToolSet(&host.runtime, host.runtime.orchestration).order;
    var servers: std.ArrayList(assembly.SessionAssemblyMcpServer) = .empty;
    if (resumed) {} else if (current.mcp) |mcp| {
        var health = try mcp.snapshotHealth(alloc, @intCast(@max(io_mod.milliTimestamp(), 0)));
        defer health.deinit(alloc);
        for (health.servers) |server| try servers.append(alloc, .{ .name = server.configured_name, .connection = server.connection, .tools = server.counts.tools });
        const body = try assembly.sessionAssemblyText(alloc, .{
            .provider = current.provider.label(),
            .model = current.model,
            .effort = current.effort.label(),
            .system_prompt_bytes = host.runtime.cfg.prompt_policy.system_prompt.len,
            .tool_names = names,
            .skill_count = host.runtime.skills.items.len,
            .mcp_servers = servers.items,
        });
        defer body.deinit(alloc);
        try host.noticeWithVisibility(body, "neutral", "session", .full_only);
    } else {
        const body = try assembly.sessionAssemblyText(alloc, .{
            .provider = current.provider.label(),
            .model = current.model,
            .effort = current.effort.label(),
            .system_prompt_bytes = host.runtime.cfg.prompt_policy.system_prompt.len,
            .tool_names = names,
            .skill_count = host.runtime.skills.items.len,
            .mcp_servers = &.{},
        });
        defer body.deinit(alloc);
        try host.noticeWithVisibility(body, "neutral", "session", .full_only);
    }
    const diagnostics = host.runtime.skills.diagnostics;
    if (diagnostics.len > 0) {
        const skill_runtime = @import("../skills/skill_runtime.zig");
        var canonical = std.Io.Writer.Allocating.init(alloc);
        defer canonical.deinit();
        try skill_runtime.writeDiagnosticSummary(alloc, &canonical.writer, diagnostics, .{ .session_id = current.session_id });
        _ = try current.session_rt.claimContextNotice(host.alloc, canonical.written());
        const details = try @import("../skills/skill_presentation.zig").discoverySummary(alloc, diagnostics, .{ .session_id = current.session_id });
        defer details.deinit(alloc);
        const suffix: localized.LocalizedText = if (diagnostics.len == 1) .{ .literal = "" } else localized.text(.app_commands, "plural_suffix");
        const lead = try localized.formatTuple(alloc, .app_runtime, "skill_discovery_issues", .{ diagnostics.len, suffix });
        defer lead.deinit(alloc);
        const summary = try localized.formatTuple(alloc, .app_runtime, "view_detail", .{lead});
        defer summary.deinit(alloc);
        try host.notice(summary, "info", "skills");
        try host.noticeWithVisibility(details, "info", "skills", .full_only);
    }
}

pub fn warmModels(host: *@import("session_host.zig").SessionHost) !void {
    if (comptime @import("../hosts/target.zig").is_wasm) return;
    if (host.runtime.cfg.minimal_kernel or host.runtime.cfg.cooperative) return;
    if (!host.runtime.cfg.interactive_admission) return;
    // Give a fresh local models.dev cache a brief window to settle before
    // hydrating cached provider catalogs so context windows and efforts appear
    // on the first listing.
    @import("../providers/models_dev.zig").awaitLoaded(50) catch {};
    const runtime = &host.runtime;
    const current = host.state() orelse return error.SessionNotFound;
    const cache_module = @import("engine/model_cache.zig");
    if (runtime.model_cache == null) runtime.model_cache = cache_module.Runtime.init(host.alloc, runtime.cfg.gateway_models_path);
    const cache = &runtime.model_cache.?;
    if (cache.providerInvalidated()) return;
    const set = runtime.cfg.provider_set;
    if (set.select(current.provider).model_catalog) |catalog| {
        const access = if (runtime.cfg.auth_mode == .host_managed) @as(@import("../auth/credentials.zig").CatalogAccess, .host_managed) else @import("../auth/credentials.zig").catalogAccessForCredential(current.credential_source, current.api_key);
        cache.startWarmup(catalog, access) catch |err| @import("../telemetry/telemetry.zig").log(.warn, "catalog", .{}, "optional_warmup_failed reason={s}", .{@errorName(err)});
    }
    var sources: [@import("../config/configured_provider.zig").max_providers]cache_module.PeerSource = undefined;
    var count: usize = 0;
    var active_label: []const u8 = "";
    for (set.definitions) |*definition| {
        if (std.mem.eql(u8, definition.id, current.provider.label())) {
            active_label = definition.id;
            continue;
        }
        const provider = (model_provider.parse(definition.id) orelse continue).bind(runtime.configured_providers) catch continue;
        const catalog = set.select(provider).model_catalog orelse continue;
        sources[count] = .{ .label = definition.id, .provider = catalog, .definition = definition };
        count += 1;
    }
    cache.startPeerWarmup(active_label, sources[0..count]) catch |err| @import("../telemetry/telemetry.zig").log(.warn, "catalog", .{}, "optional_peer_warmup_failed reason={s}", .{@errorName(err)});
}

pub fn pollJobs(host: *@import("session_host.zig").SessionHost) !void {
    if (comptime @import("../hosts/target.zig").is_wasm) return;
    if (host.runtime.model_cache) |*cache| {
        const invalidated = cache.providerInvalidated();
        _ = try cache.pollLoadTransition();
        if (invalidated and !cache.providerInvalidated()) try warmModels(host);
    }
}

/// Owned semantic guidance. Transport and storage errors never expose raw detail.
pub fn preparationFailureText(alloc: std.mem.Allocator, provider: model_provider.ProviderId, err: anyerror) !localized.LocalizedText {
    const failure = auth.classifyCredentialFailure(.configured, err);
    const body = localized.text(.app_auth, switch (failure.reason) {
        .invalid_credential => "missing_configured_credential",
        .invalid_storage => "preparation_storage",
        .temporary_unavailable => "preparation_temporary",
        .persistence_uncertain => "preparation_persistence",
        .authority_changed => "preparation_authority",
    });
    return localized.format(.app_auth, "provider_failure", &.{ .{ .string = provider.label() }, .{ .text = body } }).clone(alloc);
}

test "host startup credential preparation notice retains nested catalog reasons for every locale" {
    const alloc = std.testing.allocator;
    const body = try preparationFailureText(alloc, model_provider.ProviderId.named("provider-external"), error.ConnectionResetByPeer);
    defer body.deinit(alloc);
    try std.testing.expect(body == .catalog);
    try std.testing.expectEqual(localized.Catalog.app_auth, body.catalog.catalog);
    try std.testing.expectEqualStrings("provider_failure", body.catalog.id);
    try std.testing.expect(body.catalog.args[1] == .text);
    const messages = @import("../i18n/messages/app_auth.zig");
    inline for (.{ .en, .zh, .ja }) |locale| {
        const rendered = try body.render(alloc, locale);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.find(u8, rendered, "provider-external") != null);
        try std.testing.expect(std.mem.find(u8, rendered, messages.text(locale, .preparation_temporary)) != null);
        try std.testing.expect(std.mem.find(u8, rendered, "ConnectionResetByPeer") == null);
    }
}

const StartupFixture = struct {
    alloc: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    home: []u8,
    workspace: []u8,
    environment: std.process.Environ.Map,
    native_tools: bool = false,

    fn init(alloc: std.mem.Allocator, settings: ?[]const u8) !StartupFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        if (settings) |json| try @import("../shared/test_fixtures.zig").writeFixtureFile(tmp.dir, "home/.reirin/settings.json", json);
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        errdefer alloc.free(workspace);
        var environment: std.process.Environ.Map = .init(alloc);
        errdefer environment.deinit();
        try environment.put("HOME", home);
        try environment.put("PWD", workspace);
        return .{ .alloc = alloc, .tmp = tmp, .home = home, .workspace = workspace, .environment = environment };
    }

    fn deinit(self: *StartupFixture) void {
        self.environment.deinit();
        self.alloc.free(self.workspace);
        self.alloc.free(self.home);
        self.tmp.cleanup();
    }

    fn create(self: *StartupFixture) !*@import("session_host.zig").SessionHost {
        var cfg = @import("host.zig").defaultConfig();
        cfg.home_override = self.home;
        cfg.allow_acp_mcp = false;
        cfg.allow_native_tools = self.native_tools;
        return @import("session_host.zig").SessionHost.create(self.alloc, cfg, .{ .workspace_root = self.workspace, .environment = &self.environment });
    }

    fn sessionCount(self: *StartupFixture) !usize {
        var sessions = self.tmp.dir.openDir(io_mod.getIo(), "home/.reirin/sessions", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        defer sessions.close(io_mod.getIo());
        var iterator = sessions.iterate();
        var count: usize = 0;
        while (try iterator.next(io_mod.getIo())) |_| count += 1;
        return count;
    }
};

fn answerStartup(host: *@import("session_host.zig").SessionHost, answer: anytype) !void {
    const pending = try host.interactions.pendingJson(host.alloc);
    defer host.alloc.free(pending);
    var parsed = try std.json.parseFromSlice(std.json.Value, host.alloc, pending, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.array.items.len);
    const id = parsed.value.array.items[0].object.get("interaction_id").?.string;
    const json = try std.json.Stringify.valueAlloc(host.alloc, answer, .{});
    defer {
        std.crypto.secureZero(u8, json);
        host.alloc.free(json);
    }
    var response = try std.json.parseFromSlice(std.json.Value, host.alloc, json, .{});
    defer response.deinit();
    try host.interactions.respond(1, id, response.value);
    try @import("command_wizards.zig").poll(host);
}

test "host model-less startup cancellation keeps the draft without creating a session directory" {
    const alloc = std.testing.allocator;
    var fixture = try StartupFixture.init(alloc, null);
    defer fixture.deinit();
    const host = try fixture.create();
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    const session_id = try alloc.dupe(u8, host.id());
    defer alloc.free(session_id);
    const revision = try host.drafts.?.update(0, "keep the unconfigured draft", &.{}, &.{}, null, null);
    host.rememberSelection();
    try std.testing.expectEqual(@as(usize, 0), try fixture.sessionCount());
    try std.testing.expect(!try @import("admission.zig").prepareSubmission(host, revision, "prompt"));
    try answerStartup(host, .{ .selected = &.{"cancel"} });
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    try std.testing.expect(host.state().?.writable == null);
    try std.testing.expect(host.drafts.?.dir == null);
    try std.testing.expectEqualStrings(session_id, host.id());
    var draft = try host.drafts.?.snapshot(alloc);
    defer draft.deinit();
    try std.testing.expectEqual(revision, draft.draft.revision);
    try std.testing.expectEqualStrings("keep the unconfigured draft", draft.draft.text);
    try host.shutdown();
    try std.testing.expectEqual(@as(usize, 0), try fixture.sessionCount());
}

test "host startup skills discovery keeps concise summary inline and detailed diagnostics full only" {
    const alloc = std.testing.allocator;
    var fixture = try StartupFixture.init(alloc, null);
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "home/.agents/skills/malformed");
    try @import("../shared/test_fixtures.zig").writeFixtureFile(fixture.tmp.dir, "home/.agents/skills/malformed/SKILL.md", "---\nname: malformed\nname: duplicate\n---\n\nbody\n");
    const host = try fixture.create();
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    try std.testing.expectEqual(@as(usize, 1), host.runtime.skills.diagnostics.len);
    var skills_count: usize = 0;
    for (host.transcript.blocks.items) |block| {
        if (!std.mem.eql(u8, block.code orelse "", "skills")) continue;
        if (skills_count == 0) {
            try std.testing.expectEqual(@import("../shared/types.zig").NoticeVisibility.compact_and_full, block.visibility);
        } else {
            try std.testing.expectEqual(@import("../shared/types.zig").NoticeVisibility.full_only, block.visibility);
            const text = try block.text.?.render(alloc, .en);
            defer alloc.free(text);
            try std.testing.expect(std.mem.find(u8, text, "malformed") != null);
        }
        skills_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), skills_count);
    // The startup notice names the session's telemetry log under the host environment.
    var binding = host.environment.bind();
    defer binding.deinit();
    var canonical = std.Io.Writer.Allocating.init(alloc);
    defer canonical.deinit();
    try @import("../skills/skill_runtime.zig").writeDiagnosticSummary(alloc, &canonical.writer, host.runtime.skills.diagnostics, .{ .session_id = host.id() });
    try std.testing.expect(!try host.state().?.session_rt.claimContextNotice(alloc, canonical.written()));
}

test "host startup assembly retains full only visibility in events and localized snapshots without changing default notices" {
    const alloc = std.testing.allocator;
    var fixture = try StartupFixture.init(alloc, null);
    defer fixture.deinit();
    fixture.native_tools = true;
    const host = try fixture.create();
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    var assembly_count: usize = 0;
    for (host.transcript.blocks.items) |block| {
        if (!std.mem.eql(u8, block.code orelse "", "session")) continue;
        assembly_count += 1;
        try std.testing.expectEqual(@import("../shared/types.zig").NoticeVisibility.full_only, block.visibility);
        try std.testing.expectEqualStrings("neutral", block.level.?);
        try std.testing.expect(block.text != null);
        // Main's count and order: the advertised set, not every registry entry.
        const set = @import("engine/tool_call_presentation.zig").activeToolSet(&host.runtime, host.runtime.orchestration);
        try std.testing.expect(set.order.len < set.registry.tools.len);
        const text = try block.text.?.render(alloc, .en);
        defer alloc.free(text);
        const expected = try std.fmt.allocPrint(alloc, "{d}  {s}, ", .{ set.order.len, set.order[0] });
        defer alloc.free(expected);
        try std.testing.expect(std.mem.find(u8, text, expected) != null);
    }
    try std.testing.expectEqual(@as(usize, 1), assembly_count);
    var assembly_event_count: usize = 0;
    for (host.events.replay(0).events) |event| {
        const block = event.event.object.get("block") orelse continue;
        const code = block.object.get("code") orelse continue;
        if (!std.mem.eql(u8, code.string, "session")) continue;
        assembly_event_count += 1;
        try std.testing.expectEqualStrings("full_only", block.object.get("visibility").?.string);
    }
    try std.testing.expectEqual(@as(usize, 1), assembly_event_count);
    try host.notice(.{ .literal = "ordinary notice" }, "warning", "ordinary");
    try std.testing.expectEqual(@import("../shared/types.zig").NoticeVisibility.compact_and_full, host.transcript.blocks.items[host.transcript.blocks.items.len - 1].visibility);
    inline for (.{ .en, .zh, .ja }) |locale| {
        const snapshot = try host.snapshot(alloc, locale);
        defer alloc.free(snapshot);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, snapshot, .{});
        defer parsed.deinit();
        var found_assembly = false;
        var found_ordinary = false;
        for (parsed.value.object.get("blocks").?.array.items) |block| {
            const code = block.object.get("code") orelse continue;
            if (std.mem.eql(u8, code.string, "session")) {
                found_assembly = true;
                try std.testing.expectEqualStrings("full_only", block.object.get("visibility").?.string);
                try std.testing.expect(block.object.get("text").?.string.len > 0);
            } else if (std.mem.eql(u8, code.string, "ordinary")) {
                found_ordinary = true;
                try std.testing.expectEqualStrings("compact_and_full", block.object.get("visibility").?.string);
            }
        }
        try std.testing.expect(found_assembly and found_ordinary);
    }
}

test "host missing credential startup and submission retain localized auth notices without admission" {
    const alloc = std.testing.allocator;
    var fixture = try StartupFixture.init(alloc,
        \\{"providers":{"local":{"protocol":"openai-chat-completions","base_url":"http://127.0.0.1:1/v1","auth":{"type":"bearer"},"model_metadata":{"one":{}}}},"model":"local/one"}
    );
    defer fixture.deinit();
    const host = try fixture.create();
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    const wizard = @import("command_wizards.zig");
    try std.testing.expectEqualStrings("local", host.state().?.provider.label());
    try std.testing.expectEqualStrings("", host.state().?.api_key);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    try std.testing.expect(!wizard.active(host));
    const initial_notices = host.transcript.blocks.items.len;
    try std.testing.expect(initial_notices > 0);
    const initial = host.transcript.blocks.items[initial_notices - 1];
    try std.testing.expectEqualStrings("auth", initial.code.?);
    try std.testing.expect(initial.kind == .notice);
    const revision = try host.drafts.?.update(0, "keep this keyless draft", &.{}, &.{}, null, null);
    const before = host.events.last_seq;
    try std.testing.expect(!try @import("admission.zig").prepareSubmission(host, revision, "prompt"));
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    const admission = &host.command_wizards.?.startup_admission;
    try std.testing.expectEqual(.idle, admission.step);
    try std.testing.expect(admission.target == null);
    try std.testing.expect(admission.last_failure == null);
    try std.testing.expect(host.command_wizards.?.pending_auth_revision == null);
    try std.testing.expect(!wizard.active(host));
    try std.testing.expect(!host.running.load(.acquire));
    const events = host.events.replay(before).events;
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("block_added", events[0].event.object.get("type").?.string);
    const block = events[0].event.object.get("block").?;
    try std.testing.expectEqualStrings("notice", block.object.get("kind").?.string);
    try std.testing.expectEqualStrings("warning", block.object.get("level").?.string);
    try std.testing.expectEqualStrings("auth", block.object.get("code").?.string);
    try std.testing.expectEqual(initial_notices + 1, host.transcript.blocks.items.len);
    inline for (.{ .en, .zh, .ja }) |locale| {
        const json = try @import("encode.zig").event(alloc, host.id(), events[0], locale);
        defer alloc.free(json);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        const encoded_block = parsed.value.object.get("params").?.object.get("block").?;
        try std.testing.expectEqualStrings(@import("../i18n/messages/app_auth.zig").text(locale, .missing_configured_credential), encoded_block.object.get("text").?.string);
    }
    const after = host.events.last_seq;
    try wizard.poll(host);
    try std.testing.expectEqual(after, host.events.last_seq);
    try std.testing.expect(!try @import("admission.zig").prepareSubmission(host, revision, "prompt"));
    try std.testing.expectEqual(after + 1, host.events.last_seq);
    try std.testing.expect(!wizard.active(host));
    var draft = try host.drafts.?.snapshot(alloc);
    defer draft.deinit();
    try std.testing.expectEqual(revision, draft.draft.revision);
    try std.testing.expectEqualStrings("keep this keyless draft", draft.draft.text);
}

test "host auth rejection retains localized terminal failure through delivery retry without consuming input" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const host_mod = @import("host.zig");
    const admission = @import("admission.zig");
    const Capture = @import("connection_capture.zig").Capture;
    const PreparedSend = @import("../shared/prepared_send.zig").PreparedSend;
    const Boundary = struct {
        capture: Capture,
        reject_response: bool = true,

        fn send(raw: *anyopaque, line: []const u8) error{ Disconnected, OutOfMemory, WriteFailed }!void {
            var prepared = try prepare(raw, line);
            defer prepared.deinit();
            if (prepared == .disconnected) return error.Disconnected;
            prepared.commit();
        }

        fn prepare(raw: *anyopaque, line: []const u8) error{ Disconnected, OutOfMemory, WriteFailed }!PreparedSend {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.reject_response and std.mem.find(u8, line, "\"auth-rejection-submit\"") != null) {
                self.reject_response = false;
                return error.OutOfMemory;
            }
            return Capture.prepare(&self.capture, line);
        }

        fn sessionSend(raw: ?*anyopaque, line: []const u8) !void {
            try send(raw.?, line);
        }

        fn sessionPrepare(raw: ?*anyopaque, line: []const u8) !PreparedSend {
            return prepare(raw.?, line);
        }

        fn close(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            Capture.close(&self.capture);
        }
    };
    inline for (.{ false, true }) |blocked| {
        inline for (.{ "prompt", "background" }) |mode| {
            inline for (.{ .en, .zh, .ja }) |locale| {
                var fixture = try StartupFixture.init(alloc,
                    \\{"providers":{"local":{"protocol":"openai-chat-completions","base_url":"http://127.0.0.1:1/v1","auth":{"type":"bearer"},"model_metadata":{"one":{}}}},"model":"local/one"}
                );
                defer fixture.deinit();
                var cfg = host_mod.defaultConfig();
                cfg.home_override = fixture.home;
                cfg.allow_acp_mcp = false;
                cfg.allow_native_tools = false;
                var boundary: Boundary = .{ .capture = Capture.init(alloc) };
                defer boundary.capture.deinit();
                var observer: Boundary = .{ .capture = Capture.init(alloc), .reject_response = false };
                defer observer.capture.deinit();
                var registry = try @import("registry.zig").Registry.init(alloc, cfg);
                defer registry.deinit();
                const host = try registry.create(.{ .workspace_root = fixture.workspace, .environment = &fixture.environment });
                host.accept_maintenance.store(false, .release);
                host.runtime.model_requests_blocked = blocked;
                var connection: host_mod.Connection = .{ .id = 91, .info = .{ .kind = .tui, .reirin = true, .locale = @tagName(locale) }, .ctx = &boundary, .send_fn = Boundary.send, .prepare_fn = Boundary.prepare, .close_fn = Boundary.close };
                _ = try registry.attach(host.id(), .{ .id = connection.id, .ctx = &boundary, .send_fn = Boundary.sessionSend, .prepare_fn = Boundary.sessionPrepare, .locale = locale });
                _ = try registry.attach(host.id(), .{ .id = 92, .ctx = &observer, .send_fn = Boundary.sessionSend, .prepare_fn = Boundary.sessionPrepare, .locale = locale });
                const revision = try host.drafts.?.update(0, "keep rejected ordinary input", &.{}, &.{}, null, null);
                const before = host.transcript.blocks.items.len;
                const request = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = "auth-rejection-submit", .method = "_reirin/turn/submit", .params = .{ .session_id = host.id(), .draft_revision = revision, .mode = mode } }, .{});
                defer alloc.free(request);
                registry.message(&connection, request);
                try std.testing.expect(!boundary.reject_response);
                const retained = host.admission.?.request.?;
                try std.testing.expectEqualStrings("auth-rejection-submit", retained.request_id.?.string);
                try std.testing.expectEqual(if (blocked) error.ProviderSettingsBlocked else error.ProviderCredentialUnavailable, retained.failure.?);
                try std.testing.expect(!retained.waiting_auth);
                try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
                try std.testing.expectEqual(@as(usize, 0), host.backgrounds.roots.items.len);
                try std.testing.expect(!host.running.load(.acquire));
                try std.testing.expectEqual(before + 1, host.transcript.blocks.items.len);
                const notice = host.transcript.blocks.items[before];
                try std.testing.expectEqualStrings("auth", notice.code.?);
                try std.testing.expectEqualStrings(notice.block_id, retained.failure_notice_id.?);
                const expected = @import("../i18n/messages/app_auth.zig").text(locale, if (blocked) .repair_settings else .missing_configured_credential);
                const rendered = try notice.text.?.render(alloc, locale);
                defer alloc.free(rendered);
                try std.testing.expectEqualStrings(expected, rendered);
                try admission.poll(host);
                try std.testing.expect(host.admission.?.request == null);
                try admission.poll(host);
                try std.testing.expectEqual(before + 1, host.transcript.blocks.items.len);
                var responses: usize = 0;
                var notice_delivered = false;
                while (boundary.capture.queue.tryNext()) |frame| {
                    defer boundary.capture.queue.finish(frame);
                    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame.bytes, .{});
                    defer parsed.deinit();
                    const id = parsed.value.object.get("id") orelse {
                        const params = parsed.value.object.get("params") orelse continue;
                        const published = params.object.get("block") orelse continue;
                        if (std.mem.eql(u8, published.object.get("block_id").?.string, notice.block_id)) notice_delivered = true;
                        continue;
                    };
                    try std.testing.expect(notice_delivered);
                    try std.testing.expectEqualStrings("auth-rejection-submit", id.string);
                    responses += 1;
                    try std.testing.expect(!parsed.value.object.contains("result"));
                    const failure = parsed.value.object.get("error").?.object;
                    try std.testing.expectEqual(@as(i64, -32000), failure.get("code").?.integer);
                    try std.testing.expectEqualStrings(expected, failure.get("message").?.string);
                    try std.testing.expectEqualStrings(if (blocked) "provider_settings_blocked" else "provider_credential_unavailable", failure.get("data").?.object.get("code").?.string);
                    try std.testing.expectEqualStrings(notice.block_id, failure.get("data").?.object.get("notice_block_id").?.string);
                }
                try std.testing.expectEqual(@as(usize, 1), responses);
                var observed: usize = 0;
                while (observer.capture.queue.tryNext()) |frame| {
                    defer observer.capture.queue.finish(frame);
                    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame.bytes, .{});
                    defer parsed.deinit();
                    try std.testing.expect(!parsed.value.object.contains("id"));
                    const params = parsed.value.object.get("params") orelse continue;
                    const published = params.object.get("block") orelse continue;
                    if (!std.mem.eql(u8, published.object.get("block_id").?.string, notice.block_id)) continue;
                    observed += 1;
                    try std.testing.expectEqualStrings(expected, published.object.get("text").?.string);
                }
                try std.testing.expectEqual(@as(usize, 1), observed);
                var draft = try host.drafts.?.snapshot(alloc);
                defer draft.deinit();
                try std.testing.expectEqual(revision, draft.draft.revision);
                try std.testing.expectEqualStrings("keep rejected ordinary input", draft.draft.text);
                const persisted = try host.drafts.?.dir.?.dir.readFileAlloc(io_mod.getIo(), "draft.json", alloc, .unlimited);
                defer alloc.free(persisted);
                var saved = try std.json.parseFromSlice(@import("drafts.zig").Draft, alloc, persisted, .{});
                defer saved.deinit();
                try std.testing.expectEqual(revision, saved.value.revision);
                try std.testing.expectEqualStrings("keep rejected ordinary input", saved.value.text);
                if (!blocked and std.mem.eql(u8, mode, "prompt") and locale == .en) {
                    const previous_notice_id = try alloc.dupe(u8, notice.block_id);
                    defer alloc.free(previous_notice_id);
                    var current_revision = revision;
                    var expected_blocks = before + 1;
                    for (0..3) |attempt| {
                        if (attempt == 1) {
                            // A projection rebuild retires the old exact notice.
                            try host.transcript.fromHistory(&.{});
                            expected_blocks = 1;
                        } else if (attempt == 2) {
                            current_revision = try host.drafts.?.update(current_revision, "a different keyless request", &.{}, &.{}, null, null);
                            expected_blocks += 1;
                        }
                        const retry = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = "auth-rejection-submit", .method = "_reirin/turn/submit", .params = .{ .session_id = host.id(), .draft_revision = current_revision, .mode = mode } }, .{});
                        defer alloc.free(retry);
                        registry.message(&connection, retry);
                        try std.testing.expect(host.admission.?.request == null);
                        try std.testing.expectEqual(expected_blocks, host.transcript.blocks.items.len);
                        const canonical = host.transcript.blocks.items[expected_blocks - 1];
                        if (attempt == 0) try std.testing.expectEqualStrings(previous_notice_id, canonical.block_id);
                        var retry_responses: usize = 0;
                        while (boundary.capture.queue.tryNext()) |frame| {
                            defer boundary.capture.queue.finish(frame);
                            var response = try std.json.parseFromSlice(std.json.Value, alloc, frame.bytes, .{});
                            defer response.deinit();
                            if (!response.value.object.contains("id")) continue;
                            retry_responses += 1;
                            const failure = response.value.object.get("error").?.object;
                            try std.testing.expectEqualStrings("provider_credential_unavailable", failure.get("data").?.object.get("code").?.string);
                            try std.testing.expectEqualStrings(canonical.block_id, failure.get("data").?.object.get("notice_block_id").?.string);
                        }
                        try std.testing.expectEqual(@as(usize, 1), retry_responses);
                    }
                }
            }
        }
    }
}

test "host startup with a stored provider key admits submission without a question" {
    const alloc = std.testing.allocator;
    var fixture = try StartupFixture.init(alloc,
        \\{"providers":{"local":{"protocol":"openai-chat-completions","base_url":"http://127.0.0.1:1/v1","auth":{"type":"bearer"},"model_metadata":{"one":{}}}},"model":"local/one"}
    );
    defer fixture.deinit();
    {
        var scope = io_mod.bindEnvironment(&fixture.environment);
        defer scope.deinit();
        try provider_keys.put(alloc, "local", "stored-key");
    }
    const host = try fixture.create();
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    const wizard = @import("command_wizards.zig");
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    try std.testing.expect(!wizard.active(host));
    const revision = try host.drafts.?.update(0, "credential ready draft", &.{}, &.{}, null, null);
    try std.testing.expect(try @import("admission.zig").prepareSubmission(host, revision, "prompt"));
    try std.testing.expectEqualStrings("stored-key", host.state().?.api_key);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    try std.testing.expect(host.command_wizards.?.startup_admission.last_failure == null);
    try std.testing.expect(host.command_wizards.?.pending_auth_revision == null);
    var draft = try host.drafts.?.snapshot(alloc);
    defer draft.deinit();
    try std.testing.expectEqual(revision, draft.draft.revision);
    try std.testing.expectEqualStrings("credential ready draft", draft.draft.text);
}

test "host selected keyless draft requires explicit resubmission after storing a credential and rechecks removal" {
    const alloc = std.testing.allocator;
    var fixture = try StartupFixture.init(alloc,
        \\{"providers":{"local":{"protocol":"openai-chat-completions","base_url":"http://127.0.0.1:1/v1","auth":{"type":"bearer"},"model_metadata":{"one":{}}}},"model":"local/one"}
    );
    defer fixture.deinit();
    const host = try fixture.create();
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    const wizard = @import("command_wizards.zig");
    const revision = try host.drafts.?.update(0, "retry this keyless draft", &.{}, &.{}, null, null);
    try std.testing.expect(!try @import("admission.zig").prepareSubmission(host, revision, "prompt"));
    try std.testing.expect(!wizard.active(host));
    const before = host.events.last_seq;
    {
        // The key store accepts only a private credentials file.
        const file = try fixture.tmp.dir.createFile(io_mod.getIo(), "home/.reirin/credentials.json", .{ .permissions = io_mod.private_file_permissions });
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "{\"providers\":{\"local\":{\"api_key\":\"newly-stored-key\"}}}");
    }
    try wizard.poll(host);
    try std.testing.expectEqual(before, host.events.last_seq);
    try std.testing.expectEqualStrings("", host.state().?.api_key);
    try std.testing.expect(!host.running.load(.acquire));
    try std.testing.expect(try @import("admission.zig").prepareSubmission(host, revision, "prompt"));
    try std.testing.expectEqualStrings("newly-stored-key", host.state().?.api_key);
    try @import("../shared/test_fixtures.zig").writeFixtureFile(fixture.tmp.dir, "home/.reirin/credentials.json", "{\"providers\":{}}");
    try std.testing.expect(!try @import("admission.zig").prepareSubmission(host, revision, "prompt"));
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    try std.testing.expect(host.command_wizards.?.pending_auth_revision == null);
    try std.testing.expect(!wizard.active(host));
    var draft = try host.drafts.?.snapshot(alloc);
    defer draft.deinit();
    try std.testing.expectEqual(revision, draft.draft.revision);
    try std.testing.expectEqualStrings("retry this keyless draft", draft.draft.text);
}

test "host startup skips the provider picker without admitting an unconfigured draft" {
    const alloc = std.testing.allocator;
    var fixture = try StartupFixture.init(alloc, null);
    defer fixture.deinit();
    const host = try fixture.create();
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    const admission = @import("admission.zig");
    const revision = try host.drafts.?.update(0, "keep this draft", &.{}, &.{}, null, null);
    {
        test_config.setForTest(&.{ .skip_onboarding = true });
        defer test_config.restoreForTest();
        try std.testing.expectError(error.NoProviderConfigured, admission.prepareSubmission(host, revision, "prompt"));
        try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    }
    try std.testing.expect(!try admission.prepareSubmission(host, revision, "prompt"));
    try std.testing.expectEqual(@as(usize, 1), host.interactions.pendingCount());
}

test "host startup admits a new provider through broker forms without consuming the shared draft" {
    try test_tier.requireSlow();
    const durable_sync = io_mod.suppressDurableSyncForTest();
    defer durable_sync.restore();
    const alloc = std.testing.allocator;
    var fixture = try StartupFixture.init(alloc, null);
    defer fixture.deinit();
    test_config.setForTest(&.{ .disable_keychain = true });
    defer test_config.restoreForTest();
    const host = try fixture.create();
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    try std.testing.expect(host.runtime.initialized);
    try std.testing.expect(!host.state().?.provider.isSelected());
    const session_id = try alloc.dupe(u8, host.id());
    defer alloc.free(session_id);
    try std.testing.expect(host.state().?.store == null);
    try std.testing.expect(host.state().?.writable == null);
    try std.testing.expect(host.drafts.?.dir == null);
    try std.testing.expectEqual(@as(usize, 0), try fixture.sessionCount());
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    const revision = try host.drafts.?.update(0, "keep this draft", &.{}, &.{}, null, null);
    try std.testing.expect(!try @import("admission.zig").prepareSubmission(host, revision, "prompt"));
    try answerStartup(host, .{ .selected = &.{"add"} });
    try answerStartup(host, .{ .values = .{ .value = "local" }, .action = "next" });
    try answerStartup(host, .{ .selected = &.{"0"} });
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    var url_buffer: [64]u8 = undefined;
    const base_url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/v1", .{listener.socket.address.getPort()});
    try answerStartup(host, .{ .values = .{ .value = base_url }, .action = "next" });
    try answerStartup(host, .{ .selected = &.{"0"} });
    try answerStartup(host, .{ .values = .{ .value = "startup-secret" }, .action = "next" });
    const serve = @import("../shared/test_fixtures.zig").serveJsonOnce;
    var upstream = std.testing.io.async(serve, .{ &listener, "/v1/models", "{\"data\":[{\"id\":\"one\"}]}" });
    defer upstream.cancel(std.testing.io) catch {};
    try answerStartup(host, .{ .selected = &.{"0"} });
    try upstream.await(std.testing.io);
    // Saving a connection does not select its model or create a session.
    try std.testing.expect(host.state().?.writable == null);
    try std.testing.expectEqual(@as(usize, 0), try fixture.sessionCount());
    try answerStartup(host, .{ .selected = &.{"provider:local"} });
    try std.testing.expectEqualStrings("local", host.state().?.provider.label());
    try std.testing.expectEqualStrings("one", host.state().?.model);
    try std.testing.expectEqualStrings("startup-secret", host.state().?.api_key);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    try std.testing.expectEqualStrings(session_id, host.id());
    const writable = &host.state().?.writable.?;
    try std.testing.expectEqualStrings(session_id, writable.active_id);
    try std.testing.expectEqualStrings("local", writable.state.preferences.provider.label());
    try std.testing.expectEqualStrings("one", writable.state.preferences.model);
    try std.testing.expectEqual(@as(usize, 1), try fixture.sessionCount());
    const persisted_draft = try host.drafts.?.dir.?.dir.readFileAlloc(io_mod.getIo(), "draft.json", alloc, .unlimited);
    defer alloc.free(persisted_draft);
    var decoded_draft = try std.json.parseFromSlice(@import("drafts.zig").Draft, alloc, persisted_draft, .{});
    defer decoded_draft.deinit();
    try std.testing.expectEqual(revision, decoded_draft.value.revision);
    try std.testing.expectEqualStrings("keep this draft", decoded_draft.value.text);
    try std.testing.expect(host.backgrounds.binding.?.writable == writable);
    try std.testing.expect(host.backgrounds.store.?.canonical == writable);
    try std.testing.expect(host.transcript.capability == try writable.childCapability());
    try @import("../shared/test_fixtures.zig").writeFixtureFile(fixture.tmp.dir, "home/.reirin/settings.json",
        \\{"providers":{"local":{"protocol":"openai-chat-completions","base_url":"https://local.example.invalid/v1","auth":{"type":"bearer"},"model_metadata":{"one":{}}},"remote":{"protocol":"openai-chat-completions","base_url":"https://remote.example.invalid/v1","auth":{"type":"bearer"},"model_metadata":{"two":{}}}},"model":"local/one"}
    );
    const switched = try @import("command_runtime.zig").execute(.tui, host, alloc, .en, "/provider remote");
    defer alloc.free(switched);
    try std.testing.expectEqual(@as(usize, 1), host.interactions.pendingCount());
    try answerStartup(host, .{ .selected = &.{"key"} });
    try answerStartup(host, .{ .secret = "remote-secret" });
    try std.testing.expectEqualStrings("remote", host.state().?.provider.label());
    try std.testing.expectEqualStrings("two", host.state().?.model);
    try std.testing.expectEqualStrings("remote-secret", host.state().?.api_key);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    var draft = try host.drafts.?.snapshot(alloc);
    defer draft.deinit();
    try std.testing.expectEqual(revision, draft.draft.revision);
    try std.testing.expectEqualStrings("keep this draft", draft.draft.text);
    for (host.transcript.blocks.items) |block| if (block.text) |text| {
        const rendered = try text.render(alloc, .en);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.find(u8, rendered, "startup-secret") == null);
        try std.testing.expect(std.mem.find(u8, rendered, "remote-secret") == null);
    };
}

test "host startup credential failure is detail-free deduplicated and retryable through the broker" {
    const alloc = std.testing.allocator;
    var fixture = try StartupFixture.init(alloc,
        \\{"providers":{"local":{"protocol":"openai-chat-completions","base_url":"http://127.0.0.1:1/v1","auth":{"type":"bearer"},"model_metadata":{"one":{}}}},"model":"local/one"}
    );
    defer fixture.deinit();
    const host = try fixture.create();
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    {
        const file = try fixture.tmp.dir.createFile(io_mod.getIo(), "home/.reirin/credentials.json", .{ .permissions = io_mod.private_file_permissions });
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "{broken");
    }
    try std.testing.expectError(error.InvalidProviderKeyStore, @import("engine/startup_config.zig").loadSessionStartupState(alloc, .{ .workspace_root = fixture.workspace, .home_dir = fixture.home, .default_agent_step_limit = 12, .auth_mode = .local, .interactive = true, .environment = &fixture.environment }));
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    try std.testing.expect(!try @import("admission.zig").prepareSubmission(host, 0, "prompt"));
    try std.testing.expect(host.command_wizards.?.startup_admission.last_failure != null);
    const before = host.events.last_seq;
    try std.testing.expect(!try @import("admission.zig").prepareSubmission(host, 0, "prompt"));
    try std.testing.expectEqual(before, host.events.last_seq);
    try std.testing.expectEqual(@as(usize, 1), host.interactions.pendingCount());
    for (host.transcript.blocks.items) |block| if (block.text) |text| {
        const rendered = try text.render(alloc, .en);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.find(u8, rendered, "InvalidProviderKeyStore") == null);
    };
    const wizard = @import("command_wizards.zig");
    wizard.cancelSubmission(host);
    try wizard.startup(host);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    try std.testing.expect(!try @import("admission.zig").prepareSubmission(host, 0, "prompt"));
    try @import("../shared/test_fixtures.zig").writeFixtureFile(fixture.tmp.dir, "home/.reirin/credentials.json", "{\"providers\":{\"local\":{\"api_key\":\"repaired-key\"}}}");
    try answerStartup(host, .{ .selected = &.{"retry"} });
    try std.testing.expectEqualStrings("repaired-key", host.state().?.api_key);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    var draft = try host.drafts.?.snapshot(alloc);
    defer draft.deinit();
    try std.testing.expectEqual(@as(u64, 0), draft.draft.revision);
}

test "host startup preserves plain ACP initialize rejection without opening a session" {
    const alloc = std.testing.allocator;
    var fixture = try StartupFixture.init(alloc, null);
    defer fixture.deinit();
    const host_mod = @import("host.zig");
    var cfg = host_mod.defaultConfig();
    cfg.home_override = fixture.home;
    cfg.workspace_root_override = fixture.workspace;
    const service = try host_mod.Host.create(alloc, .{ .cfg = cfg });
    defer service.destroy();
    const Boundary = @import("connection_capture.zig").Capture;
    var boundary = Boundary.init(alloc);
    defer boundary.deinit();
    var connection: host_mod.Connection = .{ .id = 1, .info = .{ .kind = .acp, .locale = "en" }, .ctx = &boundary, .send_fn = Boundary.send, .prepare_fn = Boundary.prepare, .close_fn = Boundary.close };
    const json = try std.json.Stringify.valueAlloc(alloc, .{ .environment = .{ .HOME = fixture.home, .PWD = fixture.workspace } }, .{});
    defer alloc.free(json);
    var preamble = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer preamble.deinit();
    try service.configureConnection(&connection, preamble.value);
    try service.initializeConnection(&connection, "{\"protocolVersion\":1,\"clientCapabilities\":{}}");
    var rejection = (try service.validateAcpInitialize(&connection)) orelse return error.ExpectedStartupRejection;
    defer rejection.deinit(alloc);
    try std.testing.expectEqualStrings(@import("../auth/credentials.zig").missing_credential_message, rejection.rpc_error.message);
    try std.testing.expect(connection.initialize_params == null);
    try std.testing.expectEqual(@as(usize, 0), service.registry.sessions.count());
    connection.info.reirin = true;
    try service.initializeConnection(&connection, "{\"protocolVersion\":1,\"clientCapabilities\":{}}");
    try std.testing.expect((try service.validateAcpInitialize(&connection)) == null);
    service.disconnected(&connection);
}

// Fresh model-less creation stays memory-only (STANDARD.md, Desktop Client and
// Daemon Protocol); this covers a pristine unconfigured
// session that is already durable, such as one whose model selection was cleared.
test "host startup reopens a pristine unconfigured session with its durable draft" {
    const alloc = std.testing.allocator;
    var fixture = try StartupFixture.init(alloc, null);
    defer fixture.deinit();
    const session_store = @import("../session/session_store.zig");
    var store = try session_store.Store.initFromHome(alloc, fixture.home, fixture.workspace);
    defer store.deinit(alloc);
    const id = try session_store.generateSessionId(alloc);
    defer alloc.free(id);
    {
        var writable = try store.startWritableSession(alloc, .{
            .id = id,
            .origin_workspace_root = fixture.workspace,
            .workspace_root = fixture.workspace,
            .created_at_ms = 1,
            .updated_at_ms = 1,
            .conversation_language = .literal("en"),
            .preferences = .{ .model = &.{}, .effort = .auto, .fast_mode = false },
            .history = &.{},
            .total_input_tokens = 0,
            .total_output_tokens = 0,
        });
        defer writable.deinit(alloc);
        const dir = try session_store.sessionDirPath(alloc, store.sessions_dir, id);
        defer alloc.free(dir);
        var drafts = try @import("drafts.zig").Store.open(alloc, dir);
        defer drafts.deinit();
        _ = try drafts.update(0, "still unconfigured", &.{}, &.{}, null, null);
    }
    var cfg = @import("host.zig").defaultConfig();
    cfg.home_override = fixture.home;
    cfg.allow_acp_mcp = false;
    cfg.allow_native_tools = false;
    const reopened = try @import("session_host.zig").SessionHost.load(alloc, cfg, .{ .session_id = id, .workspace_root = fixture.workspace, .environment = &fixture.environment });
    defer {
        reopened.deinit();
        alloc.destroy(reopened);
    }
    try std.testing.expect(!reopened.state().?.provider.isSelected());
    try std.testing.expectEqualStrings("", reopened.state().?.model);
    var draft = try reopened.drafts.?.snapshot(alloc);
    defer draft.deinit();
    try std.testing.expectEqualStrings("still unconfigured", draft.draft.text);
    try std.testing.expectEqual(@as(usize, 0), reopened.interactions.pendingCount());
    try std.testing.expect(!try @import("admission.zig").prepareSubmission(reopened, draft.draft.revision, "prompt"));
    try std.testing.expectEqual(@as(usize, 1), reopened.interactions.pendingCount());
}

test "host config publishes independent notification gates rather than the sound label" {
    const alloc = std.testing.allocator;
    var fixture = try StartupFixture.init(alloc, "{\"notifications\":{\"turn_end\":false,\"attention_required\":true,\"max\":true}}");
    defer fixture.deinit();
    const host = try fixture.create();
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    const snapshot = try host.snapshot(alloc, .en);
    defer alloc.free(snapshot);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, snapshot, .{});
    defer parsed.deinit();
    const initial = parsed.value.object.get("config").?.object.get("notifications").?.object;
    try std.testing.expect(!initial.get("turn_end").?.bool);
    try std.testing.expect(initial.get("attention_required").?.bool);
    try std.testing.expect(initial.get("max").?.bool);
    const Capture = struct {
        alloc: std.mem.Allocator,
        config: ?[]u8 = null,
        prepared_count: usize = 0,

        const Prepared = struct { config: ?[]u8 = null };

        fn send(raw: ?*anyopaque, line: []const u8) !void {
            var prepared = try prepare(raw, line);
            prepared.commit();
        }

        fn prepare(raw: ?*anyopaque, line: []const u8) !@import("../shared/prepared_send.zig").PreparedSend {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var value = try std.json.parseFromSlice(std.json.Value, self.alloc, line, .{});
            defer value.deinit();
            const prepared = try self.alloc.create(Prepared);
            errdefer self.alloc.destroy(prepared);
            prepared.* = .{};
            if (value.value.object.get("params")) |params| {
                if (params.object.get("type")) |kind| {
                    if (kind == .string and std.mem.eql(u8, kind.string, "config")) prepared.config = try self.alloc.dupe(u8, line);
                }
            }
            self.prepared_count += 1;
            return .{ .frame = .{ .ctx = self, .token = prepared, .commit_fn = commit, .discard_fn = discard } };
        }

        fn commit(raw: *anyopaque, token: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const prepared: *Prepared = @ptrCast(@alignCast(token));
            if (prepared.config) |owned| {
                if (self.config) |previous| self.alloc.free(previous);
                self.config = owned;
            }
            self.prepared_count -= 1;
            self.alloc.destroy(prepared);
        }

        fn discard(raw: *anyopaque, token: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const prepared: *Prepared = @ptrCast(@alignCast(token));
            if (prepared.config) |owned| self.alloc.free(owned);
            self.prepared_count -= 1;
            self.alloc.destroy(prepared);
        }
    };
    var capture: Capture = .{ .alloc = alloc };
    defer {
        std.debug.assert(capture.prepared_count == 0);
        if (capture.config) |json| alloc.free(json);
    }
    try host.attach(.{ .id = 1, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .locale = .en });
    defer _ = host.detach(1);
    const changed = try @import("command_runtime.zig").execute(.desktop, host, alloc, .en, "/sound off");
    defer alloc.free(changed);
    var event = try std.json.parseFromSlice(std.json.Value, alloc, capture.config orelse return error.ExpectedConfigEvent, .{});
    defer event.deinit();
    const notifications = event.value.object.get("params").?.object.get("config").?.object.get("notifications").?.object;
    inline for (.{ "turn_end", "attention_required", "max" }) |field| try std.testing.expect(!notifications.get(field).?.bool);
}
