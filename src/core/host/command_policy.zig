const std = @import("std");
const SessionHost = @import("session_host.zig").SessionHost;
const commands = @import("commands.zig");
const interactions = @import("interactions.zig");
const SlashKind = @import("../slash_commands/command_specs.zig").SlashKind;
const tool_surface = @import("engine/tool_call_presentation.zig");
const config = @import("../config/config_runtime.zig");
const settings_store = @import("../config/settings_store.zig");
const settings = @import("settings.zig");
const i18n = @import("../i18n/i18n.zig");
const messages = @import("../i18n/messages/app_commands.zig");
const localized = @import("../i18n/localized_text.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const output = @import("../output/output_contracts.zig");
const permissions = @import("../permissions/permissions.zig");
const saved_policy = @import("../permissions/session_permission_state.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const tool_mcp = @import("../tooling/tool_mcp_runtime.zig");
const mcp_runtime = @import("../mcp/mcp_runtime.zig");
const Allocator = std.mem.Allocator;

const Pending = struct {
    interaction: interactions.PendingInteraction,
    event: saved_policy.OwnedConfirmedRuleEvent,
};

/// Only confirmation state lives here. The session runtime remains the sole
/// owner of policy; neither opening nor rejecting a confirmation grants access.
pub const State = struct {
    pending: ?Pending = null,

    pub fn deinit(self: *State, alloc: Allocator) void {
        if (self.pending) |*pending| {
            pending.interaction.cancel();
            pending.event.deinit(alloc);
        }
        self.* = .{};
    }
};

/// Outcome allocations belong to alloc; pending confirmation data belongs to
/// host.alloc and survives both the request arena and client disconnection.
pub fn execute(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, kind: SlashKind, args: []const u8) !commands.Outcome {
    var binding = host.environment.bind();
    defer binding.deinit();
    const active = host.state() orelse return error.SessionNotFound;
    const raw = std.mem.trim(u8, args, " \t\r\n");
    switch (kind) {
        .permissions => {
            if (raw.len == 0) return permissionsSnapshot(host, alloc, locale);
            if (config.parsePermissionMode(raw)) |mode| {
                try selectMode(host, mode, false);
                if (mode == .full_access) return .{ .notice = .{ .text = messages.text(locale, .mode_full_access), .level = .warning } };
                return .{ .text = if (mode == .ask) messages.text(locale, .mode_ask) else messages.text(locale, .mode_auto) };
            }
            if (std.ascii.eqlIgnoreCase(raw, "reset")) {
                try selectMode(host, .ask, true);
                return .{ .text = messages.text(locale, .permissions_reset) };
            }
            const action = splitWord(raw).?;
            if (std.ascii.eqlIgnoreCase(action.word, "remember") or std.ascii.eqlIgnoreCase(action.word, "revoke")) {
                return manageSavedRule(host, alloc, locale, action);
            }
            return rejectedNotice(messages.text(locale, .permissions_usage));
        },
        .allowlist => return allowlist(host, alloc, locale, active.workspace_root, raw),
        else => return error.InvalidParams,
    }
}

fn selectMode(host: *SessionHost, mode: types.PermissionMode, reset: bool) !void {
    // Native policy commits before authority changes. Terminal mode storage is
    // the optional SDK configStore, never a native profile settings file.
    if (!host.runtime.cfg.browser_terminal) {
        var store = try settings_store.Store.initFromHome(host.alloc, try home(host), .writable);
        defer store.deinit(host.alloc);
        _ = try store.applyUserPatch(host.alloc, .{ .permission_mode = mode });
    }
    // This session keeps its explicit selection as the profile change propagates.
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    host.chosen_permission_mode = mode;
    host.dispatch_mutex.unlock(io_mod.getIo());
    try applyMode(host, mode, reset);
    if (host.runtime.cfg.browser_terminal) return;
    if (host.setting_changed_fn) |notify| try notify(host.new_session_context.?, host, "permission_mode");
}

/// Changes live authority after the preference committed. It applies at once,
/// even mid-turn: a running turn resolves its permission mode per tool call.
pub fn applyMode(host: *SessionHost, mode: types.PermissionMode, reset: bool) !void {
    const active = host.state() orelse return error.SessionNotFound;
    var accepted_mode: ?[]const u8 = null;
    host.runtime.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    active.permission_mode = mode;
    host.runtime.permission_mode = mode;
    if (host.runtime.cfg.browser_terminal) for (host.runtime.cfg.mode_registry.modes) |registered| {
        if (registered.permission_mode == mode) {
            active.mode = registered.id;
            accepted_mode = registered.id;
            break;
        }
    };
    if (reset) {
        types.freePermissionGrantSlice(host.alloc, active.session_grants);
        active.session_grants = &.{};
    }
    host.runtime.subagent_authority_mutex.unlock(io_mod.getIo());
    host.runtime.worker.syncQueuedPromptPermissionSnapshot(.{ .mode = mode });
    if (reset) try host.runtime.worker.syncQueuedPromptPermissionState(std.heap.c_allocator, &.{}, .{ .mode = mode });
    if (accepted_mode) |id| @import("restricted.zig").persistAccepted("mode", id);
    try host.publishConfig();
}

fn home(host: *SessionHost) ![]const u8 {
    return host.runtime.cfg.home_override orelse host.environment.map().get("HOME") orelse error.HomeNotSet;
}

/// Config events and command snapshots read the same resolved profile value.
pub fn fullAccessAcknowledged(host: *SessionHost, alloc: Allocator) !bool {
    const active = host.state() orelse return error.SessionNotFound;
    return (settings.Service{
        .alloc = alloc,
        .workspace_root = active.workspace_root,
        .home_dir = host.runtime.cfg.home_override,
        .environment = host.environment.map(),
        .browser_terminal = host.runtime.cfg.browser_terminal,
    }).fullAccessAcknowledged();
}

fn loadSettings(host: *SessionHost, alloc: Allocator) !config.DetailedSettings {
    var detailed = try config.loadMergedSettingsDetailedFromHome(
        alloc,
        host.runtime.cfg.home_override orelse host.environment.map().get("HOME"),
        (host.state() orelse return error.SessionNotFound).workspace_root,
    );
    errdefer detailed.deinit(alloc);
    // Do not interpret an unreadable profile as an empty (and less restrictive)
    // policy. This is the same post-commit resolution boundary as core commands.
    for (detailed.diagnostics) |diagnostic| {
        if (diagnostic.layer != .user) continue;
        switch (diagnostic.cause) {
            .malformed_settings, .invalid_context_limits, .invalid_additional_directories => return error.InvalidSettingsFormat,
            .settings_too_large => return error.SettingsPrimaryTooLarge,
            .durable_path_unsafe => return error.DurablePathUnsafe,
            .private_state_permissions_unsupported => return error.PrivateStatePermissionsUnsupported,
            .invalid_model_id => return error.InvalidModelValue,
            else => {},
        }
    }
    return detailed;
}

fn replaceRules(host: *SessionHost, detailed: *config.DetailedSettings) !void {
    const active = host.state() orelse return error.SessionNotFound;
    // The loader uses the host allocator so the runtime can take its winner
    // without copying. ActiveSession borrows the runtime's configured rules.
    host.runtime.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer host.runtime.subagent_authority_mutex.unlock(io_mod.getIo());
    host.runtime.permission_rules.deinit(host.alloc);
    host.runtime.permission_rules = detailed.settings.permission_rules;
    detailed.settings.permission_rules = .{};
    detailed.settings.has_permission_rules = false;
    active.permission_rules = host.runtime.permission_rules;
}

fn permissionsSnapshot(host: *SessionHost, alloc: Allocator, locale: i18n.Locale) !commands.Outcome {
    const active = host.state() orelse return error.SessionNotFound;
    var saved = try active.session_rt.snapshotPermissionState(alloc);
    defer saved.deinit(alloc);
    const acknowledged = try fullAccessAcknowledged(host, alloc);
    host.runtime.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer host.runtime.subagent_authority_mutex.unlock(io_mod.getIo());
    const snapshot: output.PermissionsSnapshot = .{
        .locale = locale,
        .workspace_root = active.workspace_root,
        .mode = active.permission_mode,
        .full_access_acknowledged = acknowledged,
        .grants = active.session_grants,
        .rules = active.permission_rules,
        .saved_rules = saved,
        .include_command_usage = true,
    };
    var outcome = try commands.snapshotOutcome(alloc, "permissions", snapshot);
    outcome.snapshot.follow_up_text = try snapshot.renderSavedRulesInteractiveBody(alloc);
    return outcome;
}

/// Usage and rejected arguments carry main's error tone.
fn rejectedNotice(text: []const u8) commands.Outcome {
    return .{ .notice = .{ .text = text, .level = .@"error" } };
}

const View = enum { effective, local, user };
const Word = struct { word: []const u8, rest: []const u8 };

fn splitWord(value: []const u8) ?Word {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return null;
    const end = std.mem.findAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
    return .{ .word = trimmed[0..end], .rest = std.mem.trim(u8, trimmed[end..], " \t\r\n") };
}

fn parseView(value: []const u8) ?View {
    if (value.len == 0 or std.ascii.eqlIgnoreCase(value, "effective")) return .effective;
    if (std.ascii.eqlIgnoreCase(value, "local")) return .local;
    if (std.ascii.eqlIgnoreCase(value, "user")) return .user;
    return null;
}

fn allowlist(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, workspace_root: []const u8, raw: []const u8) !commands.Outcome {
    const first = splitWord(raw) orelse return allowlistSnapshot(host, alloc, locale, .effective);
    if (std.ascii.eqlIgnoreCase(first.word, "view")) {
        const view = parseView(first.rest) orelse return rejectedNotice(messages.text(locale, .allowlist_usage));
        return allowlistSnapshot(host, alloc, locale, view);
    }
    var scope: config.PermissionScope = .local;
    var action = first;
    if (std.ascii.eqlIgnoreCase(first.word, "user") or std.ascii.eqlIgnoreCase(first.word, "local")) {
        scope = if (std.ascii.eqlIgnoreCase(first.word, "user")) .user else .local;
        action = splitWord(first.rest) orelse return rejectedNotice(messages.text(locale, .allowlist_usage));
    }
    const patch: settings_store.PermissionPatch = if (std.ascii.eqlIgnoreCase(action.word, "reset")) .{
        .reset = parseReset(action.rest) orelse return rejectedNotice(messages.text(locale, .allowlist_reset_usage)),
    } else blk: {
        const add = std.ascii.eqlIgnoreCase(action.word, "add");
        if (!add and !std.ascii.eqlIgnoreCase(action.word, "remove")) return rejectedNotice(messages.text(locale, .allowlist_usage));
        const target = (try parseTarget(alloc, tool_surface.activeToolRegistry(&host.runtime), action.rest)) orelse
            return rejectedNotice(if (add) messages.text(locale, .allowlist_add_usage) else messages.text(locale, .allowlist_remove_usage));
        break :blk if (add) .{ .add = .{ .category = target.category, .pattern = target.pattern, .action = .allow } } else .{
            .remove = .{ .category = target.category, .pattern = target.pattern },
        };
    };
    defer switch (patch) {
        .add => |target| if (std.mem.eql(u8, target.category, permissions.web_fetch_permission)) alloc.free(target.pattern),
        .remove => |target| if (std.mem.eql(u8, target.category, permissions.web_fetch_permission)) alloc.free(target.pattern),
        .reset => {},
    };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const scope_label = permissionScopeLabel(scope);
    // A failed write reports its explicit scope and error, as the in-process command did.
    const committed = commitPermissionPatch(host, alloc, scope, workspace_root, patch) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            const args = .{ scope_label, @errorName(err) };
            const message = switch (patch) {
                .add => try localized.formatTuple(arena, .app_commands, "allowlist_add_failed", args),
                .remove => try localized.formatTuple(arena, .app_commands, "allowlist_remove_failed", args),
                .reset => try localized.formatTuple(arena, .app_commands, "allowlist_reset_failed", args),
            };
            return .{ .text = try message.render(alloc, locale) };
        },
    };
    const removed: usize = switch (committed) {
        .unchanged => 0,
        .committed => |value| value.permission_rules_removed,
    };
    // The rule is saved; an unreadable post-commit profile leaves the effective source unknown.
    var detailed = loadSettings(host, host.alloc) catch |err| switch (err) {
        error.OutOfMemory, error.SessionNotFound => return err,
        else => {
            const message = switch (patch) {
                .reset => |reset| try localized.formatTuple(arena, .app_commands, "allowlist_reset_unknown", .{ localized.text(.app_commands, @tagName(reset)), removed, pluralSuffix(removed), scope_label, @errorName(err) }),
                .remove => if (committed == .unchanged)
                    try allowlistChange(arena, .no_match, patch, scope, null)
                else
                    try allowlistChange(arena, .removed, patch, scope, try localized.formatTuple(arena, .app_commands, "saved_reload_failed", .{@errorName(err)})),
                .add => try allowlistChange(arena, .added, patch, scope, try localized.formatTuple(arena, .app_commands, "saved_reload_failed", .{@errorName(err)})),
            };
            return .{ .text = try message.render(alloc, locale) };
        },
    };
    defer detailed.deinit(host.alloc);
    try replaceRules(host, &detailed);
    const shadow = permissionShadowLabel(detailed.permission_sources, scope);
    const message = switch (patch) {
        .reset => |reset| try localized.formatTuple(arena, .app_commands, "allowlist_reset", .{
            localized.text(.app_commands, @tagName(reset)),
            removed,
            pluralSuffix(removed),
            scope_label,
            if (shadow != null) localized.text(.app_commands, "user_rules_shadowed_suffix") else localized.LocalizedText{ .literal = "" },
            shadow orelse localized.LocalizedText{ .literal = "" },
        }),
        .remove => if (committed == .unchanged)
            try allowlistChange(arena, .no_match, patch, scope, null)
        else
            try allowlistChange(arena, .removed, patch, scope, if (shadow) |label| try localized.formatTuple(arena, .app_commands, "user_rules_shadowed", .{label}) else null),
        .add => try allowlistChange(arena, .added, patch, scope, if (shadow) |label| try localized.formatTuple(arena, .app_commands, "user_rules_shadowed", .{label}) else null),
    };
    // Reload the effective winner even when editing a shadowed user rule. The
    // snapshot shows that scope without ever installing it as session authority.
    return allowlistOutcome(host, alloc, locale, &detailed, if (scope == .local) .local else .user, try message.render(alloc, locale));
}

fn commitPermissionPatch(host: *SessionHost, alloc: Allocator, scope: config.PermissionScope, workspace_root: []const u8, patch: settings_store.PermissionPatch) !settings_store.CommitOutcome {
    var store = try settings_store.Store.initFromHome(alloc, try home(host), .writable);
    defer store.deinit(alloc);
    return store.applyPermissionPatch(alloc, .{
        .scope = scope,
        .workspace_root = if (scope == .local) workspace_root else null,
        .patch = patch,
    });
}

fn allowlistSnapshot(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, view: View) !commands.Outcome {
    var detailed = loadSettings(host, host.alloc) catch |err| switch (err) {
        error.OutOfMemory, error.SessionNotFound => return err,
        else => return .{ .text = try (localized.LocalizedText{ .catalog = .{ .catalog = .app_commands, .id = "settings_load_failed", .args = &.{.{ .string = @errorName(err) }} } }).render(alloc, locale) },
    };
    defer detailed.deinit(host.alloc);
    try replaceRules(host, &detailed);
    return allowlistOutcome(host, alloc, locale, &detailed, view, null);
}

/// `text` replaces the rendered rule view, as a mutation reports its change.
fn allowlistOutcome(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, detailed: *const config.DetailedSettings, view: View, text: ?[]const u8) !commands.Outcome {
    const active = host.state() orelse return error.SessionNotFound;
    host.runtime.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer host.runtime.subagent_authority_mutex.unlock(io_mod.getIo());
    const rules = switch (view) {
        .effective => host.runtime.permission_rules,
        .local => detailed.permission_sources.local,
        .user => detailed.permission_sources.user,
    };
    const json = try (output.PermissionsSnapshot{
        .locale = locale,
        .workspace_root = active.workspace_root,
        .mode = active.permission_mode,
        .full_access_acknowledged = if (host.runtime.cfg.browser_terminal or @import("../hosts/target.zig").is_wasm) false else detailed.settings.yolo_acknowledged orelse false,
        .grants = active.session_grants,
        .rules = rules,
        .rules_view = @tagName(view),
        .user_shadowed_by_local = detailed.permission_sources.user_shadowed_by_local,
    }).renderJson(alloc);
    errdefer alloc.free(json);
    // The rule view, not the /permissions body, is the human text of /allowlist.
    const human = text orelse view_text: {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const body = try allowlistViewText(arena_state.allocator(), view, detailed.permission_sources, rules.rules);
        const rendered = try body.render(alloc, locale);
        break :view_text std.mem.trimEnd(u8, rendered, "\n");
    };
    return .{ .snapshot = .{ .snapshot_type = "permissions", .json = json, .text = human } };
}

fn allowlistViewText(arena: Allocator, view: View, views: config.PermissionSourceViews, rules: []const types.PermissionRule) !localized.LocalizedText {
    var parts: std.ArrayList(localized.LocalizedText) = .empty;
    const shadow = if (view == .effective or view == .user) permissionShadowLabel(views, .user) else null;
    const warnings = permissions.webFetchRuleWarningCount(rules);
    if (hasAllowlistRules(rules)) {
        // As in main, the rule table starts below the notice's domain label.
        try parts.append(arena, .{ .literal = "\n" });
        try parts.append(arena, localized.text(.app_commands, switch (view) {
            .effective => "allowlist_title_effective",
            .local => "allowlist_title_local",
            .user => "allowlist_title_user",
        }));
        try parts.append(arena, .{ .literal = "\n" });
        try parts.append(arena, try allowlistRows(arena, rules));
    } else {
        try parts.append(arena, localized.text(.app_commands, switch (view) {
            .effective => "allowlist_none_effective",
            .local => "allowlist_none_local",
            .user => "allowlist_none_user",
        }));
        if (shadow != null or warnings > 0) try parts.append(arena, .{ .literal = "\n" });
    }
    if (shadow) |label| try parts.append(arena, try localized.formatTuple(arena, .app_commands, "user_rules_shadowed_line", .{label}));
    if (warnings > 0) try parts.append(arena, try localized.formatTuple(arena, .app_commands, "web_fetch_malformed", .{ warnings, pluralSuffix(warnings) }));
    return .{ .concat = parts.items };
}

const AllowlistDisplayKind = enum { tool, command, url, web_fetch_domain };
const AllowlistRuleGroup = struct { kind: AllowlistDisplayKind, name: []const u8 };

/// One row per rule under its category label; later rules of a category
/// continue on rows with an empty label. Patterns are shown whole.
fn allowlistRows(arena: Allocator, rules: []const types.PermissionRule) !localized.LocalizedText {
    var rows: std.ArrayList(localized.Row) = .empty;
    for ([_]AllowlistDisplayKind{ .tool, .command, .url, .web_fetch_domain }) |kind| {
        var label = localized.text(.app_commands, switch (kind) {
            .tool => "allowlist_row_tools",
            .command => "allowlist_row_commands",
            .url => "allowlist_row_urls",
            .web_fetch_domain => "allowlist_row_web_fetch_domains",
        });
        for (rules, 0..) |rule, index| {
            if (!allowlistRuleDisplayable(rule)) continue;
            const group = allowlistRuleGroup(rule);
            if (group.kind != kind) continue;
            // Tool rules stay grouped by tool, in first-seen order.
            if (allowlistGroupSeen(rules[0..index], group)) continue;
            for (rules) |member| {
                if (!allowlistRuleDisplayable(member)) continue;
                if (!sameAllowlistGroup(allowlistRuleGroup(member), group)) continue;
                const pattern = try allowlistPattern(arena, group, member.pattern);
                try rows.append(arena, .{ .label = label, .value = if (group.kind == .tool) .{ .concat = try arena.dupe(localized.LocalizedText, &.{
                    .{ .literal = try terminalSafe(arena, group.name) },
                    .{ .literal = "  " },
                    pattern,
                }) } else pattern });
                label = .{ .literal = "" };
            }
        }
    }
    return .{ .rows = rows.items };
}

fn terminalSafe(arena: Allocator, raw: []const u8) ![]const u8 {
    return (try text_utils.encodeTerminalSafe(arena, raw, std.math.maxInt(usize))).bytes;
}

fn allowlistPattern(arena: Allocator, group: AllowlistRuleGroup, pattern: []const u8) !localized.LocalizedText {
    if (group.kind == .tool and std.mem.eql(u8, pattern, "*") and isWorkspacePathToolPermission(group.name)) {
        return localized.text(.app_commands, "workspace_pattern");
    }
    // Quotes mark where each rule opens and closes when a long one wraps.
    return localized.formatTuple(arena, .app_commands, "allowlist_quoted_pattern", .{try terminalSafe(arena, pattern)});
}

fn isWorkspacePathToolPermission(permission: []const u8) bool {
    for ([_][]const u8{ "edit", "read", "glob", "grep" }) |path_permission| {
        if (std.mem.eql(u8, permission, path_permission)) return true;
    }
    return false;
}

fn hasAllowlistRules(rules: []const types.PermissionRule) bool {
    for (rules) |rule| {
        if (allowlistRuleDisplayable(rule)) return true;
    }
    return false;
}

fn allowlistGroupSeen(rules: []const types.PermissionRule, group: AllowlistRuleGroup) bool {
    for (rules) |rule| {
        if (!allowlistRuleDisplayable(rule)) continue;
        if (sameAllowlistGroup(allowlistRuleGroup(rule), group)) return true;
    }
    return false;
}

fn allowlistRuleGroup(rule: types.PermissionRule) AllowlistRuleGroup {
    if (std.mem.eql(u8, rule.permission, "bash")) return .{ .kind = .command, .name = "command" };
    if (std.mem.eql(u8, rule.permission, "url")) return .{ .kind = .url, .name = "url" };
    if (std.mem.eql(u8, rule.permission, permissions.web_fetch_permission)) return .{ .kind = .web_fetch_domain, .name = "web-fetch-domain" };
    return .{ .kind = .tool, .name = rule.permission };
}

fn allowlistRuleDisplayable(rule: types.PermissionRule) bool {
    if (rule.action != .allow) return false;
    if (std.mem.eql(u8, rule.permission, permissions.web_fetch_permission)) {
        return permissions.isCanonicalWebFetchDomainPattern(rule.pattern);
    }
    return true;
}

fn sameAllowlistGroup(a: AllowlistRuleGroup, b: AllowlistRuleGroup) bool {
    return a.kind == b.kind and std.mem.eql(u8, a.name, b.name);
}

const AllowlistChange = enum { added, removed, no_match };

fn allowlistChange(arena: Allocator, change: AllowlistChange, patch: settings_store.PermissionPatch, scope: config.PermissionScope, detail: ?localized.LocalizedText) !localized.LocalizedText {
    const target: Target = switch (patch) {
        .add => |value| .{ .category = value.category, .pattern = value.pattern },
        .remove => |value| .{ .category = value.category, .pattern = value.pattern },
        .reset => unreachable,
    };
    const category = target.category;
    const pattern = try terminalSafe(arena, target.pattern);
    const rule = if (std.mem.eql(u8, category, "bash"))
        try localized.formatTuple(arena, .app_commands, "allowlist_command", .{pattern})
    else if (std.mem.eql(u8, category, "url"))
        try localized.formatTuple(arena, .app_commands, "allowlist_url", .{pattern})
    else if (std.mem.eql(u8, category, permissions.web_fetch_permission))
        try localized.formatTuple(arena, .app_commands, "allowlist_web_fetch_domain", .{pattern})
    else
        try localized.formatTuple(arena, .app_commands, "allowlist_tool", .{ category, pattern });
    const args = .{ rule, permissionScopeLabel(scope) };
    const message = switch (change) {
        .added => try localized.formatTuple(arena, .app_commands, "allowlist_added", args),
        .removed => try localized.formatTuple(arena, .app_commands, "allowlist_removed", args),
        .no_match => try localized.formatTuple(arena, .app_commands, "allowlist_no_match", args),
    };
    const suffix = detail orelse return message;
    return .{ .concat = try arena.dupe(localized.LocalizedText, &.{ message, .{ .literal = "; " }, suffix }) };
}

/// `local` rules live under the workspace's entry in the profile settings, so
/// notices call that place user settings for this workspace, never a project file.
fn permissionScopeLabel(scope: config.PermissionScope) localized.LocalizedText {
    return localized.text(.app_commands, switch (scope) {
        .user => "scope_user_settings",
        .local => "scope_workspace_settings",
    });
}

fn permissionShadowLabel(views: config.PermissionSourceViews, scope: config.PermissionScope) ?localized.LocalizedText {
    if (scope != .user or views.user.rules.len == 0 or !views.user_shadowed_by_local) return null;
    return localized.text(.app_commands, "scope_workspace_settings");
}

fn pluralSuffix(count: usize) localized.LocalizedText {
    return if (count == 1) .{ .literal = "" } else localized.text(.app_commands, "plural_suffix");
}

const Target = struct { category: []const u8, pattern: []const u8 };

fn parseTarget(alloc: Allocator, registry: tool_dispatch.Registry, raw: []const u8) !?Target {
    const kind = splitWord(raw) orelse return null;
    const pattern = quotedOrRest(kind.rest) orelse return null;
    if (std.ascii.eqlIgnoreCase(kind.word, "command")) return .{ .category = "bash", .pattern = pattern };
    if (std.ascii.eqlIgnoreCase(kind.word, "url")) return .{ .category = "url", .pattern = pattern };
    if (std.ascii.eqlIgnoreCase(kind.word, "web-fetch-domain")) {
        const domain = permissions.canonicalWebFetchDomainPattern(alloc, pattern) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        return .{ .category = permissions.web_fetch_permission, .pattern = domain };
    }
    if (std.ascii.eqlIgnoreCase(kind.word, "tool")) {
        // web_fetch is domain-scoped; a broad tool allow is deliberately absent.
        if (std.mem.eql(u8, pattern, permissions.web_fetch_permission)) return null;
        if (registry.lookup(pattern) == null) {
            var known = false;
            for ([_][]const u8{ "edit", "read", "glob", "grep", "skill", permissions.web_search_permission }) |category| {
                if (std.mem.eql(u8, category, pattern)) known = true;
            }
            if (!known) return null;
        }
        return .{ .category = permissions.permissionNameForTool(pattern), .pattern = "*" };
    }
    return null;
}

fn quotedOrRest(value: []const u8) ?[]const u8 {
    if (value.len == 0) return null;
    if (value[0] != '"') return value;
    const close = std.mem.findScalarPos(u8, value, 1, '"') orelse return null;
    if (close == 1 or std.mem.trim(u8, value[close + 1 ..], " \t\r\n").len != 0) return null;
    return value[1..close];
}

fn parseReset(value: []const u8) ?config.AllowlistResetScope {
    if (std.ascii.eqlIgnoreCase(value, "all")) return .all;
    if (std.ascii.eqlIgnoreCase(value, "command") or std.ascii.eqlIgnoreCase(value, "commands")) return .commands;
    if (std.ascii.eqlIgnoreCase(value, "tool") or std.ascii.eqlIgnoreCase(value, "tools")) return .tools;
    if (std.ascii.eqlIgnoreCase(value, "url") or std.ascii.eqlIgnoreCase(value, "urls")) return .urls;
    if (std.ascii.eqlIgnoreCase(value, "web-fetch-domain") or std.ascii.eqlIgnoreCase(value, "web-fetch-domains")) return .web_fetch_domains;
    return null;
}

fn manageSavedRule(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, action: Word) !commands.Outcome {
    const active = host.state() orelse return error.SessionNotFound;
    if (active.writable == null) return rejectedNotice(messages.text(locale, .permission_session_required));
    if (host.command_policy.pending != null or host.interactions.pendingCount() != 0) return .{ .notice = .{ .text = messages.text(locale, .permission_prompt_active), .level = .warning } };
    var snapshot = try active.session_rt.snapshotPermissionState(alloc);
    defer snapshot.deinit(alloc);
    if (std.ascii.eqlIgnoreCase(action.word, "revoke")) {
        const word = splitWord(action.rest) orelse return managementUsage(locale);
        if (word.rest.len != 0) return managementUsage(locale);
        const id = std.fmt.parseUnsigned(u64, word.word, 10) catch return managementUsage(locale);
        const rule = saved_policy.ruleForId(snapshot, .{ .value = id }) orelse return .{ .notice = .{ .text = messages.text(locale, .permission_rule_missing), .level = .warning } };
        return confirm(host, alloc, .{ .revoke = .{ .id = rule.id, .expected_generation = rule.generation } }, localized.text(.app_commands, "permission_revoke"), localized.text(.app_commands, "permission_confirm_revoke"), rule.display_identity);
    }
    const decision_word = splitWord(action.rest) orelse return managementUsage(locale);
    const decision: saved_policy.Decision = if (std.ascii.eqlIgnoreCase(decision_word.word, "allow")) .allow else if (std.ascii.eqlIgnoreCase(decision_word.word, "deny")) .deny else return managementUsage(locale);
    const tool = splitWord(decision_word.rest) orelse return managementUsage(locale);
    if (tool.rest.len == 0) return managementUsage(locale);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const prepared = prepareAction(host, arena_state.allocator(), locale, .{
        .id = "permission-rule-management",
        .name = tool.word,
        .arguments_json = tool.rest,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return rejectedNotice(messages.text(locale, .permission_prepare_failed)),
    };
    const existing = saved_policy.ruleForKey(snapshot, prepared.key);
    return confirm(host, alloc, .{ .set = .{
        .key = prepared.key,
        .display_identity = prepared.display_identity,
        .decision = decision,
        .expected_generation = if (existing) |rule| rule.generation else null,
    } }, localized.text(.app_commands, if (decision == .allow) "permission_remember_allow" else "permission_remember_deny"), localized.text(.app_commands, if (existing == null) "permission_confirm_exact" else "permission_confirm_replace"), prepared.display_identity);
}

fn managementUsage(locale: i18n.Locale) commands.Outcome {
    return rejectedNotice(messages.text(locale, .permission_management_usage));
}

fn prepareAction(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, call: types.ToolCall) !tool_admission.PreparedPermissionStateAction {
    const active = host.state() orelse return error.SessionNotFound;
    try host.runtime.ensureManagedExecutions();
    const registry = tool_surface.activeToolRegistry(&host.runtime);
    // This is the real side-effect-free decoder/validator, never a call to a
    // tool executor. File preflight and exact identities stay in core admission.
    switch (try tool_dispatch.validateRegisteredToolCall(.{
        .allocator = alloc,
        .workspace_root = active.workspace_root,
        .access_scope = host.runtime.workspace_access.scope(active.workspace_root),
        .skills_dir = host.runtime.skills.dir,
        .terminal_client = &host.runtime.terminal_client,
        .managed_executions = host.runtime.managedExecutions(),
        .computer_runtime = active.computer_runtime,
    }, registry, call)) {
        .failure => |reason| {
            alloc.free(reason);
            return error.InvalidToolArguments;
        },
        .not_registered => {
            const mcp = active.mcp orelse return error.UnsupportedTool;
            switch (try mcp.validateToolArgumentsByNameWithAccess(alloc, call.name, call.arguments_json, .unrestricted)) {
                .valid => {},
                else => return error.InvalidToolArguments,
            }
        },
        .valid => {},
    }
    const names = if (active.mcp) |mcp| try mcp.snapshotToolNames(alloc, active.permission_rules) else try alloc.alloc([]u8, 0);
    defer {
        for (names) |name| alloc.free(name);
        alloc.free(names);
    }
    return tool_admission.preparePermissionStateAction(.{
        .locale = locale,
        .workspace_root = active.workspace_root,
        .access_scope = host.runtime.workspace_access.scope(active.workspace_root),
        .permission_grants = active.session_grants,
        .permission_rules = active.permission_rules,
        .tool_registry = registry,
        .advertised_dynamic_tool_names = names,
        .mcp_runtime = if (active.mcp) |mcp| .{ .context = mcp, .has_tool = mcpHasTool, .validate_tool = mcpValidateTool } else .{},
    }, alloc, call);
}

fn mcpHasTool(raw: *anyopaque, name: []const u8, access: tool_mcp.Access) bool {
    const mcp: *mcp_runtime.McpRuntime = @ptrCast(@alignCast(raw));
    return mcp.hasToolWithAccess(name, access);
}

fn mcpValidateTool(raw: *anyopaque, alloc: Allocator, name: []const u8, arguments: []const u8, access: tool_mcp.Access) !tool_mcp.ValidationResult {
    const mcp: *mcp_runtime.McpRuntime = @ptrCast(@alignCast(raw));
    return mcp.validateToolArgumentsByNameWithAccess(alloc, name, arguments, access);
}

fn confirm(host: *SessionHost, alloc: Allocator, event: saved_policy.ConfirmedRuleEvent, title: localized.LocalizedText, prompt: localized.LocalizedText, detail: []const u8) !commands.Outcome {
    var owned = try saved_policy.OwnedConfirmedRuleEvent.dupe(host.alloc, event);
    errdefer owned.deinit(host.alloc);
    const json = try std.json.Stringify.valueAlloc(alloc, .{
        .prompt = prompt,
        .detail = detail,
        .confirm_label = title,
        .danger = switch (event) {
            .set => |set| set.decision == .allow,
            .revoke => true,
        },
        // The terminal shows rule management in the confirmation-only approval
        // panel, as an ordinary permission decision.
        .presentation = .{
            .version = 1,
            .label = title,
            .explanation = prompt,
            .command = detail,
            .amendment_allowed = false,
            .confirmation_only = true,
        },
    }, .{});
    defer alloc.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    var interaction: interactions.PendingInteraction = .{};
    try interaction.open(&host.interactions, .{ .kind = .confirm, .scope = .{ .app = .permission_rule }, .title = title, .payload = parsed.value });
    host.command_policy.pending = .{ .interaction = interaction, .event = owned };
    return .{ .interaction = interaction.id.? };
}

/// Called by SessionHost after any interaction response/cancellation. The
/// generation captured before confirmation is rechecked at the durable seam.
pub fn poll(host: *SessionHost) !void {
    const pending = if (host.command_policy.pending) |*value| value else return;
    var response = (pending.interaction.take(host.alloc) catch |err| switch (err) {
        error.Canceled, error.InteractionClosed => {
            host.command_policy.deinit(host.alloc);
            return notice(host, localized.text(.app_auth, "permission_cancelled"), "info");
        },
        else => return err,
    }) orelse return;
    defer response.deinit();
    const confirmed = response.value.value.object.get("confirmed") orelse return error.InvalidResponse;
    if (confirmed != .bool) return error.InvalidResponse;
    // Consume the event exactly once even if persistence fails. The client may
    // request a new confirmation; it must never replay a consumed approval.
    defer host.command_policy.deinit(host.alloc);
    if (!confirmed.bool) return notice(host, localized.text(.app_auth, "permission_cancelled"), "neutral");
    const active = host.state() orelse return error.SessionNotFound;
    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    const writable = if (active.writable) |*value| value else return error.SessionPersistenceUnavailable;
    var current = try active.session_rt.snapshotPermissionState(host.alloc);
    defer current.deinit(host.alloc);
    switch (try saved_policy.apply(host.alloc, current, pending.event.event)) {
        .applied => |value| {
            var next = value;
            defer next.deinit(host.alloc);
            try writable.replacePermissionState(host.alloc, next, io_mod.milliTimestamp());
            active.session_rt.replacePermissionStateOwned(host.alloc, &next);
            try notice(host, localized.text(.app_auth, "permission_updated"), "neutral");
        },
        .stale => try notice(host, localized.text(.app_auth, "permission_stale"), "warning"),
        .full => try notice(host, localized.text(.app_auth, "permission_full"), "warning"),
        .invalid => try notice(host, localized.text(.app_auth, "permission_invalid"), "error"),
    }
}

/// Main's saved-rule feedback: the `permissions` domain, neutral on success.
fn notice(host: *SessionHost, text: localized.LocalizedText, level: []const u8) !void {
    try host.appNotice(text, level, "permissions", .compact_and_full);
}

const TestHost = struct {
    fn discard(_: ?*anyopaque, _: []const u8) !void {}

    fn init(alloc: Allocator, root: []const u8, saved: bool) !SessionHost {
        const acp = @import("engine/runtime.zig");
        const jsonrpc = @import("../shared/jsonrpc.zig");
        var cfg = @import("host.zig").defaultConfig();
        cfg.home_override = root;
        var source: std.process.Environ.Map = .init(alloc);
        defer source.deinit();
        try source.put("HOME", root);
        const environment = try @import("environment.zig").Environment.init(alloc, &source);
        var host: SessionHost = .{
            .alloc = alloc,
            .runtime = acp.runtimeState(alloc, cfg, jsonrpc.Writer.initCallback(null, discard)),
            .environment = environment,
            .events = @import("event_log.zig").EventLog.init(alloc),
            .transcript = @import("transcript.zig").TranscriptModel.init(alloc),
            .interactions = interactions.Broker.init(alloc, "policy-session"),
        };
        errdefer host.deinit();
        host.runtime.workspace_root = try alloc.dupe(u8, root);
        const session_id = try alloc.dupe(u8, "policy-session");
        const model = alloc.dupe(u8, "test-model") catch |err| {
            alloc.free(session_id);
            return err;
        };
        host.runtime.active_session = .{
            .session_id = session_id,
            .model = model,
            .mode = "code",
            .workspace_root = host.runtime.workspace_root,
            .api_key = "",
            .agent_step_limit = 4,
            .max_tool_result_bytes = 65536,
            .fast_mode = false,
            .effort = .auto,
            .permission_mode = .ask,
            .permission_rules = .{},
            .session_rt = .{},
            .cancel_flag = .init(false),
            .pending_prompt_id = null,
        };
        if (saved) {
            const session_store = @import("../session/session_store.zig");
            host.state().?.store = try session_store.Store.initFromHome(alloc, root, root);
            const initial: @import("../session/session_codec.zig").DurableSessionState = .{
                .id = session_id,
                .origin_workspace_root = host.runtime.workspace_root,
                .workspace_root = host.runtime.workspace_root,
                .created_at_ms = 1,
                .updated_at_ms = 1,
                .conversation_language = types.ConversationLanguage.literal("en"),
                .preferences = .{ .model = model, .effort = .auto, .fast_mode = false },
                .history = &.{},
                .total_input_tokens = 0,
                .total_output_tokens = 0,
            };
            host.state().?.writable = try host.state().?.store.?.startWritableSession(alloc, initial);
        }
        return host;
    }

    fn answer(host: *SessionHost, id: []const u8, confirmed: bool) !void {
        var object: std.json.ObjectMap = .empty;
        defer object.deinit(std.testing.allocator);
        try object.put(std.testing.allocator, "confirmed", .{ .bool = confirmed });
        try host.interactions.respond(7, id, .{ .object = object });
        try poll(host);
    }

    fn snapshot(alloc: Allocator, outcome: commands.Outcome) !std.json.Parsed(std.json.Value) {
        try std.testing.expect(outcome == .snapshot);
        try std.testing.expectEqualStrings("permissions", outcome.snapshot.snapshot_type);
        return std.json.parseFromSlice(std.json.Value, alloc, outcome.snapshot.json, .{});
    }
};

test "host policy grammar rejects invalid actions without modifying settings" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var host = try TestHost.init(alloc, root, false);
    defer host.deinit();
    for ([_][]const u8{ "add", "ask extra", "reset extra", "yolo", "full access", "full_access", "remember allow run_command {}", "revoke 1" }) |args| {
        const outcome = try execute(&host, arena.allocator(), .en, .permissions, args);
        try std.testing.expect(outcome == .notice and outcome.notice.level == .@"error");
    }
    for ([_][]const u8{ "user", "view effective extra", "add tool web_fetch", "add tool nonexistent_tool", "add command \"unclosed", "add command \"git *\" extra", "reset", "local unknown", "add web-fetch-domain https://example.com/path" }) |args| {
        const outcome = try execute(&host, arena.allocator(), .en, .allowlist, args);
        try std.testing.expect(outcome == .notice and outcome.notice.level == .@"error");
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(std.testing.io, ".reirin/settings.json", .{}));
    try std.testing.expectEqual(types.PermissionMode.ask, host.state().?.permission_mode);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
}

test "host policy modes persist and reset clears only transient grants" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var host = try TestHost.init(alloc, root, false);
    defer host.deinit();
    for ([_]struct { []const u8, types.PermissionMode }{
        .{ "auto", .auto },
        .{ "FULL-ACCESS", .full_access },
        .{ "ask", .ask },
    }) |entry| {
        const mode, const expected = entry;
        _ = try execute(&host, arena.allocator(), .ja, .permissions, mode);
        try std.testing.expectEqual(expected, host.state().?.permission_mode);
        try std.testing.expectEqual(expected, host.runtime.permission_mode);
        var detailed = try config.loadMergedSettingsDetailedFromHome(alloc, root, root);
        defer detailed.deinit(alloc);
        try std.testing.expectEqual(expected, detailed.settings.permission_mode.?);
    }
    try host.state().?.retainGrant(alloc, "run_command", "git status");
    const key = try saved_policy.RuleKey.init(.structured_tool, "retained-exact-rule");
    _ = try host.state().?.session_rt.applyPermissionEvent(alloc, .{ .set = .{
        .key = key,
        .display_identity = "retained rule",
        .decision = .deny,
        .expected_generation = null,
    } });
    _ = try execute(&host, arena.allocator(), .en, .permissions, " reset ");
    try std.testing.expectEqual(types.PermissionMode.ask, host.state().?.permission_mode);
    try std.testing.expectEqual(@as(usize, 0), host.state().?.session_grants.len);
    var snapshot = try TestHost.snapshot(alloc, try execute(&host, arena.allocator(), .en, .permissions, ""));
    defer snapshot.deinit();
    try std.testing.expectEqual(@as(usize, 1), snapshot.value.object.get("saved_rules").?.array.items.len);
}

test "host allowlist local and user mutations preserve the effective policy winner" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var host = try TestHost.init(alloc, root, false);
    defer host.deinit();
    _ = try execute(&host, arena.allocator(), .en, .allowlist, "user add tool grep_files");
    _ = try execute(&host, arena.allocator(), .en, .allowlist, "local add tool read_file");
    var user = try TestHost.snapshot(alloc, try execute(&host, arena.allocator(), .en, .allowlist, "view user"));
    defer user.deinit();
    try std.testing.expectEqualStrings("user", user.value.object.get("rules_view").?.string);
    try std.testing.expect(user.value.object.get("user_shadowed_by_local").?.bool);
    try std.testing.expectEqualStrings("grep", user.value.object.get("rules").?.array.items[0].object.get("permission").?.string);
    try std.testing.expectEqualStrings("read", host.state().?.permission_rules.rules[0].permission);
    for ([_][]const u8{ "add command \"git *\"", "add url https://example.com/*", "add web-fetch-domain *.Example.COM", "remove command \"git *\"", "reset url", "reset web-fetch-domains", "reset tools" }) |args| {
        _ = try execute(&host, arena.allocator(), .en, .allowlist, args);
    }
    try std.testing.expectEqualStrings("grep", host.state().?.permission_rules.rules[0].permission);
    _ = try execute(&host, arena.allocator(), .en, .allowlist, "user reset all");
    var effective = try TestHost.snapshot(alloc, try execute(&host, arena.allocator(), .en, .allowlist, "view"));
    defer effective.deinit();
    try std.testing.expectEqualStrings("effective", effective.value.object.get("rules_view").?.string);
    try std.testing.expectEqual(@as(usize, 0), effective.value.object.get("rules").?.array.items.len);
}

fn testOutcomeText(outcome: commands.Outcome) []const u8 {
    return switch (outcome) {
        .text => |text| text,
        .notice => |value| value.text,
        .snapshot => |snapshot| snapshot.text.?,
        else => unreachable,
    };
}

test "host allowlist scopes expose and mutate hidden user rules independently" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var host = try TestHost.init(alloc, root, false);
    defer host.deinit();

    _ = try execute(&host, a, .en, .allowlist, "user add command \"user *\"");
    _ = try execute(&host, a, .en, .allowlist, "add command \"local *\"");
    const user = testOutcomeText(try execute(&host, a, .en, .allowlist, "view user"));
    try std.testing.expect(std.mem.find(u8, user, "\"user *\"") != null);
    const local = testOutcomeText(try execute(&host, a, .en, .allowlist, "view local"));
    try std.testing.expect(std.mem.find(u8, local, "\"local *\"") != null);
    const effective = testOutcomeText(try execute(&host, a, .en, .allowlist, "view effective"));
    try std.testing.expect(std.mem.find(u8, effective, "\"local *\"") != null);
    try std.testing.expect(std.mem.find(u8, effective, "\"user *\"") == null);
    _ = try execute(&host, a, .en, .allowlist, "user remove command \"user *\"");
    const removed = testOutcomeText(try execute(&host, a, .en, .allowlist, "view user"));
    try std.testing.expect(std.mem.find(u8, removed, "\"user *\"") == null);
    _ = try execute(&host, a, .en, .allowlist, "user remove command \"user *\"");
    _ = try execute(&host, a, .en, .allowlist, "user add command \"user-again *\"");
    _ = try execute(&host, a, .en, .allowlist, "user reset all");
    var after = try config.loadMergedSettingsDetailedFromHome(alloc, root, root);
    defer after.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), after.permission_sources.user.rules.len);
    try std.testing.expectEqual(@as(usize, 1), after.permission_sources.local.rules.len);
    // Shadowed writes must not leak the internal scope tag.
    const shadowed = testOutcomeText(try execute(&host, a, .ja, .allowlist, "user add command \"user *\""));
    try std.testing.expect(std.mem.find(u8, shadowed, "scope=") == null);
}

test "host web_fetch allowlist add remove view and reset persist exact canonical domains" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var host = try TestHost.init(alloc, root, false);
    defer host.deinit();
    _ = try execute(&host, a, .en, .allowlist, "add web-fetch-domain Example.COM.");
    try std.testing.expectEqualStrings("web_fetch", host.state().?.permission_rules.rules[0].permission);
    try std.testing.expectEqualStrings("domain:example.com", host.state().?.permission_rules.rules[0].pattern);
    const view = testOutcomeText(try execute(&host, a, .en, .allowlist, "view"));
    try std.testing.expect(std.mem.find(u8, view, "\"domain:example.com\"") != null);
    _ = try execute(&host, a, .en, .allowlist, "remove web-fetch-domain EXAMPLE.com");
    try std.testing.expectEqual(@as(usize, 0), host.state().?.permission_rules.rules.len);
    _ = try execute(&host, a, .en, .allowlist, "add web-fetch-domain example.com");
    _ = try execute(&host, a, .en, .allowlist, "add web-fetch-domain example.org");
    _ = try execute(&host, a, .en, .allowlist, "reset web-fetch-domains");
    try std.testing.expectEqual(@as(usize, 0), host.state().?.permission_rules.rules.len);
    for ([_][]const u8{ "add web-fetch-domain *", "add web-fetch-domain https://example.com", "add tool web_fetch" }) |args| {
        _ = try execute(&host, a, .en, .allowlist, args);
        try std.testing.expectEqual(@as(usize, 0), host.state().?.permission_rules.rules.len);
    }
}

test "host allowlist rows quote each rule and align on the widest localized label" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("npm run build -- --watch --verbose --config ./a/long/config.json"), .action = .allow },
        .{ .permission = @constCast("url"), .pattern = @constCast("https://example.com/*"), .action = .allow },
        .{ .permission = @constCast("bash"), .pattern = @constCast("rm \x1b[2J"), .action = .allow },
        .{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("bash"), .pattern = @constCast("denied"), .action = .deny },
    };
    const rows = try allowlistRows(arena.allocator(), &rules);
    // `コマンド` is 8 cells and `URL` 3, so every value starts at cell 10.
    const japanese = try rows.render(alloc, .ja);
    defer alloc.free(japanese);
    try std.testing.expectEqualStrings(
        "ツール    read  ワークスペース\n" ++
            "コマンド  「npm run build -- --watch --verbose --config ./a/long/config.json」\n" ++
            "          「rm \\x1b[2J」\n" ++
            "URL       「https://example.com/*」\n",
        japanese,
    );
    const english = try rows.render(alloc, .en);
    defer alloc.free(english);
    try std.testing.expectEqualStrings(
        "Tools     read  workspace\n" ++
            "Commands  \"npm run build -- --watch --verbose --config ./a/long/config.json\"\n" ++
            "          \"rm \\x1b[2J\"\n" ++
            "URLs      \"https://example.com/*\"\n",
        english,
    );
}

test "host permissions text lists saved-session rules in a follow-up notice below the policy rows" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var host = try TestHost.init(alloc, root, true);
    defer host.deinit();
    const empty = try execute(&host, arena.allocator(), .en, .permissions, "");
    // Each row-block notice body opens with a line break (main's layout); the
    // saved rules are main's second notice, never mixed into the state rows.
    try std.testing.expect(empty.snapshot.text.?[0] == '\n');
    try std.testing.expect(std.mem.find(u8, empty.snapshot.text.?, "Saved-session rules") == null);
    try std.testing.expectEqualStrings("\nSaved-session rules  none\n", empty.snapshot.follow_up_text.?);
    const key = try saved_policy.RuleKey.init(.structured_tool, "listed-exact-rule");
    _ = try host.state().?.session_rt.applyPermissionEvent(alloc, .{ .set = .{
        .key = key,
        .display_identity = "shell run git \x1b[2J",
        .decision = .deny,
        .expected_generation = null,
    } });
    var saved = try host.state().?.session_rt.snapshotPermissionState(alloc);
    defer saved.deinit(alloc);
    const expected = try std.fmt.allocPrint(alloc, "Saved-session rules  {d}  deny  shell run git \\x1b[2J\n", .{saved.rules.items[0].id.value});
    defer alloc.free(expected);
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        const outcome = try execute(&host, arena.allocator(), locale, .permissions, "");
        const text = outcome.snapshot.follow_up_text.?;
        try std.testing.expect(std.mem.find(u8, text, messages.text(locale, .permission_rules_label)) != null);
        if (locale == .en) try std.testing.expect(std.mem.find(u8, text, expected) != null);
    }
}

// Use the registered shell tool's run action below. `run_command` remains the
// internal permission name, not a tool accepted by saved-rule management.
test "host saved permission confirmation owns exact action then persists before runtime and revokes by id" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var host = try TestHost.init(alloc, root, true);
    defer host.deinit();
    const args = "remember allow shell {\"action\":\"run\",\"command\":\"touch policy-never-executed\"}";
    var request_arena = std.heap.ArenaAllocator.init(alloc);
    const opened = try execute(&host, request_arena.allocator(), .en, .permissions, args);
    try std.testing.expect(opened == .interaction);
    request_arena.deinit();
    try std.testing.expectEqual(@as(usize, 0), host.state().?.writable.?.state.permission_state.rules.items.len);
    const pending_json = try host.interactions.pendingJson(alloc);
    defer alloc.free(pending_json);
    var pending_value = try std.json.parseFromSlice(std.json.Value, alloc, pending_json, .{});
    defer pending_value.deinit();
    const fields = pending_value.value.array.items[0].object;
    const japanese_title = (try localized.renderJson(alloc, fields.get("title").?, .ja)).?;
    defer alloc.free(japanese_title);
    try std.testing.expectEqualStrings(messages.text(.ja, .permission_remember_allow), japanese_title);
    const chinese_prompt = (try localized.renderJson(alloc, fields.get("prompt").?, .zh)).?;
    defer alloc.free(chinese_prompt);
    try std.testing.expectEqualStrings(messages.text(.zh, .permission_confirm_exact), chinese_prompt);
    try std.testing.expect((try localized.renderJson(alloc, fields.get("detail").?, .ja)) == null);
    const Capture = @import("connection_capture.zig").Capture;
    var capture = Capture.init(alloc);
    defer capture.deinit();
    try host.attach(capture.sessionConnection(.en));
    defer _ = host.detach(7);
    const before = host.events.last_seq;
    try TestHost.answer(&host, opened.interaction, true);
    try std.testing.expectEqual(before, host.events.last_seq);
    var notice_wire = (try capture.nextNotification(alloc, "_reirin/interaction/notice")).?;
    defer notice_wire.deinit();
    const params = notice_wire.value.object.get("params").?.object;
    try std.testing.expectEqualStrings("permissions", params.get("code").?.string);
    try std.testing.expectEqualStrings("neutral", params.get("level").?.string);
    try std.testing.expect(host.command_policy.pending == null);
    try std.testing.expectEqual(@as(usize, 1), host.state().?.writable.?.state.permission_state.rules.items.len);
    var reloaded = try host.state().?.store.?.loadReadOnlyDetail(alloc, host.id(), .{});
    defer reloaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), reloaded.state.permission_state.rules.items.len);
    var snapshot = try TestHost.snapshot(alloc, try execute(&host, arena.allocator(), .en, .permissions, ""));
    defer snapshot.deinit();
    const rule = snapshot.value.object.get("saved_rules").?.array.items[0];
    const revoke = try std.fmt.allocPrint(arena.allocator(), "revoke {d}", .{rule.object.get("id").?.integer});
    const rejected = try execute(&host, arena.allocator(), .en, .permissions, revoke);
    try TestHost.answer(&host, rejected.interaction, false);
    try std.testing.expectEqual(@as(usize, 1), host.state().?.writable.?.state.permission_state.rules.items.len);
    const confirmed = try execute(&host, arena.allocator(), .en, .permissions, revoke);
    try TestHost.answer(&host, confirmed.interaction, true);
    try std.testing.expectEqual(@as(usize, 0), host.state().?.writable.?.state.permission_state.rules.items.len);
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(std.testing.io, "policy-never-executed", .{}));
}

test "host saved rule replacement rejects stale generations and cancellation never grants" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var host = try TestHost.init(alloc, root, true);
    defer host.deinit();
    const args = "remember deny shell {\"action\":\"run\",\"command\":\"git status\"}";
    const cancelled = try execute(&host, arena.allocator(), .en, .permissions, args);
    try host.interactions.cancel(7, cancelled.interaction);
    try poll(&host);
    try std.testing.expect(host.command_policy.pending == null);
    try std.testing.expectEqual(@as(usize, 0), host.state().?.writable.?.state.permission_state.rules.items.len);
    const opened = try execute(&host, arena.allocator(), .en, .permissions, args);
    const concurrent = host.command_policy.pending.?.event.event;
    _ = try host.state().?.session_rt.applyPermissionEvent(alloc, concurrent);
    try TestHost.answer(&host, opened.interaction, true);
    // Confirmation cannot overwrite the generation created after it opened.
    try std.testing.expectEqual(@as(usize, 0), host.state().?.writable.?.state.permission_state.rules.items.len);
    var snapshot = try TestHost.snapshot(alloc, try execute(&host, arena.allocator(), .en, .permissions, ""));
    defer snapshot.deinit();
    try std.testing.expectEqualStrings("deny", snapshot.value.object.get("saved_rules").?.array.items[0].object.get("decision").?.string);
}

test "host saved rule persistence failure never installs the approved permission" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var host = try TestHost.init(alloc, root, true);
    defer host.deinit();
    const opened = try execute(&host, arena.allocator(), .en, .permissions, "remember allow shell {\"action\":\"run\",\"command\":\"git status\"}");
    host.state().?.writable.?.log.park();
    try std.testing.expectError(error.SessionWriterParked, TestHost.answer(&host, opened.interaction, true));
    try std.testing.expect(host.command_policy.pending == null);
    var snapshot = try TestHost.snapshot(alloc, try execute(&host, arena.allocator(), .en, .permissions, ""));
    defer snapshot.deinit();
    try std.testing.expectEqual(@as(usize, 0), snapshot.value.object.get("saved_rules").?.array.items.len);
}

test "host remembered allows never override configured denies at admission" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var host = try TestHost.init(alloc, root, true);
    defer host.deinit();
    const opened = try execute(&host, arena.allocator(), .en, .permissions, "remember allow shell {\"action\":\"run\",\"command\":\"git status\"}");
    try TestHost.answer(&host, opened.interaction, true);
    var store = try settings_store.Store.initFromHome(alloc, root, .writable);
    defer store.deinit(alloc);
    _ = try store.applyPermissionPatch(alloc, .{
        .scope = .local,
        .workspace_root = root,
        .patch = .{ .add = .{ .category = "bash", .pattern = "*", .action = .deny } },
    });
    _ = try execute(&host, arena.allocator(), .en, .allowlist, "view effective");
    var saved = try host.state().?.session_rt.snapshotPermissionState(alloc);
    defer saved.deinit(alloc);
    const outcome = try tool_admission.requestPermissionOutcome(.{
        .workspace_root = root,
        .access_scope = host.runtime.workspace_access.scope(root),
        .permission_grants = host.state().?.session_grants,
        .permission_rules = host.state().?.permission_rules,
        .session_permission_state = &saved,
        .tool_registry = tool_surface.activeToolRegistry(&host.runtime),
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
    }, arena.allocator(), .{ .id = "next-action", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git status\"}" }, .ask, &.{});
    try std.testing.expectEqual(types.ToolPermissionDecision.policy_denied, outcome.decision);
    try std.testing.expect(outcome.execution_authority == null);
}

test "host policy snapshots resolve full access acknowledgement from the profile independently of mode" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const fixture = @import("../shared/test_fixtures.zig").writeFixtureFile;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var host = try TestHost.init(alloc, root, false);
    defer host.deinit();
    _ = try execute(&host, arena.allocator(), .en, .permissions, "full-access");
    var initial = try TestHost.snapshot(alloc, try execute(&host, arena.allocator(), .en, .permissions, ""));
    defer initial.deinit();
    try std.testing.expectEqualStrings("full-access", initial.value.object.get("mode").?.string);
    try std.testing.expect(!initial.value.object.get("full_access_acknowledged").?.bool);
    const service = settings.Service{ .alloc = alloc, .workspace_root = root, .home_dir = root, .environment = host.environment.map() };
    const acknowledged = try service.acknowledgeFullAccess(.en);
    defer if (acknowledged.message) |message| alloc.free(message);
    try std.testing.expect(acknowledged.acknowledged);
    inline for (.{ SlashKind.permissions, SlashKind.allowlist }) |kind| {
        var result = try TestHost.snapshot(alloc, try execute(&host, arena.allocator(), .ja, kind, ""));
        defer result.deinit();
        try std.testing.expect(result.value.object.get("full_access_acknowledged").?.bool);
        try std.testing.expectEqualStrings("full-access", result.value.object.get("mode").?.string);
    }
    try fixture(tmp.dir, ".reirin/settings.json", "{\"permission_mode\":\"full-access\",\"yolo_acknowledged\":false}");
    var changed = try TestHost.snapshot(alloc, try execute(&host, arena.allocator(), .en, .permissions, ""));
    defer changed.deinit();
    try std.testing.expect(!changed.value.object.get("full_access_acknowledged").?.bool);
    try std.testing.expectEqual(types.PermissionMode.full_access, host.state().?.permission_mode);
}
