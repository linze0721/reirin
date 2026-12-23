const std = @import("std");
const i18n = @import("../i18n/i18n.zig");
const messages = @import("../i18n/messages/output.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const io_mod = @import("../shared/io.zig");
const agent_steps = @import("../config/agent_steps.zig");
const config_runtime = @import("../config/config_runtime.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const session_store = @import("../session/session_store.zig");
const types = @import("../shared/types.zig");
const model_provider = @import("../config/model_provider.zig");
const test_env = @import("../shared/test_env.zig");

const Allocator = std.mem.Allocator;
const default_session_diagnostics_limit: usize = 64;

pub const CheckStatus = enum {
    ok,
    warn,
    fail,
};

pub const Check = struct {
    name: []const u8,
    status: CheckStatus,
    detail: []const u8,
    owned_detail: ?[]u8 = null,
    // Canonical name/detail are serialized unchanged; this owned string is text-only.
    localized_detail: ?[]u8 = null,
    detail_locale: i18n.Locale = .en,

    pub fn textDetail(self: Check, locale: i18n.Locale) []const u8 {
        if (locale != .en and locale == self.detail_locale) {
            if (self.localized_detail) |detail| return detail;
        }
        return messages.label(locale, self.detail);
    }

    pub fn deinit(self: *Check, alloc: Allocator) void {
        if (self.owned_detail) |detail| mem_utils.free(alloc, detail);
        if (self.localized_detail) |detail| mem_utils.free(alloc, detail);
        self.* = undefined;
    }
};

pub const Snapshot = struct {
    locale: i18n.Locale = .en,
    workspace_root: []u8,
    model: []const u8,
    provider: model_provider.ProviderId = .unselected,
    owned_model: ?[]u8 = null,
    auth: auth_runtime.StatusSnapshot = .{},
    permission_mode: types.PermissionMode,
    agent_step_limit: usize,
    checks: []Check,

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        mem_utils.free(alloc, self.workspace_root);
        if (self.owned_model) |model| mem_utils.free(alloc, model);
        self.auth.deinit(alloc);
        for (self.checks) |*entry| entry.deinit(alloc);
        mem_utils.free(alloc, self.checks);
        self.* = undefined;
    }
};

const LocalizedDetail = struct {
    english: []u8,
    localized: ?[]u8 = null,
    locale: i18n.Locale = .en,
};

fn formatDetail(alloc: Allocator, locale: i18n.Locale, comptime key: messages.Msg, args: anytype) !LocalizedDetail {
    const english = try messages.allocPrint(alloc, .en, key, args);
    errdefer mem_utils.free(alloc, english);
    return .{
        .english = english,
        .localized = if (locale == .en) null else try messages.allocPrint(alloc, locale, key, args),
        .locale = locale,
    };
}

/// Resolve presentation language before collecting any owned text; JSON details
/// stay canonical English regardless of this launch-only override.
pub fn collect(
    alloc: Allocator,
    default_agent_step_limit: usize,
    mcp_config_diagnostic: mcp_contract.ProfileConfigDiagnostic,
    language_override: ?i18n.Language,
) !Snapshot {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    const auto_locale = i18n.resolve(.auto);

    var checks: std.ArrayList(Check) = .empty;
    errdefer {
        for (checks.items) |*entry| entry.deinit(alloc);
        checks.deinit(alloc);
    }

    var snapshot = Snapshot{
        .locale = (language_override orelse i18n.Language.auto).locale(auto_locale),
        .workspace_root = workspace_root,
        .model = "",
        .permission_mode = config_runtime.default_permission_mode,
        .agent_step_limit = default_agent_step_limit,
        .checks = &.{},
    };
    errdefer {
        mem_utils.free(alloc, snapshot.workspace_root);
        if (snapshot.owned_model) |model| mem_utils.free(alloc, model);
        snapshot.auth.deinit(alloc);
    }

    const paths = try config_runtime.discoverPaths(alloc, snapshot.workspace_root);
    defer {
        var mutable_paths = paths;
        mutable_paths.deinit(alloc);
    }

    var detailed = config_runtime.loadMergedSettingsDetailed(alloc, snapshot.workspace_root) catch |err| {
        // Settings are unreadable, so no remembered choice is available to honour.
        try appendCheckOwned(&checks, alloc, "workspace", .ok, try formatDetail(alloc, snapshot.locale, .check_workspace, .{snapshot.workspace_root}));
        snapshot.auth = try auth_runtime.loadStatusSnapshotForProvider(alloc, null);
        try appendConfigLoadFailureCheck(&checks, alloc, snapshot.locale, "config", "failed to load config", err);
        try appendMcpConfigCheck(&checks, alloc, snapshot.locale, mcp_config_diagnostic);
        try appendAuthCheck(&checks, alloc, snapshot.locale, snapshot.auth);
        try appendConfigLoadFailureCheck(&checks, alloc, snapshot.locale, "startup", "failed to resolve startup settings", err);
        try appendStateChecks(&checks, alloc, snapshot.locale, snapshot.workspace_root);
        try appendGitCheck(&checks, alloc, snapshot.locale, snapshot.workspace_root);
        try appendGhCheck(&checks, alloc, snapshot.locale);

        snapshot.checks = try checks.toOwnedSlice(alloc);
        return snapshot;
    };
    defer detailed.deinit(alloc);
    const language = language_override orelse detailed.settings.language orelse i18n.Language.auto;
    snapshot.locale = language.locale(auto_locale);
    try appendCheckOwned(&checks, alloc, "workspace", .ok, try formatDetail(alloc, snapshot.locale, .check_workspace, .{snapshot.workspace_root}));
    snapshot.provider = detailed.settings.provider orelse .unselected;

    snapshot.auth = try auth_runtime.loadStatusSnapshotForProvider(alloc, detailed.settings.provider);

    try appendConfigCheck(&checks, alloc, snapshot.locale, paths, detailed.diagnostics);
    try appendConfigDiagnosticChecks(&checks, alloc, snapshot.locale, detailed.diagnostics);
    try appendMcpConfigCheck(&checks, alloc, snapshot.locale, mcp_config_diagnostic);
    try appendAuthCheck(&checks, alloc, snapshot.locale, snapshot.auth);
    try appendResolvedStartupCheck(&snapshot, &checks, alloc, snapshot.locale, &detailed.settings, default_agent_step_limit);
    try appendStateChecks(&checks, alloc, snapshot.locale, snapshot.workspace_root);
    try appendGitCheck(&checks, alloc, snapshot.locale, snapshot.workspace_root);
    try appendGhCheck(&checks, alloc, snapshot.locale);

    snapshot.checks = try checks.toOwnedSlice(alloc);
    return snapshot;
}

fn appendConfigDiagnosticChecks(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    locale: i18n.Locale,
    diagnostics: []const config_runtime.ConfigDiagnostic,
) !void {
    for (diagnostics) |diagnostic| {
        var detail_writer: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&detail_writer);
        try detail_writer.writer.print(
            "{s} config diagnostic: {s}",
            .{ @tagName(diagnostic.layer), @tagName(diagnostic.cause) },
        );
        try config_runtime.writeDiagnosticMetadata(&detail_writer.writer, diagnostic);
        const detail = try detail_writer.toOwnedSlice();
        const localized = if (locale == .en) null else formatConfigDiagnostic(alloc, locale, diagnostic) catch |err| {
            mem_utils.free(alloc, detail);
            return err;
        };
        try appendCheckOwned(checks, alloc, "config", .warn, .{ .english = detail, .localized = localized, .locale = locale });
    }
}

fn appendConfigCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    locale: i18n.Locale,
    paths: config_runtime.Paths,
    diagnostics: []const config_runtime.ConfigDiagnostic,
) !void {
    const user_exists = if (paths.user_settings) |path|
        try fileExists(path) and !configLayerRejected(diagnostics, .user)
    else
        false;
    const repo_exists = try fileExists(paths.workspace_settings) and
        !configLayerRejected(diagnostics, .project);

    if (!user_exists and !repo_exists) {
        try appendCheck(checks, alloc, locale, "config", .warn, "no config files found; using defaults");
        return;
    }

    const english = try formatConfigPresence(alloc, user_exists, repo_exists);
    const detail: LocalizedDetail = .{
        .english = english,
        .localized = if (locale == .en) null else messages.allocPrint(alloc, locale, .check_config_presence, .{english[messages.text(.en, .check_config_loaded).len..]}) catch |err| {
            mem_utils.free(alloc, english);
            return err;
        },
        .locale = locale,
    };
    try appendCheckOwned(checks, alloc, "config", .ok, detail);
}

fn configLayerRejected(
    diagnostics: []const config_runtime.ConfigDiagnostic,
    layer: config_runtime.ConfigLayer,
) bool {
    for (diagnostics) |diagnostic| {
        if (diagnostic.layer != layer) continue;
        switch (diagnostic.cause) {
            .malformed_settings,
            .settings_too_large,
            .durable_path_unsafe,
            .private_state_permissions_unsupported,
            .invalid_model_id,
            .invalid_context_limits,
            => return true,
            .invalid_additional_directories,
            .ignored_project_user_only_setting,
            .invalid_setting_choice,
            .manual_backup_available,
            => {},
        }
    }
    return false;
}

fn appendAuthCheck(checks: *std.ArrayList(Check), alloc: Allocator, locale: i18n.Locale, auth: auth_runtime.StatusSnapshot) !void {
    const english = try auth.formatDoctorDetail(alloc);
    const localized = if (locale == .en) null else blk: {
        if (auth.missingHelp()) |help| break :blk mem_utils.dupe(alloc, messages.label(locale, help)) catch |err| {
            mem_utils.free(alloc, english);
            return err;
        };
        break :blk messages.allocPrint(alloc, locale, .check_auth_configured, .{ messages.label(locale, auth.activeSourceLabel()), auth.provider.label() }) catch |err| {
            mem_utils.free(alloc, english);
            return err;
        };
    };
    try appendCheckOwned(checks, alloc, "auth", if (auth.missingHelp() != null) .fail else .ok, .{
        .english = english,
        .localized = localized,
        .locale = locale,
    });
}

fn appendResolvedStartupCheck(
    snapshot: *Snapshot,
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    locale: i18n.Locale,
    settings: *const config_runtime.Settings,
    default_agent_step_limit: usize,
) !void {
    if (config_runtime.defaultModel(settings, snapshot.provider)) |model| {
        const owned = try mem_utils.dupe(alloc, model);
        snapshot.owned_model = owned;
        snapshot.model = owned;
    }
    snapshot.permission_mode = settings.permission_mode orelse config_runtime.default_permission_mode;
    snapshot.agent_step_limit = agent_steps.resolveMaxAgentSteps(settings.max_agent_steps, default_agent_step_limit);

    var detail = try formatDetail(
        alloc,
        .en,
        .check_startup,
        .{ snapshot.model, permissionModeLabel(snapshot.permission_mode), snapshot.agent_step_limit },
    );
    if (locale != .en) {
        detail.localized = messages.allocPrint(alloc, locale, .check_startup, .{ snapshot.model, messages.label(locale, permissionModeLabel(snapshot.permission_mode)), snapshot.agent_step_limit }) catch |err| {
            mem_utils.free(alloc, detail.english);
            return err;
        };
        detail.locale = locale;
    }
    try appendCheckOwned(checks, alloc, "startup", .ok, detail);
}

fn appendConfigLoadFailureCheck(checks: *std.ArrayList(Check), alloc: Allocator, locale: i18n.Locale, name: []const u8, prefix: []const u8, err: anyerror) !void {
    if (err == error.InvalidAuth) {
        try appendCheckOwned(checks, alloc, name, .fail, try formatDetail(alloc, locale, .config_invalid_credential_auth, .{}));
        return;
    }
    const english = try std.fmt.allocPrint(alloc, "{s}: {s}", .{ prefix, @errorName(err) });
    const localized = if (locale == .en) null else std.fmt.allocPrint(alloc, "{s}: {s}", .{ messages.label(locale, prefix), @errorName(err) }) catch |alloc_err| {
        mem_utils.free(alloc, english);
        return alloc_err;
    };
    try appendCheckOwned(checks, alloc, name, .fail, .{ .english = english, .localized = localized, .locale = locale });
}

fn appendStateChecks(checks: *std.ArrayList(Check), alloc: Allocator, locale: i18n.Locale, workspace_root: []const u8) !void {
    var store = session_store.Store.initReadOnly(alloc, workspace_root) catch |err| {
        const status: CheckStatus = if (err == error.HomeNotSet) .warn else .fail;
        const detail = try formatDetail(alloc, locale, .check_state_failed, .{@errorName(err)});
        try appendCheckOwned(checks, alloc, "state", status, detail);
        return;
    };
    defer store.deinit(alloc);

    if (store.canonical_root.sessions == null) {
        try appendCheck(checks, alloc, locale, "state", .warn, "durable state is not initialized");
        try appendCheck(checks, alloc, locale, "sessions", .warn, "no saved sessions yet");
        return;
    }

    const state_detail = try formatDetail(alloc, locale, .check_state_ready, .{store.sessions_dir});
    try appendCheckOwned(checks, alloc, "state", .ok, state_detail);

    var inspection = try store.inspectForDoctorBounded(alloc, default_session_diagnostics_limit);
    defer inspection.deinit(alloc);
    try appendSessionDiagnosticChecks(
        checks,
        alloc,
        locale,
        &store,
        inspection.diagnostics.items,
    );
    if (inspection.truncated) {
        try appendSessionDiagnosticsTruncatedCheck(checks, alloc, locale, inspection.inspected_count);
    }

    var summaries = store.list(alloc) catch {
        try appendCheck(checks, alloc, locale, "sessions", .warn, "exact saved-session count unavailable without a full session scan");
        return;
    };
    defer {
        for (summaries.items) |*summary| summary.deinit(alloc);
        summaries.deinit(alloc);
    }
    if (summaries.items.len == 0) {
        try appendCheck(checks, alloc, locale, "sessions", .warn, "no saved sessions yet");
        return;
    }
    const detail = try formatDetail(alloc, locale, .check_sessions, .{ summaries.items.len, summaries.items[0].id });
    try appendCheckOwned(checks, alloc, "sessions", .ok, detail);
}

fn appendSessionDiagnosticsTruncatedCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    locale: i18n.Locale,
    inspected_count: usize,
) !void {
    var detail = try formatDetail(
        alloc,
        .en,
        .check_session_truncated,
        .{ inspected_count, if (inspected_count == 1) "y" else "ies" },
    );
    if (locale != .en) {
        detail.localized = messages.allocPrint(alloc, locale, .check_session_truncated, .{ inspected_count, "" }) catch |err| {
            mem_utils.free(alloc, detail.english);
            return err;
        };
        detail.locale = locale;
    }
    try appendCheckOwned(checks, alloc, "session", .warn, detail);
}

fn appendSessionDiagnosticChecks(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    locale: i18n.Locale,
    read_store: *const session_store.Store,
    diagnostics: []const session_store.DoctorDiagnostic,
) !void {
    for (diagnostics) |diagnostic| {
        if (diagnostic.kind == .cleanup_candidate) {
            const cleanup = read_store.cleanupForDoctor(
                alloc,
                diagnostic.session_id,
            ) catch |err| {
                const detail = try formatDetail(
                    alloc,
                    locale,
                    .check_cleanup_failed,
                    .{ diagnostic.session_id, @errorName(err) },
                );
                try appendCheckOwned(checks, alloc, "session", .warn, detail);
                continue;
            };
            const detail = try formatDetail(
                alloc,
                locale,
                .check_cleanup,
                .{
                    diagnostic.session_id,
                    cleanup.removed,
                    cleanup.report_only,
                    cleanup.ignored,
                },
            );
            try appendCheckOwned(
                checks,
                alloc,
                "session",
                if (cleanup.removed > 0) .ok else .warn,
                detail,
            );
            continue;
        }

        const status: CheckStatus = switch (diagnostic.kind) {
            .cleanup_candidate => .warn,
            .canonical_state_invalid, .unsafe_path => .fail,
        };

        const english = try formatSessionDiagnostic(alloc, .en, diagnostic);
        const localized = if (locale == .en) null else formatSessionDiagnostic(alloc, locale, diagnostic) catch |err| {
            mem_utils.free(alloc, english);
            return err;
        };
        try appendCheckOwned(checks, alloc, "session", status, .{ .english = english, .localized = localized, .locale = locale });
    }
}

fn recoveryActionForSessionDiagnostic(
    locale: i18n.Locale,
    kind: session_store.DoctorIssueKind,
    session_id: []const u8,
    buffer: []u8,
) ![]const u8 {
    return switch (kind) {
        .cleanup_candidate => messages.text(locale, .label_recovery_guarded),
        .canonical_state_invalid => messages.bufPrint(buffer, locale, .check_recover_backup, .{session_id}),
        .unsafe_path => messages.text(locale, .label_recovery_path),
    };
}

fn appendGitCheck(checks: *std.ArrayList(Check), alloc: Allocator, locale: i18n.Locale, workspace_root: []const u8) !void {
    if (try hasGitMetadata(alloc, workspace_root)) {
        try appendCheck(checks, alloc, locale, "git", .ok, "git metadata detected for this workspace");
        return;
    }
    try appendCheck(checks, alloc, locale, "git", .warn, "not a git repository; pr/issue workflows will be limited");
}

fn appendGhCheck(checks: *std.ArrayList(Check), alloc: Allocator, locale: i18n.Locale) !void {
    if (try commandInPath(alloc, "gh", io_mod.getenv("PATH") orelse "")) {
        try appendCheck(checks, alloc, locale, "gh", .ok, "GitHub CLI found in PATH");
        return;
    }
    try appendCheck(checks, alloc, locale, "gh", .warn, "GitHub CLI not found in PATH; publish workflows unavailable");
}

fn appendCheck(checks: *std.ArrayList(Check), alloc: Allocator, locale: i18n.Locale, name: []const u8, status: CheckStatus, detail: []const u8) !void {
    try checks.append(alloc, .{
        .name = name,
        .status = status,
        .detail = detail,
        .detail_locale = locale,
    });
}

fn appendCheckOwned(checks: *std.ArrayList(Check), alloc: Allocator, name: []const u8, status: CheckStatus, detail: LocalizedDetail) !void {
    errdefer mem_utils.free(alloc, detail.english);
    errdefer if (detail.localized) |text| mem_utils.free(alloc, text);
    try checks.append(alloc, .{
        .name = name,
        .status = status,
        .detail = detail.english,
        .owned_detail = detail.english,
        .localized_detail = detail.localized,
        .detail_locale = detail.locale,
    });
}

fn appendMcpConfigCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    locale: i18n.Locale,
    diagnostic: mcp_contract.ProfileConfigDiagnostic,
) !void {
    switch (diagnostic) {
        .clear => return,
        .warning => |warning| {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer mem_utils.deinitWriter(&out);
            try out.writer.print(
                "~/.reirin/mcp.json warning: {s}",
                .{@tagName(warning.cause)},
            );
            if (warning.key()) |key| try out.writer.print(" key={s}", .{key});
            try out.writer.print(
                " additional_matches={d}",
                .{warning.additional_matches},
            );
            try appendCheckOwned(
                checks,
                alloc,
                "mcp_config",
                .warn,
                try mcpWarningDetail(alloc, locale, warning, try out.toOwnedSlice()),
            );
            return;
        },
        .failed => |err| {
            const detail = try formatDetail(
                alloc,
                locale,
                .check_mcp_failed,
                .{@errorName(err)},
            );
            try appendCheckOwned(checks, alloc, "mcp_config", .fail, detail);
            return;
        },
    }
}

fn formatConfigPresence(alloc: Allocator, user_exists: bool, repo_exists: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    try out.writer.writeAll("loaded config from ");
    var first = true;
    if (user_exists) {
        if (!first) try out.writer.writeAll(", ");
        first = false;
        try out.writer.writeAll("~/.reirin/settings.json");
    }
    if (repo_exists) {
        if (!first) try out.writer.writeAll(", ");
        try out.writer.writeAll(".reirin.json");
    }
    return try out.toOwnedSlice();
}

fn fileExists(path: []const u8) !bool {
    if (comptime @import("builtin").os.tag != .windows) {
        return accessPath(path);
    }
    std.Io.Dir.cwd().access(io_mod.getIo(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn hasGitMetadata(alloc: Allocator, workspace_root: []const u8) !bool {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const git_path = std.fmt.bufPrint(&path_buf, "{s}" ++ std.fs.path.sep_str ++ ".git", .{workspace_root}) catch {
        const owned = try std.fs.path.join(alloc, &.{ workspace_root, ".git" });
        defer mem_utils.free(alloc, owned);
        return try fileExists(owned);
    };
    return try fileExists(git_path);
}

fn commandInPath(alloc: Allocator, command_name: []const u8, path_env: []const u8) !bool {
    var it = std.mem.splitScalar(u8, path_env, std.fs.path.delimiter);
    while (it.next()) |entry| {
        if (entry.len == 0) continue;

        var candidate_buf: [std.fs.max_path_bytes]u8 = undefined;
        const candidate = std.fmt.bufPrint(&candidate_buf, "{s}" ++ std.fs.path.sep_str ++ "{s}", .{ entry, command_name }) catch {
            const owned = try std.fs.path.join(alloc, &.{ entry, command_name });
            defer mem_utils.free(alloc, owned);
            if (fileExists(owned) catch false) return true;
            continue;
        };

        if (fileExists(candidate) catch false) return true;
    }

    return false;
}

fn accessPath(path: []const u8) !bool {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.fmt.bufPrintZ(&path_buf, "{s}", .{path}) catch return false;
    const rc = std.c.access(path_z.ptr, std.c.F_OK);
    if (rc == 0) return true;
    return switch (std.posix.errno(rc)) {
        .NOENT, .NOTDIR => false,
        .ACCES => false,
        else => |err| std.posix.unexpectedErrno(err),
    };
}

fn permissionModeLabel(mode: types.PermissionMode) []const u8 {
    return switch (mode) {
        .ask => "ask",
        .auto => "auto",
        .full_access => "full access",
    };
}

test "config check does not claim rejected user settings loaded" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try test_env.writeTempFile(&tmp, "home/.reirin/settings.json", "{\"permission_mode\":\"ask\"}");
    try test_env.writeTempFile(&tmp, "workspace/.reirin.json", "{\"permission_mode\":\"auto\"}");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var paths = try config_runtime.discoverPathsFromHome(std.testing.allocator, home_root, workspace_root);
    defer paths.deinit(std.testing.allocator);

    var checks: std.ArrayList(Check) = .empty;
    defer {
        for (checks.items) |*entry| entry.deinit(std.testing.allocator);
        checks.deinit(std.testing.allocator);
    }

    const diagnostics = [_]config_runtime.ConfigDiagnostic{
        .{
            .layer = .user,
            .cause = .private_state_permissions_unsupported,
        },
    };
    try appendConfigCheck(&checks, std.testing.allocator, .en, paths, &diagnostics);

    try std.testing.expectEqual(@as(usize, 1), checks.items.len);
    try std.testing.expectEqual(CheckStatus.ok, checks.items[0].status);
    try std.testing.expectEqualStrings("loaded config from .reirin.json", checks.items[0].detail);
}

test "command in path checks explicit path entries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try test_env.writeTempFile(&tmp, "bin/gh", "");
    const bin_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "bin");
    defer std.testing.allocator.free(bin_root);

    try std.testing.expect(try commandInPath(std.testing.allocator, "gh", bin_root));
    try std.testing.expect(!(try commandInPath(std.testing.allocator, "missing-command", bin_root)));
}

fn formatSessionDiagnostic(alloc: Allocator, locale: i18n.Locale, diagnostic: session_store.DoctorDiagnostic) ![]u8 {
    var recovery_buffer: [1024]u8 = undefined;
    const recovery = try recoveryActionForSessionDiagnostic(locale, diagnostic.kind, diagnostic.session_id, &recovery_buffer);
    const kind = messages.label(locale, @tagName(diagnostic.kind));
    if (diagnostic.growth_bytes) |growth| {
        return messages.allocPrint(alloc, locale, .check_session_growth, .{ diagnostic.session_id, kind, diagnostic.bytes.?, growth, diagnostic.growth_frames.?, recovery });
    }
    if (diagnostic.bytes) |bytes| {
        return messages.allocPrint(alloc, locale, .check_session_bytes, .{ diagnostic.session_id, kind, bytes, recovery });
    }
    return messages.allocPrint(alloc, locale, .check_session, .{ diagnostic.session_id, kind, recovery });
}

fn mcpWarningDetail(alloc: Allocator, locale: i18n.Locale, warning: mcp_contract.ProfileConfigWarning, english: []u8) !LocalizedDetail {
    errdefer mem_utils.free(alloc, english);
    if (locale == .en) return .{ .english = english };
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try messages.format(&out.writer, locale, .check_mcp_warning, .{messages.label(locale, @tagName(warning.cause))});
    if (warning.key()) |key| try messages.format(&out.writer, locale, .check_key, .{key});
    try messages.format(&out.writer, locale, .check_matches, .{warning.additional_matches});
    return .{ .english = english, .localized = try out.toOwnedSlice(), .locale = locale };
}

fn formatConfigDiagnostic(alloc: Allocator, locale: i18n.Locale, diagnostic: config_runtime.ConfigDiagnostic) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try messages.format(&out.writer, locale, .check_config_diagnostic, .{
        config_runtime.configLayerLabel(diagnostic.layer, locale),
        config_runtime.diagnosticCauseLabel(diagnostic.cause, locale),
    });
    try config_runtime.writeDiagnosticMetadataLocalized(&out.writer, diagnostic, locale);
    return out.toOwnedSlice();
}

test "i18n doctor owns localized diagnostics without altering English details" {
    const alloc = std.testing.allocator;
    for ([_]i18n.Locale{ .zh, .ja }, [_][]const u8{ "设置选项无效", "設定の選択値が無効" }) |locale, expected| {
        var checks: std.ArrayList(Check) = .empty;
        defer {
            for (checks.items) |*check| check.deinit(alloc);
            checks.deinit(alloc);
        }
        const key = try mem_utils.dupe(alloc, "language");
        const diagnostics = [_]config_runtime.ConfigDiagnostic{.{ .layer = .user, .cause = .invalid_setting_choice, .setting_key = key }};
        try appendConfigDiagnosticChecks(&checks, alloc, locale, &diagnostics);
        // Details must not borrow the soon-to-be-deinitialized settings diagnostics.
        @memset(key, 'x');
        mem_utils.free(alloc, key);
        try std.testing.expect(std.mem.find(u8, checks.items[0].textDetail(locale), expected) != null);
        try std.testing.expect(std.mem.find(u8, checks.items[0].textDetail(locale), "language") != null);
        try std.testing.expectEqualStrings("user config diagnostic: invalid_setting_choice; key=language; value ignored; valid values: auto, en, zh, ja", checks.items[0].detail);
        try std.testing.expectEqualStrings(checks.items[0].detail, checks.items[0].textDetail(.en));
    }
}

test "i18n doctor uses the launch language, saved language, or system locale before collecting details" {
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try home.environ.put("LC_ALL", "ja_JP.UTF-8");
    const cases = [_]struct {
        settings: []const u8 = "{\"language\":\"zh\"}",
        explicit: ?i18n.Language = null,
        expected: i18n.Locale,
    }{
        .{ .expected = .zh },
        .{ .settings = "{\"language\":\"ja\"}", .expected = .ja },
        .{ .settings = "{\"language\":\"auto\"}", .expected = .ja },
        .{ .settings = "{}", .expected = .ja },
        .{ .explicit = .ja, .expected = .ja },
        .{ .explicit = .auto, .expected = .ja },
        .{ .settings = "{\"language\":\"ja\"}", .explicit = .en, .expected = .en },
    };
    for (cases) |case| {
        try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", case.settings);
        var snapshot = try collect(alloc, 24, .{ .failed = error.McpConfigInvalidJson }, case.explicit);
        defer snapshot.deinit(alloc);
        try std.testing.expectEqual(case.expected, snapshot.locale);
        const english_workspace = try messages.allocPrint(alloc, .en, .check_workspace, .{snapshot.workspace_root});
        defer alloc.free(english_workspace);
        const localized_workspace = try messages.allocPrint(alloc, case.expected, .check_workspace, .{snapshot.workspace_root});
        defer alloc.free(localized_workspace);
        try std.testing.expectEqualStrings(english_workspace, snapshot.checks[0].detail);
        try std.testing.expectEqual(case.expected, snapshot.checks[0].detail_locale);
        try std.testing.expectEqualStrings(localized_workspace, snapshot.checks[0].textDetail(snapshot.locale));
        var found_config = false;
        for (snapshot.checks) |check| {
            if (!std.mem.eql(u8, check.name, "config") or check.status != .ok) continue;
            found_config = true;
            try std.testing.expectEqual(case.expected, check.detail_locale);
            try std.testing.expect(std.mem.startsWith(u8, check.detail, messages.text(.en, .check_config_loaded)));
            try std.testing.expect(std.mem.startsWith(u8, check.textDetail(snapshot.locale), messages.text(case.expected, .check_config_loaded)));
        }
        try std.testing.expect(found_config);
    }
}
