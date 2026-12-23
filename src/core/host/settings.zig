//! Protocol settings are a projection of the shared catalog and the existing
//! profile/project stores. Reads never change process environment or UI state.
const std = @import("std");
const builtin = @import("builtin");
const catalog = @import("../config/settings_catalog.zig");
const config = @import("../config/config_runtime.zig");
const configured_provider = @import("../config/configured_provider.zig");
const model_provider = @import("../config/model_provider.zig");
const settings_store = @import("../config/settings_store.zig");
const project_settings = @import("../config/project_settings.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const configured_http = @import("../../providers/configured_http.zig");
const provider_keys = @import("../auth/provider_keys.zig");
const credentials = @import("../auth/credentials.zig");
const provider_addition = @import("../config/provider_addition.zig");
const provider_wizard = @import("../app/provider_addition_runtime.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");
const i18n = @import("../i18n/i18n.zig");
const localized_text = @import("../i18n/localized_text.zig");
const agent_steps = @import("../config/agent_steps.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const telemetry_mod = @import("../telemetry/telemetry.zig");
const messages = @import("../i18n/messages/app_commands.zig");
const host_target = @import("../hosts/target.zig");
const theme = @import("../shared/theme.zig");
const Allocator = std.mem.Allocator;

/// Presentation preferences announced by the daemon `profile_changed` event.
/// `theme_hint` distinguishes pinned builtins, a named theme, and Auto.
pub const Profile = struct {
    language: i18n.Language,
    animations: config.motion_level.MotionLevel,
    theme_hint: enum { auto, light, dark, custom },
};

/// Settings whose writes can change a client’s effective presentation.
pub fn affectsProfile(id: []const u8) bool {
    return std.mem.eql(u8, id, "language") or std.mem.eql(u8, id, "animations") or std.mem.eql(u8, id, "theme");
}

/// Sends one bare `profile_changed` daemon event when presentation changes.
pub fn announceProfile(alloc: Allocator, before: ?Profile, after: Profile, ctx: ?*anyopaque, callback: ?*const fn (*anyopaque, []const u8) void) !void {
    if (before) |previous| if (std.meta.eql(previous, after)) return;
    const send = callback orelse return;
    const event = try std.json.Stringify.valueAlloc(alloc, .{ .type = "profile_changed", .language = @tagName(after.language), .animations = @tagName(after.animations), .theme_hint = @tagName(after.theme_hint) }, .{});
    defer alloc.free(event);
    send(ctx orelse return, event);
}

pub const Scope = enum { profile, project };

pub const Presentation = enum {
    display,
    terminal,

    pub fn forClient(kind: @FieldType(@import("host.zig").ClientInfo, "kind")) Presentation {
        return if (kind == .tui) .terminal else .display;
    }
};

/// The daemon owns OS registration. Its setter commits the preference only after
/// registration succeeds; the host must not persist a misleading enabled value.
pub const Autostart = struct {
    ctx: *anyopaque,
    set_fn: *const fn (*anyopaque, bool) anyerror!void,
};

pub const FullAccessAcknowledgment = struct {
    acknowledged: bool,
    /// Caller-owned localized failure text; absent after a successful commit.
    message: ?[]u8 = null,
};

pub const Service = struct {
    alloc: Allocator,
    workspace_root: []const u8,
    home_dir: ?[]const u8 = null,
    environment: ?*const std.process.Environ.Map = null,
    browser_terminal: bool = false,
    autostart: ?Autostart = null,
    presentation: Presentation = .display,
    /// An open SessionHost can supply its live gateway/model catalog resolver.
    capabilities: ?model_capabilities.Resolver = null,
    /// A live session's explicit permission-mode choice outranks the profile.
    permission_mode: ?types.PermissionMode = null,

    /// The caller owns the returned SettingsSnapshot JSON bytes.
    pub fn get(self: Service, scope: Scope, locale: i18n.Locale) ![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const environment = try self.environ(arena);
        var detailed = try config.loadMergedSettingsDetailedFromHome(
            arena,
            self.home_dir orelse environment.get("HOME"),
            self.workspace_root,
        );
        defer detailed.deinit(arena);
        var project: catalog.ProjectView = .{};
        const snapshot_value = try self.snapshot(arena, environment, &detailed, &project, locale);
        if (scope == .project) return self.encode(scope, snapshot_value);
        // Profile snapshots name the configured connections in settings order,
        // so clients list them without reading the profile themselves.
        const definitions = if (detailed.settings.providers) |registry| registry.definitions else &.{};
        const providers = try arena.alloc([]const u8, definitions.len);
        for (definitions, providers) |definition, *id| id.* = definition.id;
        return self.encodeWithProviders(scope, snapshot_value, providers);
    }

    /// The profile is authoritative; no session or daemon acknowledgement cache.
    pub fn fullAccessAcknowledged(self: Service) !bool {
        if (comptime host_target.is_wasm) return false;
        if (self.browser_terminal) return false;
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const environment = try self.environ(arena);
        var detailed = try config.loadMergedSettingsDetailedFromHome(
            arena,
            self.home_dir orelse environment.get("HOME"),
            self.workspace_root,
        );
        defer detailed.deinit(arena);
        return detailed.settings.yolo_acknowledged orelse false;
    }

    /// Persist acknowledgement without changing permission authority or gating a turn.
    pub fn acknowledgeFullAccess(self: Service, locale: i18n.Locale) !FullAccessAcknowledgment {
        if (comptime host_target.is_wasm) return acknowledgmentFailure(self.alloc, locale, error.HomeNotSet);
        if (self.browser_terminal) return acknowledgmentFailure(self.alloc, locale, error.HomeNotSet);
        if (try self.fullAccessAcknowledged()) return .{ .acknowledged = true };
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const effective_environment = try self.homeEnvironment(arena);
        var binding = io_mod.bindEnvironment(effective_environment);
        defer binding.deinit();
        switch (config.attemptUserPreferences(self.alloc, .{ .yolo_acknowledged = true })) {
            .outcome => |outcome| {
                telemetry_mod.log(.info, "permission", .{}, "interactive_yolo_acknowledgment_persisted outcome={s}", .{@tagName(outcome)});
                return .{ .acknowledged = true };
            },
            .failure => |err| return acknowledgmentFailure(self.alloc, locale, err),
        }
    }

    /// `environ` with HOME pinned to `home_dir`, for writers that resolve the
    /// profile and key store through the process environment.
    fn homeEnvironment(self: Service, arena: Allocator) !*const std.process.Environ.Map {
        const environment = try self.environ(arena);
        const home = self.home_dir orelse return environment;
        if (environment.get("HOME")) |current| if (std.mem.eql(u8, current, home)) return environment;
        const owned = try arena.create(std.process.Environ.Map);
        owned.* = try environment.clone(arena);
        try owned.put("HOME", home);
        return owned;
    }

    /// Each rejected provider form field's localized reason, the `errors` of a
    /// `_reirin/providers/add` result; null when every field is valid.
    pub const ProviderFormErrors = struct { name: ?[]const u8 = null, protocol: ?[]const u8 = null, base_url: ?[]const u8 = null, auth: ?[]const u8 = null, api_key: ?[]const u8 = null };

    pub fn providerFormErrors(arena: Allocator, locale: i18n.Locale, rejected: provider_addition.FormErrors) !?ProviderFormErrors {
        var errors: ProviderFormErrors = .{};
        var failed = false;
        inline for (std.meta.fields(ProviderFormErrors)) |entry| {
            if (rejected.get(@field(provider_addition.Step, entry.name))) |err| {
                @field(errors, entry.name) = try provider_wizard.errorText(err).render(arena, locale);
                failed = true;
            }
        }
        return if (failed) errors else null;
    }

    /// The configured providers in settings order with what each needs to
    /// connect. Never reads or returns a stored key, only whether one resolves.
    /// The caller owns the returned ProviderList JSON bytes.
    pub fn providerList(self: Service) ![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const environment = try self.homeEnvironment(arena);
        var binding = io_mod.bindEnvironment(environment);
        defer binding.deinit();
        var detailed = try config.loadMergedSettingsDetailedFromHome(arena, environment.get("HOME"), self.workspace_root);
        defer detailed.deinit(arena);
        const definitions = if (detailed.settings.providers) |registry| registry.definitions else &.{};
        const Entry = struct { id: []const u8, protocol: []const u8, base_url: []const u8, auth: []const u8, credential: enum { not_required, ready, missing }, default_model: ?[]const u8 };
        const entries = try arena.alloc(Entry, definitions.len);
        var needs_keys = false;
        for (definitions) |definition| if (definition.auth != .none) {
            needs_keys = true;
            break;
        };
        var key_snapshot: @import("../auth/provider_keys.zig").Snapshot = if (needs_keys)
            try @import("../auth/provider_keys.zig").Snapshot.loadAll(arena)
        else
            .{};
        defer key_snapshot.deinit(arena);
        for (definitions, entries) |definition, *entry| {
            const has_key = key_snapshot.get(definition.id) != null;
            entry.* = .{
                .id = definition.id,
                .protocol = @tagName(definition.protocol),
                .base_url = definition.base_url,
                .auth = switch (definition.auth) {
                    .none => "none",
                    .bearer => "bearer",
                    .x_api_key => "x-api-key",
                },
                .credential = if (definition.auth == .none) .not_required else if (has_key) .ready else .missing,
                .default_model = config.defaultModel(&detailed.settings, model_provider.parse(definition.id).?),
            };
        }
        return std.json.Stringify.valueAlloc(self.alloc, .{ .providers = entries }, .{ .emit_null_optional_fields = false });
    }

    /// Validates the whole provider form with the wizard's own rules, then
    /// saves it exactly as the wizard's confirm step does. A rejection names
    /// each failing field; nothing is written unless every field is valid.
    /// The caller owns the returned ProviderAddResult JSON bytes.
    pub fn addProvider(self: Service, locale: i18n.Locale, form: provider_addition.Form) ![]u8 {
        if (comptime host_target.is_wasm) return error.NotSupported;
        if (self.browser_terminal) return error.NotSupported;
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const environment = try self.homeEnvironment(arena);
        var binding = io_mod.bindEnvironment(environment);
        defer binding.deinit();
        var detailed = try config.loadMergedSettingsDetailedFromHome(arena, environment.get("HOME"), self.workspace_root);
        defer detailed.deinit(arena);
        const draft = try self.alloc.create(provider_addition.Draft);
        defer self.alloc.destroy(draft);
        draft.* = .initial(null);
        defer draft.close();
        const rejected = provider_addition.fill(draft, form, detailed.settings.providers orelse .{});
        if (try providerFormErrors(arena, locale, rejected)) |errors| return std.json.Stringify.valueAlloc(self.alloc, .{ .added = false, .errors = errors }, .{ .emit_null_optional_fields = false });
        var prepared = config.prepareProviderAddition(self.alloc, draft.addition(), draft.apiKey()) catch |err| {
            if (err == error.OutOfMemory) return err;
            return std.json.Stringify.valueAlloc(self.alloc, .{ .added = false, .message = try provider_wizard.errorText(err).render(arena, locale) }, .{});
        };
        defer prepared.deinit(self.alloc);
        prepared.save(self.alloc, draft.apiKey()) catch |err| {
            if (err == error.OutOfMemory) return err;
            const message = if (err == error.SettingsCommitIndeterminate) localized_text.text(.app_settings, "provider_save_uncertain") else provider_wizard.errorText(err);
            return std.json.Stringify.valueAlloc(self.alloc, .{ .added = false, .message = try message.render(arena, locale) }, .{});
        };
        return std.json.Stringify.valueAlloc(self.alloc, .{ .added = true, .id = form.name, .default_model = prepared.addition.model.? }, .{});
    }

    /// Replaces the stored key of a configured, credentialed provider. An
    /// environment variable the provider names still wins when it is set.
    /// The caller owns the returned ProviderAddResult-shaped JSON bytes.
    pub fn setProviderKey(self: Service, locale: i18n.Locale, id: []const u8, key: []const u8) ![]u8 {
        if (comptime host_target.is_wasm) return error.NotSupported;
        if (self.browser_terminal) return error.NotSupported;
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const environment = try self.homeEnvironment(arena);
        var binding = io_mod.bindEnvironment(environment);
        defer binding.deinit();
        var detailed = try config.loadMergedSettingsDetailedFromHome(arena, environment.get("HOME"), self.workspace_root);
        defer detailed.deinit(arena);
        const registry: configured_provider.Registry = detailed.settings.providers orelse .{};
        const definition = registry.get(id) orelse return error.InvalidParams;
        if (definition.auth == .none) return error.InvalidParams;
        provider_keys.validate_key(key) catch |err| {
            return std.json.Stringify.valueAlloc(self.alloc, .{ .added = false, .errors = .{ .api_key = try provider_wizard.errorText(err).render(arena, locale) } }, .{});
        };
        provider_keys.put(self.alloc, id, key) catch |err| {
            if (err == error.OutOfMemory) return err;
            return std.json.Stringify.valueAlloc(self.alloc, .{ .added = false, .message = try provider_wizard.errorText(err).render(arena, locale) }, .{});
        };
        return std.json.Stringify.valueAlloc(self.alloc, .{ .added = true, .id = id }, .{});
    }

    /// Validates at the protocol boundary, commits with the existing store, and
    /// reloads all winners so a shadowed write never pretends to be effective.
    /// The caller owns the returned SettingsSnapshot JSON bytes.
    pub fn set(self: Service, scope: Scope, locale: i18n.Locale, id_text: []const u8, value: std.json.Value) ![]u8 {
        return self.setValue(scope, locale, id_text, value, null);
    }

    /// Persist a slash command's already-resolved provider and model without
    /// treating the host-selected provider as a prefix typed by the user.
    pub fn setResolvedModel(self: Service, locale: i18n.Locale, provider: model_provider.ProviderId, model: []const u8) ![]u8 {
        return self.setValue(.profile, locale, "model", .{ .string = model }, provider);
    }

    fn setValue(self: Service, scope: Scope, locale: i18n.Locale, id_text: []const u8, value: std.json.Value, resolved_provider: ?model_provider.ProviderId) ![]u8 {
        const id = std.meta.stringToEnum(catalog.SettingId, id_text) orelse return error.InvalidParams;
        if (isProject(id) != (scope == .project)) return error.InvalidParams;
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const text = try valueText(arena, id, value);
        const environment = try self.environ(arena);
        const home = self.home_dir orelse environment.get("HOME");
        var detailed = try config.loadMergedSettingsDetailedFromHome(arena, home, self.workspace_root);
        defer detailed.deinit(arena);
        var project: catalog.ProjectView = .{};
        const current = try self.snapshot(arena, environment, &detailed, &project, locale);
        const change: catalog.Change = .{ .setting = id, .value = text };
        if (catalog.rejectedChange(current, change) != null) return error.PermissionDenied;
        if (capabilityGated(current, id)) return error.PermissionDenied;

        if (scope == .project) {
            const patch = catalog.projectPatch(change) orelse return error.InvalidParams;
            project_settings.write(self.alloc, self.workspace_root, patch) catch |err| switch (err) {
                error.InvalidMaxAgentStepsValue, error.InvalidMaxToolResultBytesValue => return error.InvalidParams,
                else => return err,
            };
        } else if (id == .daemon_autostart) {
            const enabled = try parseBool(text);
            const autostart = self.autostart orelse return error.NotSupported;
            try autostart.set_fn(autostart.ctx, enabled);
        } else {
            const patch = try profilePatch(current, &detailed.settings, id, text, resolved_provider);
            var store = try settings_store.Store.initFromHome(self.alloc, home orelse return error.HomeNotSet, .writable);
            defer store.deinit(self.alloc);
            _ = try store.applyUserPatch(self.alloc, patch);
        }
        if (id == .permission_mode) {
            // The writer's own session runs the mode it just chose.
            var chosen = self;
            chosen.permission_mode = types.PermissionMode.parse(text);
            return chosen.get(scope, locale);
        }
        return self.get(scope, locale);
    }

    /// The effective profile presentation preferences daemon clients follow live.
    pub fn profile(self: Service) !Profile {
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const environment = try self.environ(arena);
        var detailed = try config.loadMergedSettingsDetailedFromHome(arena, self.home_dir orelse environment.get("HOME"), self.workspace_root);
        defer detailed.deinit(arena);
        const theme_value = detailed.settings.theme;
        return .{
            .language = detailed.settings.language orelse .auto,
            .animations = config.motion_level.effective(detailed.settings.animations),
            .theme_hint = if (if (theme_value) |value| theme.classifyValue(value) else null) |choice| switch (choice) {
                .pin_light => .light,
                .pin_dark => .dark,
                .custom => .custom,
            } else .auto,
        };
    }

    fn environ(self: Service, arena: Allocator) !*const std.process.Environ.Map {
        if (self.environment) |environment| return environment;
        const environment = try arena.create(std.process.Environ.Map);
        environment.* = try io_mod.cloneEnvironMap(arena);
        return environment;
    }

    fn snapshot(self: Service, arena: Allocator, _: *const std.process.Environ.Map, detailed: *const config.DetailedSettings, project: *catalog.ProjectView, locale: i18n.Locale) !catalog.Snapshot {
        const settings = &detailed.settings;
        var result: catalog.Snapshot = .{ .locale = locale };
        // Identically named and typed fields keep catalog defaults when absent.
        inline for (std.meta.fields(catalog.Snapshot)) |field| {
            if (comptime @hasField(config.Settings, field.name)) {
                const Source = @FieldType(config.Settings, field.name);
                if (comptime Source == field.type) {
                    @field(result, field.name) = @field(settings, field.name);
                } else if (comptime @typeInfo(Source) == .optional) {
                    if (comptime @typeInfo(Source).optional.child == field.type) {
                        if (@field(settings, field.name)) |saved| @field(result, field.name) = saved;
                    }
                }
            }
        }
        for (detailed.diagnostics) |diagnostic| {
            if (diagnostic.layer != .user) continue;
            if (diagnostic.setting_key) |key| {
                if (!std.mem.eql(u8, key, "daemon_autostart")) continue;
            }
            switch (diagnostic.cause) {
                .malformed_settings, .settings_too_large, .durable_path_unsafe, .private_state_permissions_unsupported => result.daemon_autostart_read_failed = true,
                else => {},
            }
        }
        result.permission_mode = (settings.permission_mode orelse config.default_permission_mode).id();
        if (self.permission_mode) |mode| result.permission_mode = mode.id();
        result.effort = if (settings.effort) |*effort| effort.displayLabel() else "default";
        result.code_llm_model = settings.code_llm_model;
        result.prompt_history = settings.prompt_history_enabled orelse true;
        result.telemetry_content = settings.telemetry.content;
        if (settings.compaction_trigger_k) |trigger| result.compaction_trigger_k = try std.fmt.allocPrint(arena, "{d}k", .{trigger});
        const sound_default = builtin.os.tag == .macos;
        result.sound_level = catalog.notificationLevel(settings.notification_turn_end orelse sound_default, settings.notification_attention_required orelse sound_default, settings.notification_max orelse false);

        const registry: @import("../config/configured_provider.zig").Registry = settings.providers orelse .{};
        if (settings.provider) |provider| {
            result.model = config.defaultModel(settings, provider) orelse "";
            if (registry.get(provider.label())) |definition| {
                result.review_model_default = definition.reviewer_model orelse result.model;
                if (result.review_model) |model| {
                    if (config.resolveModelArgument(registry, model).provider == null) result.review_model_provider = definition.id;
                }
                if (result.code_llm_model) |model| {
                    if (config.resolveModelArgument(registry, model).provider == null) result.code_llm_model_provider = definition.id;
                }
                const capabilities = if (self.capabilities) |resolver|
                    try resolver.resolve(arena, result.model)
                else
                    configured_http.lookup_capabilities(@ptrCast(@constCast(definition)), result.model);
                result.reasoning_efforts = capabilities.reasoning_efforts;
                result.supports_fast_mode = capabilities.supports_fast_mode;
            }
        }
        project.init(locale, detailed.project_settings, .{
            .max_agent_steps = agent_steps.resolveMaxAgentSteps(settings.max_agent_steps, agent_steps.default_max_agent_steps),
            .max_tool_result_bytes = tool_result_limits.resolveMaxToolResultBytes(settings.max_tool_result_bytes, tool_result_limits.default_max_tool_result_bytes),
            .context = settings.context orelse true,
        }, .{
            .max_agent_steps = projectSource(detailed.sources.max_agent_steps),
            .max_tool_result_bytes = projectSource(detailed.sources.max_tool_result_bytes),
            .context = projectSource(detailed.sources.context),
        });
        result.project = project;
        return result;
    }

    /// Serializes an already-resolved catalog without reading profile/project
    /// files. The caller owns the returned SettingsSnapshot JSON bytes.
    pub fn encode(self: Service, scope: Scope, snapshot_value: catalog.Snapshot) ![]u8 {
        return self.encodeWithProviders(scope, snapshot_value, null);
    }

    /// `providers` adds the top-level ordered configured provider ids; null omits it.
    fn encodeWithProviders(self: Service, scope: Scope, snapshot_value: catalog.Snapshot, providers: ?[]const []const u8) ![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var rows: std.ArrayList(Row) = .empty;
        var review_display_buf: [512]u8 = undefined;
        for (0..catalog.specCount()) |index| {
            const spec = catalog.specAt(index).?;
            if ((spec.category == .project) != (scope == .project)) continue;
            const item = catalog.rowAt(snapshot_value, index) orelse continue;
            var options: std.ArrayList(Option) = .empty;
            for (0..catalog.optionCount(&snapshot_value, spec.id)) |option| {
                try options.append(arena, .{
                    .value = catalog.optionAt(&snapshot_value, spec.id, option).?,
                    .label = switch (self.presentation) {
                        .terminal => catalog.optionLabel(&snapshot_value, spec.id, option).?,
                        .display => try renderSettingText(arena, snapshot_value.locale, catalog.optionLabelText(&snapshot_value, spec.id, option).?),
                    },
                    .description = catalog.optionDescription(&snapshot_value, spec.id, option),
                });
            }
            const capability_gated = capabilityGated(snapshot_value, spec.id);
            const unavailable = item.unavailable;
            var review_args: [2]localized_text.Arg = undefined;
            const display_value = switch (self.presentation) {
                .terminal => if (spec.id == .review_model) snapshot_value.reviewModelDisplay(&review_display_buf) else snapshot_value.displayValue(spec.id),
                .display => try renderSettingText(arena, snapshot_value.locale, if (spec.id == .review_model)
                    snapshot_value.reviewModelDisplayText(&review_args)
                else
                    snapshot_value.displayValueText(spec.id)),
            };
            try rows.append(arena, .{
                .id = @tagName(spec.id),
                .category = @tagName(spec.category),
                .category_label = spec.category.label(snapshot_value.locale),
                .label = item.label,
                .description = item.description,
                .value = item.value,
                .display_value = display_value,
                .enabled = unavailable == null and !capability_gated and (spec.id != .daemon_autostart or self.autostart != null),
                .gated = unavailable != null or capability_gated or (spec.id == .daemon_autostart and self.autostart == null),
                .unavailable = unavailable,
                .parent = if (spec.parent) |parent| @tagName(parent) else null,
                .effective = switch (self.presentation) {
                    .terminal => catalog.projectEffectiveText(&snapshot_value, spec.id),
                    .display => if (catalog.projectEffectiveNoticeText(&snapshot_value, spec.id)) |effective|
                        try effective.render(arena, snapshot_value.locale)
                    else
                        null,
                },
                .options = options.items,
            });
        }
        var output: std.Io.Writer.Allocating = .init(self.alloc);
        errdefer output.deinit();
        if (providers) |ids| {
            try std.json.Stringify.value(.{ .scope = @tagName(scope), .workspace_root = self.workspace_root, .rows = rows.items, .providers = ids }, .{}, &output.writer);
        } else {
            try std.json.Stringify.value(.{ .scope = @tagName(scope), .workspace_root = self.workspace_root, .rows = rows.items }, .{}, &output.writer);
        }
        return output.toOwnedSlice();
    }
};

fn renderSettingText(arena: Allocator, locale: i18n.Locale, text: localized_text.LocalizedText) ![]const u8 {
    return try text.plainText(locale) orelse try text.render(arena, locale);
}

fn acknowledgmentFailure(alloc: Allocator, locale: i18n.Locale, failure: anyerror) !FullAccessAcknowledgment {
    telemetry_mod.log(.err, "permission", .{}, "interactive_yolo_acknowledgment_persist_failed err={s}", .{@errorName(failure)});
    const message = userSettingsFailureMessage(alloc, locale, failure) catch |err| {
        telemetry_mod.log(.err, "permission", .{}, "interactive_yolo_acknowledgment_failure_notice_failed err={s}", .{@errorName(err)});
        return err;
    };
    return .{ .acknowledged = false, .message = message };
}

/// Preserve reportUserSettingsFailure's localized inline notice: the change
/// is live in this process, only its persistence failed.
pub fn userSettingsFailureMessage(alloc: Allocator, locale: i18n.Locale, failure: anyerror) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    if (failure == error.SettingsCommitIndeterminate) {
        try messages.format(&out.writer, locale, .settings_uncertain, .{@errorName(failure)});
    } else {
        try messages.format(&out.writer, locale, .settings_not_saved, .{ messages.text(locale, .process_only), @errorName(failure) });
    }
    return out.toOwnedSlice();
}

const Option = struct { value: []const u8, label: []const u8, description: ?[]const u8 };
const Row = struct {
    id: []const u8,
    category: []const u8,
    category_label: []const u8,
    label: []const u8,
    description: []const u8,
    value: []const u8,
    display_value: []const u8,
    enabled: bool,
    gated: bool,
    unavailable: ?[]const u8,
    parent: ?[]const u8,
    effective: ?[]const u8,
    options: []const Option,
};

fn isProject(id: catalog.SettingId) bool {
    return id == .max_agent_steps or id == .max_tool_result_bytes or id == .project_context;
}

fn capabilityGated(snapshot_value: catalog.Snapshot, id: catalog.SettingId) bool {
    return switch (id) {
        .effort, .fast_mode => catalog.optionCount(&snapshot_value, id) == 0,
        else => false,
    };
}

fn nonempty(raw: ?[]const u8) ?[]const u8 {
    const value = std.mem.trim(u8, raw orelse return null, " \t\r\n");
    return if (value.len == 0) null else value;
}

fn validModel(value: []const u8) bool {
    settings_store.validateModel(value) catch return false;
    return true;
}

/// A slash denotes a provider reference unless the whole ID is known to the
/// active provider. An uncatalogued namespaced ID can be entered explicitly
/// as `<provider>/<namespace>/<model>`.
pub fn resolveModelWrite(registry: configured_provider.Registry, active: model_provider.ProviderId, value: []const u8, catalog_ids: []const []const u8) !config.ModelArgument {
    if (!validModel(value)) return error.InvalidParams;
    const selection = config.resolveModelArgument(registry, value);
    if (selection.provider == null and std.mem.findScalar(u8, value, '/') != null) {
        const ref = configured_provider.ModelRef.split(value) catch return error.InvalidParams;
        if (registry.get(ref.provider_id) != null) return error.InvalidParams;
        for (catalog_ids) |id| {
            if (std.mem.eql(u8, id, value)) return selection;
        }
        if (registry.get(active.label())) |definition| {
            if (definition.model(value) != null) return selection;
        }
        return error.UnknownModelProvider;
    }
    return selection;
}

fn parseBool(value: []const u8) error{InvalidParams}!bool {
    if (std.mem.eql(u8, value, "on")) return true;
    if (std.mem.eql(u8, value, "off")) return false;
    return error.InvalidParams;
}

fn valueText(arena: Allocator, id: catalog.SettingId, value: std.json.Value) ![]const u8 {
    return switch (value) {
        .string => value.string,
        .bool => if (value.bool) "on" else "off",
        .integer => if (value.integer >= 0) try std.fmt.allocPrint(arena, "{d}", .{value.integer}) else error.InvalidParams,
        .null => if (isProject(id)) "unset" else switch (id) {
            .review_model, .code_llm_model, .compaction_trigger_k => "default",
            else => error.InvalidParams,
        },
        else => error.InvalidParams,
    };
}

fn profilePatch(snapshot_value: catalog.Snapshot, settings: *const config.Settings, id: catalog.SettingId, value: []const u8, resolved_provider: ?model_provider.ProviderId) !settings_store.UserSettingsPatch {
    var patch: settings_store.UserSettingsPatch = .{};
    switch (id) {
        .model => {
            const registry: configured_provider.Registry = settings.providers orelse .{};
            const selection: config.ModelArgument = if (resolved_provider) |provider| blk: {
                if (!validModel(value) or registry.get(provider.label()) == null) return error.InvalidParams;
                break :blk .{ .provider = provider, .model = value };
            } else try resolveModelWrite(registry, settings.provider orelse .unselected, value, &.{snapshot_value.model});
            const provider = selection.provider orelse settings.provider orelse return error.InvalidParams;
            patch.model_preference = .{ .provider = provider, .model = selection.model };
            if (selection.provider != null) patch.provider = provider;
            const provider_changed = if (settings.provider) |selected| !provider.eql(selected) else true;
            if (provider_changed or !std.mem.eql(u8, selection.model, snapshot_value.model)) patch.fast_mode = false;
        },
        .review_model => patch.review_model = if (std.mem.eql(u8, value, "default")) @as(?[]const u8, null) else if (validModel(value)) value else return error.InvalidParams,
        .code_llm_model => patch.code_llm_model = if (std.mem.eql(u8, value, "default")) @as(?[]const u8, null) else if (validModel(value)) value else return error.InvalidParams,
        .effort => {
            try requireOption(snapshot_value, id, value);
            patch.effort = types.ReasoningEffort.parse(value) orelse return error.InvalidParams;
        },
        .theme => {
            try requireOption(snapshot_value, id, value);
            patch.theme = value;
        },
        .permission_mode => patch.permission_mode = types.PermissionMode.parse(value) orelse return error.InvalidParams,
        .compaction_trigger_k => {
            const number = if (std.mem.eql(u8, value, "default")) "" else if (std.mem.endsWith(u8, value, "k")) value[0 .. value.len - 1] else value;
            patch.compaction_trigger_k = catalog.parseCompactionTriggerK(number) catch return error.InvalidParams;
        },
        .prompt_history => patch.prompt_history_enabled = try parseBool(value),
        .sound_level => {
            try requireOption(snapshot_value, id, value);
            const enabled = !std.mem.eql(u8, value, "off");
            patch.notification_turn_end = enabled;
            patch.notification_attention_required = enabled;
            patch.notification_max = std.mem.eql(u8, value, "max");
        },
        .daemon_autostart, .max_agent_steps, .max_tool_result_bytes, .project_context => return error.InvalidParams,
        inline else => |setting| {
            const name = @tagName(setting);
            const Field = @typeInfo(@FieldType(settings_store.UserSettingsPatch, name)).optional.child;
            if (comptime Field == bool) {
                if (setting == .fast_mode) try requireOption(snapshot_value, id, value);
                @field(patch, name) = try parseBool(value);
            } else {
                try requireOption(snapshot_value, id, value);
                @field(patch, name) = Field.parse(value) orelse return error.InvalidParams;
            }
        },
    }
    return patch;
}

fn requireOption(snapshot_value: catalog.Snapshot, id: catalog.SettingId, value: []const u8) error{InvalidParams}!void {
    for (0..catalog.optionCount(&snapshot_value, id)) |index| {
        if (std.mem.eql(u8, value, catalog.optionAt(&snapshot_value, id, index).?)) return;
    }
    return error.InvalidParams;
}

fn projectSource(source: config.ConfigSource) catalog.ProjectSource {
    return switch (source) {
        .compiled_default => .built_in,
        .project => .project,
        .user_global => .profile,
        .user_workspace => .profile_workspace,
        .launch_override => unreachable,
    };
}

fn testRow(snapshot_value: std.json.Value, id: []const u8) !std.json.Value {
    for (snapshot_value.object.get("rows").?.array.items) |row| {
        if (std.mem.eql(u8, row.object.get("id").?.string, id)) return row;
    }
    return error.SettingRowMissing;
}

fn expectSettingOptionValues(row: std.json.Value, expected: []const []const u8) !void {
    const options = row.object.get("options").?.array.items;
    try std.testing.expectEqual(expected.len, options.len);
    for (options, expected) |option, value| {
        try std.testing.expectEqualStrings(value, option.object.get("value").?.string);
    }
}

test "host settings persists the progress tracker toggle" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try @import("../shared/test_fixtures.zig").writeFixtureFile(tmp.dir, ".reirin/settings.json", "{}");
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", root);
    const service: Service = .{ .alloc = alloc, .workspace_root = root, .environment = &environment };

    const initial = try service.get(.profile, .en);
    defer alloc.free(initial);
    var initial_parsed = try std.json.parseFromSlice(std.json.Value, alloc, initial, .{});
    defer initial_parsed.deinit();
    const initial_row = try testRow(initial_parsed.value, "progress_tracker");
    try std.testing.expectEqualStrings("off", initial_row.object.get("value").?.string);

    for ([_]bool{ true, false }) |enabled| {
        const updated = try service.set(.profile, .en, "progress_tracker", .{ .bool = enabled });
        alloc.free(updated);
        const persisted = try service.get(.profile, .en);
        defer alloc.free(persisted);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, persisted, .{});
        defer parsed.deinit();
        const row = try testRow(parsed.value, "progress_tracker");
        try std.testing.expectEqualStrings(if (enabled) "on" else "off", row.object.get("value").?.string);
    }
}

test "host settings profile snapshot exposes stable permission, effort, and animation values" {
    const alloc = std.testing.allocator;
    const service: Service = .{ .alloc = alloc, .workspace_root = "/workspace" };
    var profile: catalog.Snapshot = .{
        .effort = "xhigh",
        .permission_mode = "auto",
    };
    for ([_][]const u8{ "high", "xhigh", "provider-tier" }, 0..) |effort, index| {
        profile.reasoning_efforts.values[index] = types.ReasoningEffort.parse(effort).?;
        profile.reasoning_efforts.len += 1;
    }
    const bytes = try service.encode(.profile, profile);
    defer alloc.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const permission = try testRow(parsed.value, "permission_mode");
    try expectSettingOptionValues(permission, &.{ "ask", "auto", "full-access" });
    try std.testing.expectEqualStrings("auto", permission.object.get("value").?.string);
    const effort = try testRow(parsed.value, "effort");
    try expectSettingOptionValues(effort, &.{ "default", "high", "xhigh", "provider-tier" });
    try std.testing.expectEqualStrings("xhigh", effort.object.get("value").?.string);
    const animations = try testRow(parsed.value, "animations");
    try expectSettingOptionValues(animations, &.{ "off", "subtle", "full" });
}

test "host settings project snapshot exposes unset and explicit option values" {
    const alloc = std.testing.allocator;
    const service: Service = .{ .alloc = alloc, .workspace_root = "/workspace" };
    var view: catalog.ProjectView = .{};
    view.init(.en, .{}, .{}, .{});
    const bytes = try service.encode(.project, .{ .project = &view });
    defer alloc.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const steps = try testRow(parsed.value, "max_agent_steps");
    try std.testing.expectEqualStrings("unset", steps.object.get("value").?.string);
    const unlimited = steps.object.get("options").?.array.items[1];
    try std.testing.expectEqualStrings("0", unlimited.object.get("value").?.string);
    const context = try testRow(parsed.value, "project_context");
    try expectSettingOptionValues(context, &.{ "unset", "off", "on" });
}

test "host settings reply style values are stable across locales and presentations" {
    const alloc = std.testing.allocator;
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        for ([_]Presentation{ .display, .terminal }) |presentation| {
            const service: Service = .{ .alloc = alloc, .workspace_root = "/workspace", .presentation = presentation };
            const bytes = try service.encode(.profile, .{ .locale = locale, .reply_style = .result_first });
            defer alloc.free(bytes);
            const decoded = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
            defer decoded.deinit();
            const row = try testRow(decoded.value, "reply_style");
            try std.testing.expectEqualStrings("result_first", row.object.get("value").?.string);
            const options = row.object.get("options").?.array.items;
            try std.testing.expectEqualStrings("result_first", options[0].object.get("value").?.string);
            try std.testing.expectEqualStrings("explain", options[1].object.get("value").?.string);
        }
    }
}

test "host settings terminal snapshot preserves animation and project context option values" {
    const alloc = std.testing.allocator;
    const service: Service = .{ .alloc = alloc, .workspace_root = "/workspace", .presentation = .forClient(.tui) };
    const profile_bytes = try service.encode(.profile, .{});
    defer alloc.free(profile_bytes);
    const profile = try std.json.parseFromSlice(std.json.Value, alloc, profile_bytes, .{});
    defer profile.deinit();
    const animations = try testRow(profile.value, "animations");
    try expectSettingOptionValues(animations, &.{ "off", "subtle", "full" });

    var view: catalog.ProjectView = .{};
    view.init(.en, .{}, .{}, .{});
    const project_bytes = try service.encode(.project, .{ .project = &view });
    defer alloc.free(project_bytes);
    const project = try std.json.parseFromSlice(std.json.Value, alloc, project_bytes, .{});
    defer project.deinit();
    const context = try testRow(project.value, "project_context");
    try expectSettingOptionValues(context, &.{ "unset", "off", "on" });
}

test "host settings project roundtrip honors every layer and rejects profile keys" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const fixture = @import("../shared/test_fixtures.zig").writeFixtureFile;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try fixture(tmp.dir, ".reirin.json", "{\"max_agent_steps\":7,\"language\":\"ja\",\"future\":{\"keep\":true}}");
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", root);
    const service: Service = .{ .alloc = alloc, .workspace_root = root, .environment = &environment };
    try std.testing.expectError(error.InvalidParams, service.set(.project, .en, "language", .{ .string = "zh" }));
    try std.testing.expectError(error.InvalidParams, service.set(.project, .en, "daemon_autostart", .{ .bool = true }));
    const project_only = try service.get(.project, .en);
    defer alloc.free(project_only);
    var initial = try std.json.parseFromSlice(std.json.Value, alloc, project_only, .{});
    defer initial.deinit();
    try std.testing.expect(std.mem.find(u8, (try testRow(initial.value, "max_agent_steps")).object.get("effective").?.string, "7") != null);
    const default_context = try testRow(initial.value, "project_context");
    try std.testing.expectEqualStrings("unset", default_context.object.get("value").?.string);
    try std.testing.expect(std.mem.find(u8, default_context.object.get("effective").?.string, i18n.config.text(.en, .project_source_built_in)) != null);
    const filtered = try service.get(.profile, .en);
    defer alloc.free(filtered);
    var filtered_value = try std.json.parseFromSlice(std.json.Value, alloc, filtered, .{});
    defer filtered_value.deinit();
    try std.testing.expectEqualStrings("auto", (try testRow(filtered_value.value, "language")).object.get("value").?.string);
    try fixture(tmp.dir, ".reirin/settings.json", "{\"max_agent_steps\":11}");
    const global = try service.get(.project, .en);
    defer alloc.free(global);
    var global_value = try std.json.parseFromSlice(std.json.Value, alloc, global, .{});
    defer global_value.deinit();
    try std.testing.expect(std.mem.find(u8, (try testRow(global_value.value, "max_agent_steps")).object.get("effective").?.string, "11") != null);
    const profile = try std.fmt.allocPrint(alloc, "{{\"max_agent_steps\":11,\"language\":\"en\",\"workspaces\":{{\"{s}\":{{\"max_agent_steps\":13,\"language\":\"zh\"}}}}}}", .{root});
    defer alloc.free(profile);
    try fixture(tmp.dir, ".reirin/settings.json", profile);
    const workspace = try service.get(.project, .en);
    defer alloc.free(workspace);
    var workspace_value = try std.json.parseFromSlice(std.json.Value, alloc, workspace, .{});
    defer workspace_value.deinit();
    try std.testing.expect(std.mem.find(u8, (try testRow(workspace_value.value, "max_agent_steps")).object.get("effective").?.string, "13") != null);
    const updated = try service.set(.project, .en, "max_agent_steps", .{ .integer = 19 });
    defer alloc.free(updated);
    var result = try std.json.parseFromSlice(std.json.Value, alloc, updated, .{});
    defer result.deinit();
    const row = try testRow(result.value, "max_agent_steps");
    try std.testing.expectEqualStrings("19", row.object.get("value").?.string);
    try std.testing.expect(std.mem.find(u8, row.object.get("effective").?.string, "13") != null);
    const bytes = try tmp.dir.readFileAlloc(std.testing.io, ".reirin.json", alloc, .limited(65536));
    defer alloc.free(bytes);
    var persisted = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer persisted.deinit();
    try std.testing.expect(persisted.value.object.get("future").?.object.get("keep").?.bool);
    try std.testing.expectEqualStrings("ja", persisted.value.object.get("language").?.string);
    const profile_snapshot = try service.get(.profile, .en);
    defer alloc.free(profile_snapshot);
    var profile_value = try std.json.parseFromSlice(std.json.Value, alloc, profile_snapshot, .{});
    defer profile_value.deinit();
    try std.testing.expectEqualStrings("zh", (try testRow(profile_value.value, "language")).object.get("value").?.string);
    // A profile-global write does not replace a profile workspace preference.
    const chosen = try service.set(.profile, .en, "language", .{ .string = "ja" });
    defer alloc.free(chosen);
    var chosen_value = try std.json.parseFromSlice(std.json.Value, alloc, chosen, .{});
    defer chosen_value.deinit();
    try std.testing.expectEqualStrings("zh", (try testRow(chosen_value.value, "language")).object.get("value").?.string);
    const disabled_context = try service.set(.project, .en, "project_context", .{ .bool = false });
    defer alloc.free(disabled_context);
    var disabled_value = try std.json.parseFromSlice(std.json.Value, alloc, disabled_context, .{});
    defer disabled_value.deinit();
    try std.testing.expectEqualStrings("off", (try testRow(disabled_value.value, "project_context")).object.get("value").?.string);
    const unset = try service.set(.project, .en, "project_context", .null);
    defer alloc.free(unset);
    var unset_value = try std.json.parseFromSlice(std.json.Value, alloc, unset, .{});
    defer unset_value.deinit();
    try std.testing.expectEqualStrings("unset", (try testRow(unset_value.value, "project_context")).object.get("value").?.string);
    try std.testing.expectError(error.NotSupported, service.set(.profile, .en, "daemon_autostart", .{ .bool = true }));
}

test "host settings marks malformed profile autostart unavailable and refuses both writes" {
    const alloc = std.testing.allocator;
    const fixture = @import("../shared/test_fixtures.zig").writeFixtureFile;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", root);
    const service: Service = .{ .alloc = alloc, .workspace_root = root, .environment = &environment };
    for ([_][]const u8{ "{broken", "{\"daemon_autostart\":\"true\"}" }) |malformed| {
        try fixture(tmp.dir, ".reirin/settings.json", malformed);
        const bytes = try service.get(.profile, .ja);
        defer alloc.free(bytes);
        var snapshot_value = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer snapshot_value.deinit();
        const row = try testRow(snapshot_value.value, "daemon_autostart");
        try std.testing.expectEqualStrings("unavailable", row.object.get("value").?.string);
        try std.testing.expect(!row.object.get("enabled").?.bool);
        try std.testing.expect(row.object.get("gated").?.bool);
        try std.testing.expect(row.object.get("unavailable").? == .string);
        for ([_]bool{ true, false }) |enabled| {
            try std.testing.expectError(error.PermissionDenied, service.set(.profile, .ja, "daemon_autostart", .{ .bool = enabled }));
        }
        const persisted = try tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(65536));
        defer alloc.free(persisted);
        try std.testing.expectEqualStrings(malformed, persisted);
    }
}

test "host model setting preserves Fast only for identical resolved selection" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try @import("../shared/test_fixtures.zig").writeFixtureFile(tmp.dir, ".reirin/settings.json",
        \\{"providers":{"local":{"protocol":"openai-responses","base_url":"http://localhost:1234/v1","auth":{"type":"none"},"model_metadata":{"first":{"supports_fast_mode":true},"second":{"supports_fast_mode":true}}},"other":{"protocol":"openai-responses","base_url":"http://localhost:4321/v1","auth":{"type":"none"},"model_metadata":{"second":{"supports_fast_mode":true}}}},"model":"local/first","fast_mode":true}
    );
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", root);
    const service: Service = .{ .alloc = alloc, .workspace_root = root, .environment = &environment };
    const invalid = service.set(.profile, .zh, "model", .{ .string = "bogus/nomodel" });
    if (invalid) |unexpected| alloc.free(unexpected) else |_| {}
    try std.testing.expectError(error.UnknownModelProvider, invalid);
    const unchanged = try service.get(.profile, .zh);
    defer alloc.free(unchanged);
    var unchanged_value = try std.json.parseFromSlice(std.json.Value, alloc, unchanged, .{});
    defer unchanged_value.deinit();
    try std.testing.expectEqualStrings("first", (try testRow(unchanged_value.value, "model")).object.get("value").?.string);
    try std.testing.expectEqualStrings("on", (try testRow(unchanged_value.value, "fast_mode")).object.get("value").?.string);
    const same = try service.set(.profile, .en, "model", .{ .string = "local/first" });
    defer alloc.free(same);
    var same_value = try std.json.parseFromSlice(std.json.Value, alloc, same, .{});
    defer same_value.deinit();
    try std.testing.expectEqualStrings("on", (try testRow(same_value.value, "fast_mode")).object.get("value").?.string);
    const changed = try service.set(.profile, .en, "model", .{ .string = "local/second" });
    defer alloc.free(changed);
    var changed_value = try std.json.parseFromSlice(std.json.Value, alloc, changed, .{});
    defer changed_value.deinit();
    try std.testing.expectEqualStrings("off", (try testRow(changed_value.value, "fast_mode")).object.get("value").?.string);
    const enabled = try service.set(.profile, .en, "fast_mode", .{ .bool = true });
    defer alloc.free(enabled);
    const provider_changed = try service.set(.profile, .en, "model", .{ .string = "other/second" });
    defer alloc.free(provider_changed);
    var provider_value = try std.json.parseFromSlice(std.json.Value, alloc, provider_changed, .{});
    defer provider_value.deinit();
    try std.testing.expectEqualStrings("off", (try testRow(provider_value.value, "fast_mode")).object.get("value").?.string);

    const qualified = try service.set(.profile, .en, "model", .{ .string = "local/vendor/custom" });
    defer alloc.free(qualified);
    var qualified_value = try std.json.parseFromSlice(std.json.Value, alloc, qualified, .{});
    defer qualified_value.deinit();
    try std.testing.expectEqualStrings("vendor/custom", (try testRow(qualified_value.value, "model")).object.get("value").?.string);
    const unchanged_namespace = try service.set(.profile, .en, "model", .{ .string = "vendor/custom" });
    defer alloc.free(unchanged_namespace);
    var unchanged_namespace_value = try std.json.parseFromSlice(std.json.Value, alloc, unchanged_namespace, .{});
    defer unchanged_namespace_value.deinit();
    try std.testing.expectEqualStrings("vendor/custom", (try testRow(unchanged_namespace_value.value, "model")).object.get("value").?.string);
}

test "host code_llm_model selection saves before publishing without changing the session routing" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const test_env = @import("../shared/test_env.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try @import("../shared/test_fixtures.zig").writeFixtureFile(tmp.dir, ".reirin/settings.json",
        \\{"providers":{"local":{"protocol":"openai-responses","base_url":"https://example.com/v1","auth":{"type":"none"}}},"model":"local/conversation-model","tool_call_mode":"code","custom":true}
    );
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    try environment.put("HOME", root);
    // loadCodeLlmModel reads HOME from the bound connection environment.
    var binding = io_mod.bindEnvironment(&environment);
    defer binding.deinit();
    const service: Service = .{ .alloc = alloc, .workspace_root = root, .environment = &environment };
    const Check = struct {
        fn row(bytes: []const u8, id: []const u8) !std.json.Parsed(std.json.Value) {
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
            errdefer parsed.deinit();
            parsed.value = try testRow(parsed.value, id);
            return parsed;
        }
        fn conversationUnchanged(home: []const u8) !void {
            var saved = try config.loadMergedSettingsFromHome(alloc, home, home);
            defer saved.deinit(alloc);
            try std.testing.expect(saved.provider.?.eql(.named("local")));
            try std.testing.expectEqualStrings("conversation-model", config.defaultModel(&saved, saved.provider.?).?);
        }
    };

    const chosen = try service.set(.profile, .en, "code_llm_model", .{ .string = "local/chosen-model" });
    defer alloc.free(chosen);
    const chosen_row = try Check.row(chosen, "code_llm_model");
    defer chosen_row.deinit();
    try std.testing.expectEqualStrings("local/chosen-model", chosen_row.value.object.get("value").?.string);
    const selected = (try config.loadCodeLlmModel(alloc, root)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings("local/chosen-model", selected);
    try Check.conversationUnchanged(root);

    // A model id without a configured provider prefix routes through the session's provider.
    const bare = try service.set(.profile, .en, "code_llm_model", .{ .string = "vendor/bare-model" });
    defer alloc.free(bare);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var detailed = try config.loadMergedSettingsDetailedFromHome(arena_state.allocator(), root, root);
    defer detailed.deinit(arena_state.allocator());
    var project: catalog.ProjectView = .{};
    const resolved = try service.snapshot(arena_state.allocator(), &environment, &detailed, &project, .en);
    try std.testing.expectEqualStrings("vendor/bare-model", resolved.code_llm_model.?);
    try std.testing.expectEqualStrings("local", resolved.code_llm_model_provider);

    const cleared = try service.set(.profile, .en, "code_llm_model", .null);
    defer alloc.free(cleared);
    const cleared_row = try Check.row(cleared, "code_llm_model");
    defer cleared_row.deinit();
    try std.testing.expectEqualStrings("default", cleared_row.value.object.get("value").?.string);
    try std.testing.expect(try config.loadCodeLlmModel(alloc, root) == null);

    const path = try std.fs.path.join(alloc, &.{ root, ".reirin/settings.json" });
    defer alloc.free(path);
    try std.testing.expectError(error.InvalidParams, service.set(.profile, .en, "code_llm_model", .{ .string = "bad\x01model" }));
    try std.testing.expect(try config.loadCodeLlmModel(alloc, root) == null);

    // The child row is inactive outside code mode.
    const native = try service.set(.profile, .en, "tool_call_mode", .{ .string = "native" });
    defer alloc.free(native);
    try std.testing.expectError(error.PermissionDenied, service.set(.profile, .en, "code_llm_model", .{ .string = "inactive-model" }));
    try std.testing.expect(try config.loadCodeLlmModel(alloc, root) == null);
    const after = try test_env.readAbsoluteFile(alloc, path, 65536);
    defer alloc.free(after);
    try std.testing.expect(std.mem.find(u8, after, "code_llm_model") == null);
    try Check.conversationUnchanged(root);
}

test "host settings boolean and dependent changes preserve unrelated profile bytes on rejection" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try @import("../shared/test_fixtures.zig").writeFixtureFile(tmp.dir, ".reirin/settings.json", "{\"custom\":42,\"language\":\"ja\",\"prompt_correction\":true,\"workspaces\":{\"/other\":{\"computer_native_tools\":\"off\",\"computer_virtual_desktop\":false}}}");
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    try environment.put("HOME", root);
    const service: Service = .{ .alloc = alloc, .workspace_root = root, .environment = &environment };
    inline for (.{"computer_use"}) |id| {
        for ([_]bool{ true, false }) |enabled| {
            const changed = try service.set(.profile, .en, id, .{ .bool = enabled });
            defer alloc.free(changed);
            const value = try std.json.parseFromSlice(std.json.Value, alloc, changed, .{});
            defer value.deinit();
            try std.testing.expectEqualStrings(if (enabled) "on" else "off", (try testRow(value.value, id)).object.get("value").?.string);
            const bytes = try tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(65536));
            defer alloc.free(bytes);
            const saved = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
            defer saved.deinit();
            try std.testing.expectEqual(enabled, saved.value.object.get(id).?.bool);
            try std.testing.expectEqualStrings("ja", saved.value.object.get("language").?.string);
            try std.testing.expect(saved.value.object.get("prompt_correction").?.bool);
            try std.testing.expectEqual(@as(i64, 42), saved.value.object.get("custom").?.integer);
        }
    }
    const before = try tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(65536));
    defer alloc.free(before);
    inline for (.{ "computer_use", "unknown_setting" }) |id| {
        try std.testing.expectError(error.InvalidParams, service.set(.profile, .en, id, .{ .string = "invalid" }));
    }
    const children = [_][]const u8{ "code_language", "snapcompact_overflow", "computer_native_tools", "computer_virtual_desktop" };
    const values = [_][]const u8{ "lua", "drop", "anthropic", "on" };
    for (children, values) |id, value| try std.testing.expectError(error.PermissionDenied, service.set(.profile, .en, id, .{ .string = value }));
    const after = try tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(65536));
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);
    const enabled = try service.set(.profile, .en, "tool_call_mode", .{ .string = "code" });
    defer alloc.free(enabled);
    const child = try service.set(.profile, .en, "code_language", .{ .string = "lua" });
    defer alloc.free(child);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, child, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("lua", (try testRow(parsed.value, "code_language")).object.get("value").?.string);
}

test "host settings compaction trigger rejects invalid numbers without writing and empty resets default" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try @import("../shared/test_fixtures.zig").writeFixtureFile(tmp.dir, ".reirin/settings.json", "{\"custom\":42}");
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    try environment.put("HOME", root);
    const service: Service = .{ .alloc = alloc, .workspace_root = root, .environment = &environment };
    const saved = try service.set(.profile, .en, "compaction_trigger_k", .{ .integer = 120 });
    defer alloc.free(saved);
    const before = try tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(65536));
    defer alloc.free(before);
    for ([_][]const u8{ "invalid", "-1", "0", "4294967296", "1.5" }) |invalid| {
        try std.testing.expectError(error.InvalidParams, service.set(.profile, .en, "compaction_trigger_k", .{ .string = invalid }));
        const after = try tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(65536));
        defer alloc.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
    const reset = try service.set(.profile, .en, "compaction_trigger_k", .{ .string = "" });
    defer alloc.free(reset);
    var settings_value = try config.loadMergedSettingsFromHome(alloc, root, root);
    defer settings_value.deinit(alloc);
    try std.testing.expect(settings_value.compaction_trigger_k == null);
    const bytes = try tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(65536));
    defer alloc.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 42), parsed.value.object.get("custom").?.integer);
    try std.testing.expect(parsed.value.object.get("compaction_trigger_k") == null);
}

test "host computer settings persist every native mode and virtual desktop without changing other workspaces" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try @import("../shared/test_fixtures.zig").writeFixtureFile(tmp.dir, ".reirin/settings.json", "{\"custom\":42,\"computer_use\":true,\"workspaces\":{\"/other\":{\"computer_native_tools\":\"off\",\"computer_virtual_desktop\":false}}}");
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    try environment.put("HOME", root);
    const service: Service = .{ .alloc = alloc, .workspace_root = root, .environment = &environment };
    for ([_][]const u8{ "on", "off" }) |mode| {
        const result = try service.set(.profile, .ja, "computer_native_tools", .{ .string = mode });
        defer alloc.free(result);
        const snapshot_value = try std.json.parseFromSlice(std.json.Value, alloc, result, .{});
        defer snapshot_value.deinit();
        try std.testing.expectEqualStrings(mode, (try testRow(snapshot_value.value, "computer_native_tools")).object.get("value").?.string);
        const bytes = try tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(65536));
        defer alloc.free(bytes);
        const saved = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer saved.deinit();
        try std.testing.expectEqualStrings(mode, saved.value.object.get("computer_native_tools").?.string);
    }
    for ([_]bool{ true, false }) |enabled| {
        const result = try service.set(.profile, .en, "computer_virtual_desktop", .{ .bool = enabled });
        defer alloc.free(result);
        const bytes = try tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(65536));
        defer alloc.free(bytes);
        const saved = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer saved.deinit();
        try std.testing.expectEqual(enabled, saved.value.object.get("computer_virtual_desktop").?.bool);
        try std.testing.expect(saved.value.object.get("computer_use").?.bool);
        try std.testing.expectEqual(@as(i64, 42), saved.value.object.get("custom").?.integer);
        const other = saved.value.object.get("workspaces").?.object.get("/other").?.object;
        try std.testing.expectEqualStrings("off", other.get("computer_native_tools").?.string);
        try std.testing.expect(!other.get("computer_virtual_desktop").?.bool);
    }
    const before = try tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(65536));
    defer alloc.free(before);
    for ([_][]const u8{ "computer_native_tools", "computer_virtual_desktop" }) |id| try std.testing.expectError(error.InvalidParams, service.set(.profile, .en, id, .{ .string = "invalid" }));
    const after = try tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(65536));
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "host telemetry settings publish profile consent only after successful writes" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const telemetry = @import("../telemetry/telemetry.zig");
    const fixture = @import("../shared/test_fixtures.zig").writeFixtureFile;
    const alloc = std.testing.allocator;
    const previous = telemetry.settings();
    defer telemetry.configure(previous);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try fixture(tmp.dir, ".reirin/settings.json", "{}");
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", root);
    const debug = telemetry.overrideDebugForTest(.{ .bench = true });
    defer debug.restore();
    var scope = io_mod.bindEnvironmentWithLogPath(&environment, null);
    defer scope.deinit();
    const service: Service = .{ .alloc = alloc, .workspace_root = root, .environment = &environment };

    telemetry.configure(.{ .enabled = true, .content = true });
    const before = try service.get(.profile, .en);
    defer alloc.free(before);
    const before_value = try std.json.parseFromSlice(std.json.Value, alloc, before, .{});
    defer before_value.deinit();
    try std.testing.expectEqualStrings("off", (try testRow(before_value.value, "telemetry_content")).object.get("value").?.string);
    try std.testing.expectEqual(telemetry.ConsentSettings{ .enabled = true, .content = true }, telemetry.settings());

    const content = try service.set(.profile, .en, "telemetry_content", .{ .bool = true });
    defer alloc.free(content);
    try std.testing.expectEqual(telemetry.ConsentSettings{ .enabled = false, .content = true }, telemetry.settings());

    // An unchanged successful patch republishes the persisted profile, not the
    // daemon's stale cache or a requesting session's effective environment.
    telemetry.configure(.{});
    const unchanged = try service.set(.profile, .en, "telemetry_content", .{ .bool = true });
    defer alloc.free(unchanged);
    try std.testing.expectEqual(telemetry.ConsentSettings{ .enabled = false, .content = true }, telemetry.settings());
    const reset_content = try service.set(.profile, .en, "telemetry_content", .{ .bool = false });
    defer alloc.free(reset_content);
    try std.testing.expectEqual(telemetry.ConsentSettings{ .enabled = false, .content = false }, telemetry.settings());

    try fixture(tmp.dir, ".reirin/settings.json", "{broken");
    try std.testing.expectError(error.InvalidSettingsFormat, service.set(.profile, .en, "telemetry_content", .{ .bool = true }));
    try std.testing.expectEqual(telemetry.ConsentSettings{ .enabled = false, .content = false }, telemetry.settings());
    const retained = try tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(4096));
    defer alloc.free(retained);
    try std.testing.expectEqualStrings("{broken", retained);
}

test "host full access acknowledgement persists once in its resolved profile without caching or changing permission mode" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const fixture = @import("../shared/test_fixtures.zig").writeFixtureFile;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try tmp.dir.createDirPath(std.testing.io, "other/.reirin");
    try fixture(tmp.dir, ".reirin/settings.json", "{\"permission_mode\":\"auto\",\"yolo_acknowledged\":false,\"future\":{\"keep\":true}}");
    try fixture(tmp.dir, "other/.reirin/settings.json", "{\"yolo_acknowledged\":false}");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const other_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "other");
    defer alloc.free(other_home);
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    try environment.put("HOME", other_home);
    const service = Service{ .alloc = alloc, .workspace_root = root, .home_dir = root, .environment = &environment };
    try std.testing.expect(!try service.fullAccessAcknowledged());
    const result = try service.acknowledgeFullAccess(.en);
    defer if (result.message) |message| alloc.free(message);
    try std.testing.expect(result.acknowledged);
    try std.testing.expect(result.message == null);
    const bytes = try tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(65536));
    defer alloc.free(bytes);
    const persisted = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer persisted.deinit();
    try std.testing.expect(persisted.value.object.get("yolo_acknowledged").?.bool);
    try std.testing.expectEqualStrings("auto", persisted.value.object.get("permission_mode").?.string);
    try std.testing.expect(persisted.value.object.get("future").?.object.get("keep").?.bool);
    const repeated = try service.acknowledgeFullAccess(.ja);
    defer if (repeated.message) |message| alloc.free(message);
    try std.testing.expect(repeated.acknowledged and repeated.message == null);
    const unchanged = try tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(65536));
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings(bytes, unchanged);
    try std.testing.expect(try service.fullAccessAcknowledged());
    const other = Service{ .alloc = alloc, .workspace_root = root, .environment = &environment };
    try std.testing.expect(!try other.fullAccessAcknowledged());
    try std.testing.expectEqualStrings(other_home, environment.get("HOME").?);
    try fixture(tmp.dir, ".reirin/settings.json", "{\"yolo_acknowledged\":false}");
    try std.testing.expect(!try service.fullAccessAcknowledged());
    try std.testing.expectError(error.InvalidParams, service.set(.profile, .en, "yolo_acknowledged", .{ .bool = true }));
    try std.testing.expectError(error.InvalidParams, service.set(.profile, .en, "full_access_acknowledged", .{ .bool = true }));
}

test "host provider form rejects every invalid field, then saves, lists and rekeys without echoing keys" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try @import("../shared/test_fixtures.zig").writeFixtureFile(tmp.dir, ".reirin/settings.json", "{\"providers\":{\"local\":{\"protocol\":\"openai-responses\",\"base_url\":\"http://localhost:1/v1\",\"auth\":{\"type\":\"none\"}}}}");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    try environment.put("HOME", root);
    const service = Service{ .alloc = alloc, .workspace_root = root, .home_dir = root, .environment = &environment };

    const rejected = try service.addProvider(.en, .{ .name = "local", .protocol = "openai-responses", .base_url = "http://example.com", .auth = "bearer", .api_key = "" });
    defer alloc.free(rejected);
    var rejected_value = try std.json.parseFromSlice(std.json.Value, alloc, rejected, .{});
    defer rejected_value.deinit();
    const errors = rejected_value.value.object.get("errors").?.object;
    try std.testing.expect(!rejected_value.value.object.get("added").?.bool);
    for ([_][]const u8{ "name", "base_url", "api_key" }) |name| try std.testing.expect(errors.get(name).?.string.len > 0);
    try std.testing.expect(errors.get("model") == null and errors.get("protocol") == null);

    const key = "sk-desktop-form-1234567890";
    var store = try @import("../config/settings_store.zig").Store.initFromHome(alloc, root, .writable);
    defer store.deinit(alloc);
    _ = try store.addProvider(alloc, .{ .id = "remote", .protocol = .@"anthropic-messages", .base_url = "https://example.com/v1/", .auth = .x_api_key, .model = "m" });
    const rekeyed = try service.setProviderKey(.en, "remote", key);
    defer alloc.free(rekeyed);
    try std.testing.expectEqualStrings("{\"added\":true,\"id\":\"remote\"}", rekeyed);

    const listed = try service.providerList();
    defer alloc.free(listed);
    try std.testing.expect(std.mem.find(u8, listed, key) == null);
    var list_value = try std.json.parseFromSlice(std.json.Value, alloc, listed, .{});
    defer list_value.deinit();
    const entries = list_value.value.object.get("providers").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("not_required", entries[0].object.get("credential").?.string);
    try std.testing.expectEqualStrings("remote", entries[1].object.get("id").?.string);
    try std.testing.expectEqualStrings("x-api-key", entries[1].object.get("auth").?.string);
    try std.testing.expectEqualStrings("ready", entries[1].object.get("credential").?.string);
    try std.testing.expectEqualStrings("https://example.com", entries[1].object.get("base_url").?.string);
    try std.testing.expectEqualStrings("m", entries[1].object.get("default_model").?.string);

    const bad_key = try service.setProviderKey(.en, "remote", "has space");
    defer alloc.free(bad_key);
    try std.testing.expect(std.mem.find(u8, bad_key, "\"api_key\"") != null);
    try std.testing.expectError(error.InvalidParams, service.setProviderKey(.en, "local", "unused-key"));
}

test "host full access acknowledgement fails without persisting settings when HOME is unset" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    const service = Service{ .alloc = alloc, .workspace_root = root, .environment = &environment };
    const result = try service.acknowledgeFullAccess(.en);
    defer if (result.message) |message| alloc.free(message);
    try std.testing.expect(!result.acknowledged);
    try std.testing.expect(!try service.fullAccessAcknowledged());
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(std.testing.io, ".reirin/settings.json", .{}));
}

test "restricted full access acknowledgement never reads or writes a native profile" {
    const alloc = std.testing.allocator;
    const fixture = @import("../shared/test_fixtures.zig").writeFixtureFile;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    const original = "{\"yolo_acknowledged\":true,\"permission_mode\":\"full-access\"}";
    try fixture(tmp.dir, ".reirin/settings.json", original);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    try environment.put("HOME", root);
    const service = Service{ .alloc = alloc, .workspace_root = root, .home_dir = root, .environment = &environment, .browser_terminal = true };
    try std.testing.expect(!try service.fullAccessAcknowledged());
    const result = try service.acknowledgeFullAccess(.zh);
    defer if (result.message) |message| alloc.free(message);
    try std.testing.expect(!result.acknowledged);
    const retained = try tmp.dir.readFileAlloc(std.testing.io, ".reirin/settings.json", alloc, .limited(4096));
    defer alloc.free(retained);
    try std.testing.expectEqualStrings(original, retained);
}

test "host profile settings list configured providers in settings order and project settings omit them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try @import("../shared/test_fixtures.zig").writeFixtureFile(tmp.dir, ".reirin/settings.json",
        \\{"provider":"zeta","providers":{"zeta":{"protocol":"openai-responses","base_url":"http://localhost:1/v1","auth":{"type":"none"}},"alpha":{"protocol":"openai-responses","base_url":"http://localhost:2/v1","auth":{"type":"none"}},"mid":{"protocol":"openai-responses","base_url":"http://localhost:3/v1","auth":{"type":"none"}}}}
    );
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", root);
    const service: Service = .{ .alloc = alloc, .workspace_root = root, .environment = &environment };
    const profile = try service.get(.profile, .en);
    defer alloc.free(profile);
    var profile_value = try std.json.parseFromSlice(std.json.Value, alloc, profile, .{});
    defer profile_value.deinit();
    const ids = profile_value.value.object.get("providers").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), ids.len);
    for ([_][]const u8{ "zeta", "alpha", "mid" }, ids) |expected, id| try std.testing.expectEqualStrings(expected, id.string);
    const project = try service.get(.project, .en);
    defer alloc.free(project);
    var project_value = try std.json.parseFromSlice(std.json.Value, alloc, project, .{});
    defer project_value.deinit();
    try std.testing.expect(project_value.value.object.get("providers") == null);

    try @import("../shared/test_fixtures.zig").writeFixtureFile(tmp.dir, ".reirin/settings.json", "{}");
    const empty = try service.get(.profile, .en);
    defer alloc.free(empty);
    var empty_value = try std.json.parseFromSlice(std.json.Value, alloc, empty, .{});
    defer empty_value.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty_value.value.object.get("providers").?.array.items.len);
}

test "host profile announcement resolves effective presentation and sends only real changes" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try @import("../shared/test_fixtures.zig").writeFixtureFile(tmp.dir, ".reirin/settings.json", "{\"theme\":\"light\"}");
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", root);
    const Sink = struct {
        events: std.ArrayList([]u8) = .empty,
        fn send(raw: *anyopaque, event: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.events.append(std.testing.allocator, std.testing.allocator.dupe(u8, event) catch unreachable) catch unreachable;
        }
    };
    var sink: Sink = .{};
    defer {
        for (sink.events.items) |event| alloc.free(event);
        sink.events.deinit(alloc);
    }
    const service: Service = .{ .alloc = alloc, .workspace_root = root, .environment = &environment };
    const initial = try service.profile();
    try std.testing.expectEqual(Profile{ .language = .auto, .animations = .full, .theme_hint = .light }, initial);

    const written = try service.set(.profile, .en, "language", .{ .string = "zh" });
    alloc.free(written);
    try announceProfile(alloc, initial, try service.profile(), &sink, Sink.send);
    try std.testing.expectEqual(@as(usize, 1), sink.events.items.len);
    try std.testing.expectEqualStrings("{\"type\":\"profile_changed\",\"language\":\"zh\",\"animations\":\"full\",\"theme_hint\":\"light\"}", sink.events.items[0]);
    // Rewriting the same value announces nothing.
    const zh = try service.profile();
    try announceProfile(alloc, zh, try service.profile(), &sink, Sink.send);
    try std.testing.expectEqual(@as(usize, 1), sink.events.items.len);

    const animations = try service.set(.profile, .en, "animations", .{ .string = "off" });
    alloc.free(animations);
    try std.testing.expectEqual(Profile{ .language = .zh, .animations = .off, .theme_hint = .light }, try service.profile());
    try std.testing.expect(affectsProfile("language") and affectsProfile("animations") and !affectsProfile("model"));
}
