const std = @import("std");
const test_tier = @import("test_tier");
const writeStoreFixture = @import("../shared/test_fixtures.zig").writeFixtureFile;
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const types = @import("../shared/types.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const context_limits = @import("context_limits.zig");
const project_config = @import("../mcp/project_config.zig");
const model_provider = @import("model_provider.zig");
const configured_provider = @import("configured_provider.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const output_style = @import("output_style.zig");
const i18n = @import("../i18n/i18n.zig");
const review_engine = @import("review_engine.zig");
const compaction_strategy = @import("compaction_strategy.zig");
const snapcompact_overflow = @import("snapcompact_overflow.zig");
const tool_call_mode = @import("tool_call_mode.zig");
const code_language = @import("code_language.zig");
const computer_native_tools = @import("computer_native_tools.zig");
const motion_level = @import("motion_level.zig");

const Allocator = std.mem.Allocator;
pub const max_settings_bytes: usize = 64 * 1024;
pub const max_model_bytes: usize = 1024;
const lock_deadline_ms: u64 = 2000;
const backup_keep_count: usize = 5;
const corrupt_keep_count: usize = 3;

pub const OpenMode = enum {
    read_only,
    writable,
};

pub const Availability = union(enum) {
    read_only_absent,
    writable,
    unavailable,
};

pub const AllowlistResetScope = enum {
    all,
    commands,
    tools,
    urls,
    web_fetch_domains,
};

pub const PermissionPatch = union(enum) {
    add: struct {
        category: []const u8,
        pattern: []const u8,
        action: types.PermissionAction,
    },
    remove: struct {
        category: []const u8,
        pattern: []const u8,
    },
    reset: AllowlistResetScope,
};

pub const PermissionScope = enum {
    user,
    local,
};

pub const PermissionMutation = struct {
    scope: PermissionScope,
    workspace_root: ?[]const u8,
    patch: PermissionPatch,
};

pub const WorkspaceDirectoryPatch = union(enum) {
    add: []const u8,
    remove: []const u8,
    clear,
};

pub const WorkspaceDirectoryMutation = struct {
    workspace_root: []const u8,
    patch: WorkspaceDirectoryPatch,
    observed_sources: []const workspace_access.SavedSource = &.{},
    command_line_directories: []const []const u8 = &.{},
};

pub const ProjectMcpMutation = struct {
    workspace_root: []const u8,
    action: project_config.ProjectMcpAction,
};

/// Profile consent. Missing fields retain privacy-preserving built-in defaults.
pub const TelemetrySettings = struct {
    enabled: bool = false,
    content: bool = false,

    pub fn fromJson(value: std.json.Value) !TelemetrySettings {
        if (value != .object) return error.InvalidTelemetryType;
        var settings: TelemetrySettings = .{};
        if (value.object.get("enabled")) |enabled| {
            if (enabled != .bool) return error.InvalidTelemetryEnabledType;
            settings.enabled = enabled.bool;
        }
        if (value.object.get("content")) |content| {
            if (content != .bool) return error.InvalidTelemetryContentType;
            settings.content = content.bool;
        }
        return settings;
    }
};

pub const UserSettingsPatch = struct {
    model_preference: ?ModelPreferencePatch = null,
    /// Seeds a default only if the profile has no saved choice for this provider.
    fallback_model: ?ModelPreferencePatch = null,
    /// Outer null leaves the preference untouched; inner null selects Default.
    review_model: ??[]const u8 = null,
    /// Outer null leaves the preference untouched; inner null follows the session model.
    code_llm_model: ??[]const u8 = null,
    provider: ?model_provider.ProviderId = null,
    permission_mode: ?types.PermissionMode = null,
    yolo_acknowledged: ?bool = null,
    effort: ?types.ReasoningEffort = null,
    reply_style: ?output_style.Style = null,
    language: ?i18n.Language = null,
    compaction: ?compaction_strategy.Strategy = null,
    auto_compaction: ?bool = null,
    /// Outer null leaves the preference untouched; inner null restores the built-in trigger.
    compaction_trigger_k: ??u32 = null,
    snapcompact_overflow: ?snapcompact_overflow.Policy = null,
    tool_call_mode: ?tool_call_mode.Mode = null,
    computer_use: ?bool = null,
    computer_virtual_desktop: ?bool = null,
    computer_native_tools: ?computer_native_tools.ComputerNativeTools = null,
    code_language: ?code_language.Language = null,
    fast_mode: ?bool = null,
    update_check: ?bool = null,
    animations: ?motion_level.MotionLevel = null,
    theme: ?[]const u8 = null,
    asr_url: ?[]const u8 = null,
    prompt_history_enabled: ?bool = null,
    session_search: ?bool = null,
    architecture: ?bool = null,
    shinu: ?bool = null,
    daemon_autostart: ?bool = null,
    remote_access: ?bool = null,
    telemetry_enabled: ?bool = null,
    telemetry_content: ?bool = null,
    cot_review: ?bool = null,
    progress_tracker: ?bool = null,
    prompt_correction: ?bool = null,
    speculation: ?bool = null,
    review_engine: ?review_engine.Engine = null,
    file_snapshots: ?bool = null,
    notification_turn_end: ?bool = null,
    notification_attention_required: ?bool = null,
    notification_max: ?bool = null,

    fn isEmpty(self: UserSettingsPatch) bool {
        return self.model_preference == null and
            self.fallback_model == null and
            self.review_model == null and
            self.code_llm_model == null and
            self.provider == null and
            self.permission_mode == null and
            self.yolo_acknowledged == null and
            self.effort == null and
            self.reply_style == null and
            self.language == null and
            self.compaction == null and
            self.auto_compaction == null and
            self.compaction_trigger_k == null and
            self.snapcompact_overflow == null and
            self.tool_call_mode == null and
            self.computer_use == null and
            self.computer_virtual_desktop == null and
            self.computer_native_tools == null and
            self.code_language == null and
            self.fast_mode == null and
            self.update_check == null and
            self.animations == null and
            self.theme == null and
            self.asr_url == null and
            self.prompt_history_enabled == null and
            self.session_search == null and
            self.architecture == null and
            self.shinu == null and
            self.daemon_autostart == null and
            self.remote_access == null and
            self.telemetry_enabled == null and
            self.telemetry_content == null and
            self.cot_review == null and
            self.progress_tracker == null and
            self.prompt_correction == null and
            self.speculation == null and
            self.review_engine == null and
            self.file_snapshots == null and
            self.notification_turn_end == null and
            self.notification_attention_required == null and
            self.notification_max == null;
    }
};

/// Add-only connection definition. Strings are borrowed for the duration of
/// addProvider; auth describes only the header, never the credential.
/// Model is optional on input, but must be resolved before saving.
pub const ProviderAddition = struct {
    id: []const u8,
    protocol: configured_provider.Protocol,
    base_url: []const u8,
    auth: configured_provider.Auth,
    model: ?[]const u8 = null,
    model_is_discovered: bool = false,
};

pub const ModelPreferencePatch = struct {
    provider: model_provider.ProviderId,
    model: []const u8,
};

pub const SettingsScope = enum {
    user,
    local,
};

pub const CommittedSettings = struct {
    scope: SettingsScope,
    permission_rules_removed: usize = 0,
    authority_reduced: bool = false,
};

pub const CommitOutcome = union(enum) {
    unchanged,
    committed: CommittedSettings,
};

pub const PrimaryLoad = union(enum) {
    absent,
    valid: []u8,
    invalid,
    oversized,

    pub fn deinit(self: *PrimaryLoad, alloc: Allocator) void {
        if (self.* == .valid) mem_utils.free(alloc, self.valid);
        self.* = undefined;
    }
};

/// Bounded, securely opened profile bytes for selective readers. Callers must
/// validate the JSON themselves; no setting values are decoded by this view.
pub const RawPrimary = union(enum) {
    absent,
    bytes: []u8,
    oversized,

    pub fn deinit(self: *RawPrimary, alloc: Allocator) void {
        if (self.* == .bytes) mem_utils.free(alloc, self.bytes);
        self.* = undefined;
    }
};

const PatchApplication = struct {
    changed: bool = false,
    authority_reduced: bool = false,
    permission_rules_removed: usize = 0,
    retained_model: ?[]const u8 = null,
};

const MutationResult = struct {
    outcome: CommitOutcome,
    retained_model: ?[]u8 = null,
};

const SettingsMutation = union(enum) {
    user: UserSettingsPatch,
    provider_default: ModelPreferencePatch,
    provider_addition: ProviderAddition,
    workspace_directory: WorkspaceDirectoryMutation,
    permission: PermissionMutation,
    project_mcp: ProjectMcpMutation,

    fn operation(self: SettingsMutation) []const u8 {
        return switch (self) {
            .user => "user_patch",
            .provider_default => "provider_default",
            .provider_addition => "provider_addition",
            .workspace_directory => "workspace_directory_patch",
            .permission => "permission_patch",
            .project_mcp => "project_mcp_patch",
        };
    }

    fn scope(self: SettingsMutation) SettingsScope {
        return switch (self) {
            .user, .provider_default, .provider_addition => .user,
            .workspace_directory => .local,
            .permission => |mutation| switch (mutation.scope) {
                .user => .user,
                .local => .local,
            },
            .project_mcp => .local,
        };
    }

    fn mutationMode(self: SettingsMutation) []const u8 {
        return switch (self) {
            .user => |patch| if (patch.prompt_history_enabled != null)
                "commit_first"
            else
                "runtime_first",
            .provider_default => "commit_first",
            .provider_addition => "commit_first",
            .workspace_directory => "commit_first",
            .permission => "commit_first",
            .project_mcp => "commit_first",
        };
    }

    fn isEmpty(self: SettingsMutation) bool {
        return switch (self) {
            .user => |patch| patch.isEmpty(),
            .provider_default => false,
            .provider_addition => false,
            .workspace_directory => false,
            .permission => false,
            .project_mcp => false,
        };
    }
};

/// Reads only the profile-global preference, without loading provider routes.
/// A missing profile or key keeps daemon login autostart disabled.
pub fn readDaemonAutostart(alloc: Allocator) !bool {
    return readProfileBool(alloc, "daemon_autostart", false);
}

/// Remote access is profile-global and defaults on. A malformed preference
/// is not equivalent to a missing one; the daemon fails closed on error.
pub fn readRemoteAccess(alloc: Allocator) !bool {
    return readProfileBool(alloc, "remote_access", true);
}

fn readProfileBool(alloc: Allocator, key: []const u8, default: bool) !bool {
    const home = io_mod.getenv("HOME") orelse return error.HomeNotSet;
    var store = try Store.initFromHome(alloc, home, .read_only);
    defer store.deinit(alloc);
    var primary = try store.loadPrimary(alloc);
    defer primary.deinit(alloc);
    switch (primary) {
        .absent => return default,
        .invalid => return error.InvalidSettingsFormat,
        .oversized => return error.SettingsTooLarge,
        .valid => |bytes| {
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
            defer parsed.deinit();
            if (parsed.value != .object) return error.InvalidSettingsFormat;
            const value = parsed.value.object.get(key) orelse return default;
            if (value != .bool) return error.InvalidSettingsFormat;
            return value.bool;
        },
    }
}

/// Persists only the preference. The daemon calls this after OS registration.
pub fn writeDaemonAutostart(alloc: Allocator, enabled: bool) !void {
    const home = io_mod.getenv("HOME") orelse return error.HomeNotSet;
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    _ = try store.applyUserPatch(alloc, .{ .daemon_autostart = enabled });
}

pub const Store = struct {
    durable_home: ?io_mod.VerifiedDir,
    display_root: []u8,
    availability: Availability,
    mode: OpenMode,
    commit_count: usize = 0,
    forced_fingerprint_conflicts: usize = 0,
    fail_parent_sync_after_rename: bool = false,

    fn initReadOnlyAbsent(alloc: Allocator, home_path: []const u8) !Store {
        return .{
            .durable_home = null,
            .display_root = try profile_paths.rootDir(alloc, home_path),
            .availability = .read_only_absent,
            .mode = .read_only,
        };
    }

    pub fn initFromHome(alloc: Allocator, home_path: []const u8, mode: OpenMode) !Store {
        const zio = io_mod.getIo();
        var home = std.Io.Dir.openDirAbsolute(zio, home_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => {
                if (mode == .read_only) return initReadOnlyAbsent(alloc, home_path);
                return err;
            },
            else => return err,
        };
        defer home.close(zio);

        var durable_home = home.openDir(zio, profile_paths.root_dir_name, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => blk: {
                if (mode == .read_only) return initReadOnlyAbsent(alloc, home_path);

                var verified_home = io_mod.VerifiedDir{
                    .dir = try std.Io.Dir.openDirAbsolute(zio, home_path, .{ .iterate = true }),
                };
                defer verified_home.close();
                const created = try io_mod.openOrCreateVerifiedPrivateDir(&verified_home, profile_paths.root_dir_name);
                break :blk created.dir;
            },
            error.NotDir, error.SymLinkLoop => return error.DurablePathUnsafe,
            else => return err,
        };
        errdefer durable_home.close(zio);

        if (mode == .writable) {
            durable_home.setPermissions(zio, io_mod.private_dir_permissions) catch {
                return error.PrivateStatePermissionsUnsupported;
            };
        }
        const stat = try durable_home.stat(zio);
        if (stat.kind != .directory) return error.DurablePathUnsafe;
        if (@import("builtin").os.tag != .windows) {
            const durable_mode = stat.permissions.toMode() & 0o777;
            if (mode == .writable and durable_mode != 0o700) {
                return error.PrivateStatePermissionsUnsupported;
            }
            if (mode == .read_only and durableModeWritableByGroupOrOther(durable_mode)) {
                return error.PrivateStatePermissionsUnsupported;
            }
        }

        return .{
            .durable_home = .{ .dir = durable_home },
            .display_root = try io_mod.dirRealpathAlloc(alloc, durable_home, "."),
            .availability = .writable,
            .mode = mode,
        };
    }

    pub fn deinit(self: *Store, alloc: Allocator) void {
        if (self.durable_home) |*dir| dir.close();
        mem_utils.free(alloc, self.display_root);
        self.* = undefined;
    }

    pub fn loadPrimary(self: *Store, alloc: Allocator) !PrimaryLoad {
        var raw = try self.loadRawPrimary(alloc);
        switch (raw) {
            .absent => return .absent,
            .oversized => return .oversized,
            .bytes => |bytes| {
                raw = .absent;
                errdefer mem_utils.free(alloc, bytes);
                var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    mem_utils.free(alloc, bytes);
                    return .invalid;
                };
                defer parsed.deinit();
                if (parsed.value != .object) {
                    mem_utils.free(alloc, bytes);
                    return .invalid;
                }
                return .{ .valid = bytes };
            },
        }
    }

    pub fn applyUserPatch(
        self: *Store,
        alloc: Allocator,
        patch: UserSettingsPatch,
    ) !CommitOutcome {
        return (try self.applyMutation(alloc, .{ .user = patch })).outcome;
    }

    /// Fills a missing profile default. If a saved choice wins, returns its
    /// owned ID; null means the proposed model was saved.
    pub fn saveDiscoveredDefault(self: *Store, alloc: Allocator, preference: ModelPreferencePatch) !?[]u8 {
        return (try self.applyMutation(alloc, .{ .provider_default = preference })).retained_model;
    }

    /// Adds one connection without selecting it or migrating unrelated settings.
    /// Existing IDs return ProviderAlreadyExists, even for identical definitions.
    /// Returns the owned model ID if an existing default took precedence.
    pub fn addProvider(self: *Store, alloc: Allocator, addition: ProviderAddition) !?[]u8 {
        return (try self.applyMutation(alloc, .{ .provider_addition = addition })).retained_model;
    }

    pub fn applyPermissionPatch(
        self: *Store,
        alloc: Allocator,
        mutation: PermissionMutation,
    ) !CommitOutcome {
        return (try self.applyMutation(alloc, .{ .permission = mutation })).outcome;
    }

    pub fn applyWorkspaceDirectoryPatch(
        self: *Store,
        alloc: Allocator,
        mutation: WorkspaceDirectoryMutation,
    ) !CommitOutcome {
        return (try self.applyMutation(alloc, .{ .workspace_directory = mutation })).outcome;
    }

    pub fn applyProjectMcpMutation(
        self: *Store,
        alloc: Allocator,
        mutation: ProjectMcpMutation,
    ) !CommitOutcome {
        return (try self.applyMutation(alloc, .{ .project_mcp = mutation })).outcome;
    }

    fn applyMutation(
        self: *Store,
        alloc: Allocator,
        mutation: SettingsMutation,
    ) !MutationResult {
        const operation = mutation.operation();
        const mutation_mode = mutation.mutationMode();
        return self.applyMutationImpl(alloc, mutation, operation, mutation_mode) catch |err| {
            telemetry.log(
                .err,
                "config",
                .{},
                "settings operation={s} path_category=user_settings scope={s} mutation_mode={s} outcome=failed error={s}",
                .{ operation, @tagName(mutation.scope()), mutation_mode, @errorName(err) },
            );
            return err;
        };
    }

    fn applyMutationImpl(
        self: *Store,
        alloc: Allocator,
        mutation: SettingsMutation,
        operation: []const u8,
        mutation_mode: []const u8,
    ) !MutationResult {
        if (self.mode != .writable or self.durable_home == null) return error.SettingsStoreUnavailable;
        try validateMutation(mutation);
        if (mutation.isEmpty()) {
            telemetry.log(
                .debug,
                "config",
                .{},
                "settings operation={s} path_category=user_settings scope={s} mutation_mode={s} outcome=unchanged error=none",
                .{ operation, @tagName(mutation.scope()), mutation_mode },
            );
            return .{ .outcome = .unchanged };
        }

        var lock = io_mod.acquireTimedAdvisoryLock(&self.durable_home.?, "settings.lock", lock_deadline_ms) catch |err| switch (err) {
            error.LockBusy => return error.SettingsLockBusy,
            error.LockUnsupported => return error.SettingsLockUnsupported,
            else => return err,
        };
        defer lock.release();

        var attempt: usize = 0;
        while (attempt < 3) : (attempt += 1) {
            var primary = try self.loadRawPrimary(alloc);
            defer primary.deinit(alloc);

            const existing = switch (primary) {
                .absent => null,
                .oversized => return error.SettingsPrimaryTooLarge,
                .bytes => |bytes| bytes,
            };

            const original_fingerprint = fingerprintOptional(existing);
            var arena_state = std.heap.ArenaAllocator.init(alloc);
            defer mem_utils.deinit_arena(arena_state);
            const arena = arena_state.allocator();

            var root = if (existing) |bytes|
                (std.json.parseFromSlice(std.json.Value, arena, bytes, .{}) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    self.copyCorruptBestEffort(alloc, bytes);
                    return error.InvalidSettingsFormat;
                }).value
            else
                std.json.Value{ .object = .empty };
            if (root != .object) {
                if (existing) |bytes| self.copyCorruptBestEffort(alloc, bytes);
                return error.InvalidSettingsFormat;
            }

            const application = try applyMutationToRoot(arena, &root, mutation);
            const consent: ?TelemetrySettings = if (mutation == .user and
                (mutation.user.telemetry_enabled != null or mutation.user.telemetry_content != null))
                try TelemetrySettings.fromJson(root.object.get("telemetry").?)
            else
                null;
            if (!application.changed) {
                telemetry.log(
                    .debug,
                    "config",
                    .{},
                    "settings operation={s} path_category=user_settings scope={s} mutation_mode={s} outcome=unchanged error=none",
                    .{ operation, @tagName(mutation.scope()), mutation_mode },
                );
                if (consent) |settings| telemetry.configure(.{ .enabled = settings.enabled, .content = settings.content });
                return .{
                    .outcome = .unchanged,
                    .retained_model = if (application.retained_model) |model| try alloc.dupe(u8, model) else null,
                };
            }

            const candidate = try serializeJson(alloc, root);
            defer mem_utils.free(alloc, candidate);
            if (candidate.len > max_settings_bytes) return error.SettingsTooLarge;
            try validateCandidate(alloc, candidate, mutation);

            if (self.forced_fingerprint_conflicts > 0) {
                self.forced_fingerprint_conflicts -= 1;
                continue;
            }

            var latest = try self.loadRawPrimary(alloc);
            defer latest.deinit(alloc);
            const latest_bytes = switch (latest) {
                .absent => null,
                .oversized => return error.SettingsPrimaryTooLarge,
                .bytes => |bytes| bytes,
            };
            const latest_fingerprint = fingerprintOptional(latest_bytes);
            if (!std.mem.eql(u8, &original_fingerprint, &latest_fingerprint)) continue;

            if (existing) |bytes| self.createBackupBestEffort(alloc, bytes);

            var precommit = try self.loadRawPrimary(alloc);
            defer precommit.deinit(alloc);
            const precommit_bytes = switch (precommit) {
                .absent => null,
                .oversized => return error.SettingsPrimaryTooLarge,
                .bytes => |bytes| bytes,
            };
            const precommit_fingerprint = fingerprintOptional(precommit_bytes);
            if (!std.mem.eql(u8, &original_fingerprint, &precommit_fingerprint)) continue;

            const retained_model = if (application.retained_model) |model| try alloc.dupe(u8, model) else null;
            errdefer if (retained_model) |model| alloc.free(model);
            const durable_ops = if (self.fail_parent_sync_after_rename)
                io_mod.DurableOps{ .ctx = self, .sync_dir = failStoreParentSync }
            else
                io_mod.DurableOps{};
            io_mod.durableReplaceVerifiedWithOps(
                alloc,
                &self.durable_home.?,
                "settings.json",
                candidate,
                durable_ops,
            ) catch |err| switch (err) {
                error.DurableReplacePostRenameFailed => return error.SettingsCommitIndeterminate,
                error.DurableReplacePreRenameFailed => return error.SettingsCommitFailed,
                else => return err,
            };
            self.commit_count += 1;
            if (consent) |settings| telemetry.configure(.{ .enabled = settings.enabled, .content = settings.content });
            telemetry.log(
                .info,
                "config",
                .{},
                "settings operation={s} path_category=user_settings scope={s} mutation_mode={s} outcome=committed permission_rules_removed={d} error=none",
                .{
                    operation,
                    @tagName(mutation.scope()),
                    mutation_mode,
                    application.permission_rules_removed,
                },
            );
            return .{
                .outcome = .{ .committed = .{
                    .scope = mutation.scope(),
                    .permission_rules_removed = application.permission_rules_removed,
                    .authority_reduced = application.authority_reduced,
                } },
                .retained_model = retained_model,
            };
        }
        return error.SettingsConcurrentModification;
    }

    pub fn readPrimaryForTest(self: *Store, alloc: Allocator) ![]u8 {
        var raw = try self.loadRawPrimary(alloc);
        defer raw.deinit(alloc);
        return switch (raw) {
            .bytes => |bytes| blk: {
                raw = .absent;
                break :blk bytes;
            },
            .absent => error.FileNotFound,
            .oversized => error.SettingsPrimaryTooLarge,
        };
    }

    pub fn primaryStatForTest(self: *Store) !std.Io.File.Stat {
        const dir = self.durable_home orelse return error.FileNotFound;
        return dir.dir.statFile(io_mod.getIo(), "settings.json", .{ .follow_symlinks = false });
    }

    pub fn commitCountForTest(self: *const Store) usize {
        return self.commit_count;
    }

    pub fn forceFingerprintConflictsForTest(self: *Store, count: usize) void {
        self.forced_fingerprint_conflicts = count;
    }

    pub fn failParentSyncAfterRenameForTest(self: *Store) void {
        self.fail_parent_sync_after_rename = true;
    }

    pub fn newestValidBackupPath(self: *Store, alloc: Allocator) !?[]u8 {
        if (self.durable_home == null) return null;
        var backups = self.durable_home.?.dir.openDir(io_mod.getIo(), profile_paths.backups_dir_name, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => return null,
            error.NotDir, error.SymLinkLoop => return error.DurablePathUnsafe,
            else => return err,
        };
        defer backups.close(io_mod.getIo());

        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |name| mem_utils.free(alloc, name);
            names.deinit(alloc);
        }
        var iterator = backups.iterate();
        while (try iterator.next(io_mod.getIo())) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "settings.json.backup.")) continue;
            if (parseSequence(entry.name) == null) continue;
            try names.append(alloc, try mem_utils.dupe(alloc, entry.name));
        }
        sort_utils.sort([]u8, names.items, {}, struct {
            fn lessThan(_: void, lhs: []u8, rhs: []u8) bool {
                return backupNameNewerThan(lhs, rhs);
            }
        }.lessThan);

        for (names.items) |name| {
            const stat = backups.statFile(io_mod.getIo(), name, .{ .follow_symlinks = false }) catch continue;
            if (stat.kind != .file or stat.nlink != 1 or stat.size > max_settings_bytes) continue;
            var file = io_mod.openFileNoFollow(backups, name, .{
                .allow_directory = false,
                .follow_symlinks = false,
                .resolve_beneath = true,
            }) catch continue;
            defer file.close(io_mod.getIo());
            const bytes = io_mod.readFileToEnd(alloc, &file, max_settings_bytes + 1) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer mem_utils.free(alloc, bytes);
            var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            return try std.fs.path.join(alloc, &.{ self.display_root, profile_paths.backups_dir_name, name });
        }
        return null;
    }

    pub fn loadRawPrimary(self: *Store, alloc: Allocator) !RawPrimary {
        if (self.durable_home == null) return .absent;
        const zio = io_mod.getIo();
        const open_mode: std.Io.Dir.OpenFileOptions.Mode =
            if (self.mode == .writable) .read_write else .read_only;
        var file = io_mod.openExistingRegularFile(
            self.durable_home.?.dir,
            "settings.json",
            open_mode,
        ) catch |err| switch (err) {
            error.FileNotFound => return .absent,
            error.SymLinkLoop, error.IsDir, error.NotDir => return error.DurablePathUnsafe,
            else => return err,
        };
        defer file.close(zio);

        const stat = try file.stat(zio);
        try io_mod.verifyOpenedRegularFile(stat, open_mode);
        if (self.mode == .writable) {
            file.setPermissions(zio, io_mod.private_file_permissions) catch {
                return error.PrivateStatePermissionsUnsupported;
            };
        }
        const verified_stat = if (self.mode == .writable) try file.stat(zio) else stat;
        if (@import("builtin").os.tag != .windows) {
            const primary_mode = verified_stat.permissions.toMode() & 0o777;
            if (self.mode == .writable and primary_mode != 0o600) {
                return error.PrivateStatePermissionsUnsupported;
            }
            if (self.mode == .read_only and durableModeWritableByGroupOrOther(primary_mode)) {
                return error.PrivateStatePermissionsUnsupported;
            }
        }
        if (verified_stat.size > max_settings_bytes) return .oversized;
        return .{ .bytes = try io_mod.readFileToEnd(alloc, &file, max_settings_bytes + 1) };
    }

    fn createBackupBestEffort(self: *Store, alloc: Allocator, bytes: []const u8) void {
        self.createSequencedCopy(alloc, "backup", bytes, backup_keep_count) catch |err| {
            telemetry.log(.warn, "config", .{}, "settings backup skipped err={s}", .{@errorName(err)});
        };
    }

    fn copyCorruptBestEffort(self: *Store, alloc: Allocator, bytes: []const u8) void {
        self.createSequencedCopy(alloc, "corrupt", bytes, corrupt_keep_count) catch |err| {
            telemetry.log(.warn, "config", .{}, "settings corrupt copy skipped err={s}", .{@errorName(err)});
        };
    }

    fn durableModeWritableByGroupOrOther(mode: std.posix.mode_t) bool {
        return mode & 0o022 != 0;
    }

    fn createSequencedCopy(
        self: *Store,
        alloc: Allocator,
        kind: []const u8,
        bytes: []const u8,
        keep_count: usize,
    ) !void {
        var backups = try io_mod.openOrCreateVerifiedPrivateDir(&self.durable_home.?, profile_paths.backups_dir_name);
        defer backups.close();
        if (std.mem.eql(u8, kind, "corrupt") and try containsCopyWithFingerprint(alloc, backups.dir, kind, bytes)) return;

        const sequence = try nextBackupSequence(backups.dir);
        var random_bytes: [16]u8 = undefined;
        io_mod.getIo().random(&random_bytes);
        const random_hex = std.fmt.bytesToHex(random_bytes, .lower);
        const name = try std.fmt.allocPrint(
            alloc,
            "settings.json.{s}.{d}-{x:0>16}-{s}",
            .{ kind, io_mod.milliTimestamp(), sequence, random_hex },
        );
        defer mem_utils.free(alloc, name);
        try io_mod.durableReplaceVerified(alloc, &backups, name, bytes);
        try pruneSequencedCopies(alloc, backups.dir, kind, keep_count);
    }
};

fn failStoreParentSync(_: ?*anyopaque, _: std.Io.Dir) anyerror!void {
    return error.InjectedParentSyncFailure;
}

fn validateWorkspaceRoot(workspace_root: []const u8) !void {
    if (workspace_root.len == 0 or workspace_root.len > std.fs.max_path_bytes) return error.InvalidDurableField;
    if (!std.fs.path.isAbsolute(workspace_root) or !std.unicode.utf8ValidateSlice(workspace_root)) {
        return error.InvalidDurableField;
    }
}

fn validateMutation(mutation: SettingsMutation) !void {
    switch (mutation) {
        .user => |patch| try validateUserPatch(patch),
        .provider_default => |preference| try validateModel(preference.model),
        .provider_addition => |addition| try validateProviderAddition(addition),
        .workspace_directory => |workspace| {
            try validateWorkspaceRoot(workspace.workspace_root);
            if (workspace.observed_sources.len > workspace_access.max_additional_directories) {
                return error.InvalidDurableField;
            }
            for (workspace.observed_sources, 0..) |source, index| {
                if (!validAdditionalDirectoryPath(source.source) or
                    !validAdditionalDirectoryPath(source.identity))
                {
                    return error.InvalidDurableField;
                }
                for (workspace.observed_sources[0..index]) |previous| {
                    if (std.mem.eql(u8, source.source, previous.source)) {
                        return error.InvalidDurableField;
                    }
                }
            }
            if (workspace.command_line_directories.len > workspace_access.max_additional_directories) {
                return error.InvalidDurableField;
            }
            for (workspace.command_line_directories) |path| {
                if (!validAdditionalDirectoryPath(path)) return error.InvalidDurableField;
            }
            switch (workspace.patch) {
                .add, .remove => |path| if (!validAdditionalDirectoryPath(path)) {
                    return error.InvalidDurableField;
                },
                .clear => {},
            }
        },
        .permission => |permission| switch (permission.scope) {
            .user => if (permission.workspace_root != null) return error.InvalidDurableField,
            .local => {
                const workspace_root = permission.workspace_root orelse return error.InvalidDurableField;
                try validateWorkspaceRoot(workspace_root);
            },
        },
        .project_mcp => |project_mcp| {
            try validateWorkspaceRoot(project_mcp.workspace_root);
            switch (project_mcp.action) {
                .approve, .reject => |name| {
                    if (name.len == 0 or name.len > 1024 or
                        !std.unicode.utf8ValidateSlice(name) or
                        std.mem.findScalar(u8, name, 0) != null)
                    {
                        return error.InvalidDurableField;
                    }
                },
                .approve_all, .reset => {},
            }
        },
    }
}

pub fn validateProviderAddition(addition: ProviderAddition) !void {
    try configured_provider.validate_id(addition.id);
    _ = try configured_provider.validate_base_url(addition.protocol, addition.base_url);
    if (addition.model) |model| try configured_provider.validate_model_id(model);
}

pub fn validateModel(model: []const u8) !void {
    if (model.len == 0 or model.len > max_model_bytes or !std.unicode.utf8ValidateSlice(model)) {
        return error.InvalidDurableField;
    }
    if (!std.mem.eql(u8, model, std.mem.trim(u8, model, " \t\r\n"))) return error.InvalidDurableField;
    for (model) |byte| {
        if (std.ascii.isControl(byte)) return error.InvalidDurableField;
    }
}

fn validateUserPatch(patch: UserSettingsPatch) !void {
    if (patch.model_preference) |preference| try validateModel(preference.model);
    if (patch.fallback_model) |fallback| try validateModel(fallback.model);
    if (patch.review_model) |selection| if (selection) |model| try validateModel(model);
    if (patch.code_llm_model) |selection| if (selection) |model| try validateModel(model);
    if (patch.compaction_trigger_k) |selection| {
        if (selection) |trigger_k| {
            if (trigger_k < 1 or trigger_k > 10000) return error.InvalidDurableField;
        }
    }
}

fn validAdditionalDirectoryPath(path: []const u8) bool {
    return path.len > 0 and path.len <= std.fs.max_path_bytes and
        std.fs.path.isAbsolute(path) and std.unicode.utf8ValidateSlice(path) and
        std.mem.findScalar(u8, path, 0) == null;
}

// The shared file writer cannot own a guard for the caller's test lifetime.
// Scope suppression per test; sync-failure and indeterminate tests keep real sync.
test "computer profile user patches persist booleans without rewriting workspace overrides" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try writeStoreFixture(tmp.dir, ".reirin/settings.json", "{\"future\":7,\"workspaces\":{\"/workspace\":{\"computer_use\":false,\"computer_virtual_desktop\":true}}}\n");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    try std.testing.expect((UserSettingsPatch{}).isEmpty());
    for ([_]bool{ true, false }) |enabled| {
        const patch: UserSettingsPatch = .{ .computer_use = enabled, .computer_virtual_desktop = enabled };
        try std.testing.expect(!patch.isEmpty());
        const outcome = try store.applyUserPatch(alloc, patch);
        try std.testing.expect(outcome == .committed);
        const bytes = try store.readPrimaryForTest(alloc);
        defer alloc.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(enabled, parsed.value.object.get("computer_use").?.bool);
        try std.testing.expectEqual(enabled, parsed.value.object.get("computer_virtual_desktop").?.bool);
        try std.testing.expect(parsed.value.object.get("workspaces").?.object.get("/workspace").?.object.get("computer_virtual_desktop").?.bool);
        try std.testing.expectEqual(@as(i64, 7), parsed.value.object.get("future").?.integer);
        try std.testing.expect(!parsed.value.object.get("workspaces").?.object.get("/workspace").?.object.get("computer_use").?.bool);
        const repeated = try store.applyUserPatch(alloc, patch);
        try std.testing.expect(repeated == .unchanged);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, ".reirin.json", .{}));
}

test "boolean user patches persist both states and preserve workspace overrides" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    try std.testing.expect((UserSettingsPatch{}).isEmpty());

    inline for (.{ "auto_compaction", "session_search", "architecture", "shinu", "progress_tracker", "daemon_autostart", "remote_access" }) |field| {
        errdefer std.debug.print("boolean user patch field: {s}\n", .{field});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, ".reirin");
        try writeStoreFixture(tmp.dir, ".reirin/settings.json", "{\"compaction_trigger_k\":128,\"future\":7,\"workspaces\":{\"/workspace\":{\"" ++ field ++ "\":false,\"compaction_trigger_k\":64}}}\n");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);
        var store = try Store.initFromHome(alloc, home, .writable);
        defer store.deinit(alloc);

        for ([_]bool{ true, false }) |enabled| {
            var patch: UserSettingsPatch = .{};
            @field(patch, field) = enabled;
            try std.testing.expect(!patch.isEmpty());
            try std.testing.expect(try store.applyUserPatch(alloc, patch) == .committed);
            const bytes = try store.readPrimaryForTest(alloc);
            defer alloc.free(bytes);
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
            defer parsed.deinit();
            const root = parsed.value.object;
            try std.testing.expectEqual(enabled, root.get(field).?.bool);
            try std.testing.expectEqual(@as(i64, 128), root.get("compaction_trigger_k").?.integer);
            try std.testing.expectEqual(@as(i64, 7), root.get("future").?.integer);
            const workspace = root.get("workspaces").?.object.get("/workspace").?.object;
            try std.testing.expect(!workspace.get(field).?.bool);
            try std.testing.expectEqual(@as(i64, 64), workspace.get("compaction_trigger_k").?.integer);
            try std.testing.expect(try store.applyUserPatch(alloc, patch) == .unchanged);
        }

        const before_conflict = try store.readPrimaryForTest(alloc);
        defer alloc.free(before_conflict);
        store.forceFingerprintConflictsForTest(3);
        var conflict_patch: UserSettingsPatch = .{ .effort = types.ReasoningEffort.literal("high") };
        @field(conflict_patch, field) = true;
        try std.testing.expectError(error.SettingsConcurrentModification, store.applyUserPatch(alloc, conflict_patch));
        const after_conflict = try store.readPrimaryForTest(alloc);
        defer alloc.free(after_conflict);
        try std.testing.expectEqualStrings(before_conflict, after_conflict);
        try std.testing.expectEqual(@as(usize, 2), store.commitCountForTest());
    }
}

test "tool call mode user patch persists a profile choice" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    for ([_]tool_call_mode.Mode{ .code, .native }) |mode| {
        _ = try store.applyUserPatch(alloc, .{ .tool_call_mode = mode });
        const bytes = try store.readPrimaryForTest(alloc);
        defer alloc.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(mode.id(), parsed.value.object.get("tool_call_mode").?.string);
        try std.testing.expect(parsed.value.object.get("workspaces") == null);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, ".reirin.json", .{}));
}

test "code language user patch persists profile choices without rewriting workspace overrides" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try writeStoreFixture(tmp.dir, ".reirin/settings.json", "{\"future\":7,\"tool_call_mode\":\"native\",\"workspaces\":{\"/workspace\":{\"code_language\":\"lua\"}}}\n");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    for ([_]code_language.Language{ .python, .lua, .javascript }) |language| {
        var store = try Store.initFromHome(alloc, home, .writable);
        defer store.deinit(alloc);
        const outcome = try store.applyUserPatch(alloc, .{ .code_language = language });
        try std.testing.expect(outcome == .committed);
        const bytes = try store.readPrimaryForTest(alloc);
        defer alloc.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(language.id(), parsed.value.object.get("code_language").?.string);
        try std.testing.expectEqualStrings("native", parsed.value.object.get("tool_call_mode").?.string);
        try std.testing.expectEqual(@as(i64, 7), parsed.value.object.get("future").?.integer);
        try std.testing.expectEqualStrings("lua", parsed.value.object.get("workspaces").?.object.get("/workspace").?.object.get("code_language").?.string);
        const repeated = try store.applyUserPatch(alloc, .{ .code_language = language });
        try std.testing.expect(repeated == .unchanged);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, ".reirin.json", .{}));
}

test "computer native tools user patch persists choices without rewriting workspace overrides" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try writeStoreFixture(tmp.dir, ".reirin/settings.json", "{\"future\":7,\"computer_use\":true,\"workspaces\":{\"/workspace\":{\"computer_native_tools\":\"off\"}}}\n");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    for (std.enums.values(computer_native_tools.ComputerNativeTools)) |mode| {
        var store = try Store.initFromHome(alloc, home, .writable);
        defer store.deinit(alloc);
        const patch: UserSettingsPatch = .{ .computer_native_tools = mode };
        try std.testing.expect(!patch.isEmpty());
        const outcome = try store.applyUserPatch(alloc, patch);
        try std.testing.expect(outcome == .committed);
        const bytes = try store.readPrimaryForTest(alloc);
        defer alloc.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(mode.id(), parsed.value.object.get("computer_native_tools").?.string);
        try std.testing.expect(parsed.value.object.get("computer_use").?.bool);
        try std.testing.expectEqual(@as(i64, 7), parsed.value.object.get("future").?.integer);
        try std.testing.expectEqualStrings("off", parsed.value.object.get("workspaces").?.object.get("/workspace").?.object.get("computer_native_tools").?.string);
        const repeated = try store.applyUserPatch(alloc, patch);
        try std.testing.expect(repeated == .unchanged);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, ".reirin.json", .{}));
}

test "animations user patch persists level ids" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try writeStoreFixture(tmp.dir, ".reirin/settings.json", "{\"animations\":\"off\"}\n");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    for ([_]motion_level.MotionLevel{ .subtle, .full, .off }) |level| {
        const patch: UserSettingsPatch = .{ .animations = level };
        try std.testing.expect(!patch.isEmpty());
        var store = try Store.initFromHome(alloc, home, .writable);
        defer store.deinit(alloc);
        const outcome = try store.applyUserPatch(alloc, patch);
        try std.testing.expect(outcome == .committed);
        const bytes = try store.readPrimaryForTest(alloc);
        defer alloc.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(level.id(), parsed.value.object.get("animations").?.string);
        const repeated = try store.applyUserPatch(alloc, patch);
        try std.testing.expect(repeated == .unchanged);
    }
}

const test_provider = model_provider.ProviderId.named("local");
const test_provider_addition = ProviderAddition{
    .id = "new_connection",
    .protocol = .@"openai-chat-completions",
    .base_url = "http://localhost:11434/v1",
    .auth = .none,
    .model = "org/model:latest",
};

fn expectProviderAddition(alloc: Allocator, root: std.json.Value, addition: ProviderAddition) !void {
    var registry = try configured_provider.Registry.parse(alloc, root.object.get("providers").?);
    defer registry.deinit(alloc);
    const definition = registry.get(addition.id).?;
    try std.testing.expectEqual(addition.protocol, definition.protocol);
    try std.testing.expectEqual(addition.auth, definition.auth);
    const auth_object = root.object.get("providers").?.object.get(addition.id).?.object.get("auth").?.object;
    try std.testing.expectEqual(@as(usize, 1), auth_object.count());
    try std.testing.expectEqualStrings(try configured_provider.validate_base_url(addition.protocol, addition.base_url), definition.base_url);
    try std.testing.expectEqual(@as(usize, 1), definition.model_metadata.len);
    try std.testing.expect(definition.model(addition.model.?) != null);
    try std.testing.expectEqualStrings(addition.model.?, root.object.get("models").?.object.get(addition.id).?.string);
}

test "provider addition creates private absent settings with a saved default but no selection" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    var addition = test_provider_addition;
    addition.auth = .bearer;
    addition.protocol = .@"anthropic-messages";
    try std.testing.expect(try store.addProvider(alloc, addition) == null);
    try std.testing.expectEqual(@as(usize, 1), store.commitCountForTest());
    const stat = try store.primaryStatForTest();
    if (@import("builtin").os.tag != .windows) try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    // Stored-key auth never writes a key/env, nor selects a provider or model.
    try std.testing.expectEqual(@as(usize, 2), parsed.value.object.count());
    try std.testing.expect(!parsed.value.object.contains("provider"));
    try std.testing.expect(!parsed.value.object.contains("model"));
    try expectProviderAddition(alloc, parsed.value, addition);
}

test "provider addition preserves every existing field provider route and selection" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const original =
        \\{"provider":"existing","model":"existing/legacy-model","models":{"existing":"chosen"},
        \\"providers":{"existing":{"protocol":"openai-responses","base_url":"https://example.com/v1/","auth":{"type":"bearer"},"tool_choice_mode":"send","reviewer_model":"review","prompt_cache_key":false,"model_metadata":{"chosen":{"context_window":8192,"supports_vision":true,"supports_fast_mode":true},"disabled":{"supports_fast_mode":false},"unspecified":{}}}},
        \\"search_model":"existing/search","vision_model":"existing/vision","gateway":{"unknown":"keep"},"unknown":{"nested":[1,true,null,"keep"]},
        \\"fast_mode_model_bound":true,
        \\"workspaces":{"/repo":{"provider":"existing","model":"existing/workspace-model","custom":42}}}
    ;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), ".reirin");
    try writeStoreFixture(tmp.dir, ".reirin/settings.json", original);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    var addition = test_provider_addition;
    addition.auth = .bearer;
    addition.protocol = .@"openai-responses";
    try std.testing.expect(try store.addProvider(alloc, addition) == null);
    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    var after = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer after.deinit();
    try expectProviderAddition(alloc, after.value, addition);
    var before = try std.json.parseFromSlice(std.json.Value, alloc, original, .{});
    defer before.deinit();
    const providers = after.value.object.getPtr("providers").?;
    try std.testing.expectEqual(@as(usize, 2), providers.object.count());
    var reloaded = try configured_provider.Registry.parse(alloc, providers.*);
    defer reloaded.deinit(alloc);
    const existing = reloaded.get("existing").?;
    try std.testing.expectEqual(@as(?bool, true), existing.model("chosen").?.supports_fast_mode);
    try std.testing.expectEqual(@as(?bool, false), existing.model("disabled").?.supports_fast_mode);
    try std.testing.expect(existing.model("unspecified").?.supports_fast_mode == null);
    try std.testing.expect(providers.object.orderedRemove(test_provider_addition.id));
    try std.testing.expect(after.value.object.getPtr("models").?.object.orderedRemove(test_provider_addition.id));
    const expected = try serializeJson(alloc, before.value);
    defer alloc.free(expected);
    const actual = try serializeJson(alloc, after.value);
    defer alloc.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
    const backup_path = (try store.newestValidBackupPath(alloc)).?;
    defer alloc.free(backup_path);
    var backup = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), backup_path, .{});
    defer backup.close(io_mod.getIo());
    const backup_bytes = try io_mod.readFileToEnd(alloc, &backup, max_settings_bytes);
    defer alloc.free(backup_bytes);
    try std.testing.expectEqualStrings(original, backup_bytes);
}

test "provider addition rejects identical and different duplicate ids without writing" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    var addition = test_provider_addition;
    addition.auth = .x_api_key;
    _ = try store.addProvider(alloc, addition);
    const before = try store.readPrimaryForTest(alloc);
    defer alloc.free(before);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, before, .{});
    defer parsed.deinit();
    try expectProviderAddition(alloc, parsed.value, addition);
    try std.testing.expectError(error.ProviderAlreadyExists, store.addProvider(alloc, addition));
    var changed = addition;
    changed.model = "different";
    changed.base_url = "https://example.com/v1";
    try std.testing.expectError(error.ProviderAlreadyExists, store.addProvider(alloc, changed));
    const after = try store.readPrimaryForTest(alloc);
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);
    try std.testing.expectEqual(@as(usize, 1), store.commitCountForTest());
}

test "provider addition rejects invalid input without writing" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const Case = struct {
        id: []const u8 = test_provider_addition.id,
        url: []const u8 = test_provider_addition.base_url,
        auth: configured_provider.Auth = .none,
        model: ?[]const u8 = test_provider_addition.model,
        expected: anyerror,
    };
    const cases = [_]Case{
        .{ .id = "", .expected = error.InvalidProviderId },
        .{ .id = "bad:id", .expected = error.InvalidProviderId },
        .{ .id = "GATEWAY", .expected = error.ReservedProviderId },
        .{ .id = "a" ** 65, .expected = error.LimitExceeded },
        .{ .url = "", .expected = error.InvalidBaseUrl },
        .{ .url = "http://example.com/v1", .expected = error.InsecureBaseUrl },
        .{ .url = "https://user:secret@example.com/v1", .expected = error.InvalidBaseUrl },
        .{ .url = "https://example.com/?key=secret", .expected = error.InvalidBaseUrl },
        .{ .model = null, .expected = error.ConfiguredModelNotSelected },
        .{ .model = "", .expected = error.InvalidModelId },
        .{ .model = " padded", .expected = error.InvalidModelId },
        .{ .model = "bad\nmodel", .expected = error.InvalidModelId },
        .{ .model = "\xff", .expected = error.InvalidModelId },
        .{ .model = "m" ** 1025, .expected = error.LimitExceeded },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), ".reirin");
    const original = "{\"custom\":true}\n";
    try writeStoreFixture(tmp.dir, ".reirin/settings.json", original);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    for (cases) |case| {
        try std.testing.expectError(case.expected, store.addProvider(alloc, .{
            .id = case.id,
            .protocol = test_provider_addition.protocol,
            .base_url = case.url,
            .auth = case.auth,
            .model = case.model,
        }));
    }
    const after = try store.readPrimaryForTest(alloc);
    defer alloc.free(after);
    try std.testing.expectEqualStrings(original, after);
    try std.testing.expectEqual(@as(usize, 0), store.commitCountForTest());
}

test "provider addition refuses corrupt settings and invalid existing registry" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const cases = .{
        .{ "{broken", error.InvalidSettingsFormat },
        .{ "[]", error.InvalidSettingsFormat },
        .{ "{\"providers\":{},\"providers\":{}}", error.InvalidSettingsFormat },
        .{ "{\"providers\":null}", error.InvalidObject },
        .{ "{\"providers\":{\"bad\":{}}}", error.MissingField },
        .{ "{\"providers\":{\"bad\":{\"protocol\":\"invalid\",\"base_url\":\"https://example.com\",\"auth\":{\"type\":\"none\"}}}}", error.InvalidProtocol },
        .{ "{\"provider\":false}", error.InvalidSettingsFormat },
    };
    inline for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), ".reirin");
        try writeStoreFixture(tmp.dir, ".reirin/settings.json", case[0]);
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);
        var store = try Store.initFromHome(alloc, home, .writable);
        defer store.deinit(alloc);
        try std.testing.expectError(case[1], store.addProvider(alloc, test_provider_addition));
        const after = try store.readPrimaryForTest(alloc);
        defer alloc.free(after);
        try std.testing.expectEqualStrings(case[0], after);
        try std.testing.expectEqual(@as(usize, 0), store.commitCountForTest());
    }
}

test "provider addition enforces registry capacity and composes latest settings" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    var other = try Store.initFromHome(alloc, home, .writable);
    defer other.deinit(alloc);
    // Seed the unchanged portion once; only the last two slots need commits.
    // Both already-open handles must compose against the latest locked primary.
    var fixture: std.Io.Writer.Allocating = .init(alloc);
    defer fixture.deinit();
    try fixture.writer.writeAll("{\"providers\":{");
    for (0..configured_provider.max_providers - 2) |index| {
        if (index > 0) try fixture.writer.writeByte(',');
        try fixture.writer.print("\"provider_{d}\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{{\"type\":\"none\"}}}}", .{index});
    }
    try fixture.writer.writeAll("}}\n");
    try writeStoreFixture(tmp.dir, ".reirin/settings.json", fixture.written());
    for (configured_provider.max_providers - 2..configured_provider.max_providers) |index| {
        var id_buffer: [32]u8 = undefined;
        var addition = test_provider_addition;
        addition.id = try std.fmt.bufPrint(&id_buffer, "provider_{d}", .{index});
        try std.testing.expect(try (if (index == configured_provider.max_providers - 2) &store else &other).addProvider(alloc, addition) == null);
    }
    const before = try store.readPrimaryForTest(alloc);
    defer alloc.free(before);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, before, .{});
    defer parsed.deinit();
    var registry = try configured_provider.Registry.parse(alloc, parsed.value.object.get("providers").?);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, configured_provider.max_providers), registry.definitions.len);
    try std.testing.expect(registry.get("provider_0") != null);
    try std.testing.expect(registry.get("provider_31") != null);
    try std.testing.expectEqual(@as(usize, 1), store.commitCountForTest());
    try std.testing.expectEqual(@as(usize, 1), other.commitCountForTest());
    try std.testing.expectError(error.LimitExceeded, store.addProvider(alloc, test_provider_addition));
    const after = try store.readPrimaryForTest(alloc);
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "provider addition preserves settings on size and concurrency failures" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), ".reirin");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    const prefix = "{\"padding\":\"";
    const suffix = "\"}";
    const original = try alloc.alloc(u8, max_settings_bytes + 1);
    defer alloc.free(original);
    @memcpy(original[0..prefix.len], prefix);
    @memset(original[prefix.len .. max_settings_bytes - suffix.len], 'x');
    @memcpy(original[max_settings_bytes - suffix.len .. max_settings_bytes], suffix);
    original[max_settings_bytes] = '\n';
    try writeStoreFixture(tmp.dir, ".reirin/settings.json", original[0..max_settings_bytes]);
    try std.testing.expectError(error.SettingsTooLarge, store.addProvider(alloc, test_provider_addition));
    const after_size = try store.readPrimaryForTest(alloc);
    defer alloc.free(after_size);
    try std.testing.expectEqualStrings(original[0..max_settings_bytes], after_size);
    try writeStoreFixture(tmp.dir, ".reirin/settings.json", original);
    try std.testing.expectError(error.SettingsPrimaryTooLarge, store.addProvider(alloc, test_provider_addition));
    // Read directly because readPrimaryForTest intentionally rejects oversize.
    var file = try tmp.dir.openFile(io_mod.getIo(), ".reirin/settings.json", .{});
    defer file.close(io_mod.getIo());
    const after_primary_size = try io_mod.readFileToEnd(alloc, &file, max_settings_bytes + 2);
    defer alloc.free(after_primary_size);
    try std.testing.expectEqualStrings(original, after_primary_size);
    try writeStoreFixture(tmp.dir, ".reirin/settings.json", "{}\n");
    store.forceFingerprintConflictsForTest(3);
    try std.testing.expectError(error.SettingsConcurrentModification, store.addProvider(alloc, test_provider_addition));
    const after_conflict = try store.readPrimaryForTest(alloc);
    defer alloc.free(after_conflict);
    try std.testing.expectEqualStrings("{}\n", after_conflict);
    try std.testing.expectEqual(@as(usize, 0), store.commitCountForTest());
}

test "provider addition reports read only and indeterminate commit failures" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var read_only = try Store.initFromHome(alloc, home, .read_only);
    defer read_only.deinit(alloc);
    try std.testing.expectError(error.SettingsStoreUnavailable, read_only.addProvider(alloc, test_provider_addition));
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    store.failParentSyncAfterRenameForTest();
    try std.testing.expectError(error.SettingsCommitIndeterminate, store.addProvider(alloc, test_provider_addition));
    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("providers").?.object.contains(test_provider_addition.id));
    // The rename succeeded despite the error; a retry must never overwrite it.
    try std.testing.expectError(error.ProviderAlreadyExists, store.addProvider(alloc, test_provider_addition));
}

fn applyMutationToRoot(
    arena: Allocator,
    root: *std.json.Value,
    mutation: SettingsMutation,
) !PatchApplication {
    return switch (mutation) {
        .user => |patch| applyUserPatchToRoot(arena, root, patch),
        .provider_default => |preference| blk: {
            if (try savedProviderDefault(root.object, preference.provider.label())) |model| break :blk .{ .retained_model = model };
            break :blk .{ .changed = try putModelPreference(arena, &root.object, preference) };
        },
        .provider_addition => |addition| applyProviderAdditionToRoot(arena, root, addition),
        .workspace_directory => |workspace| applyWorkspaceDirectoryMutationToRoot(
            arena,
            root,
            workspace,
        ),
        .permission => |permission| applyPermissionMutationToRoot(arena, root, permission),
        .project_mcp => |project_mcp| applyProjectMcpMutationToRoot(arena, root, project_mcp),
    };
}

fn applyProviderAdditionToRoot(
    arena: Allocator,
    root: *std.json.Value,
    addition: ProviderAddition,
) !PatchApplication {
    const providers = if (root.object.getPtr("providers")) |value| blk: {
        if (value.* != .object) return error.InvalidObject;
        break :blk &value.object;
    } else blk: {
        try root.object.put(arena, "providers", .{ .object = .empty });
        break :blk &root.object.getPtr("providers").?.object;
    };
    if (providers.contains(addition.id)) return error.ProviderAlreadyExists;

    var definition: std.json.ObjectMap = .empty;
    _ = try putString(arena, &definition, "protocol", @tagName(addition.protocol));
    _ = try putString(arena, &definition, "base_url", try configured_provider.validate_base_url(addition.protocol, addition.base_url));
    var auth: std.json.ObjectMap = .empty;
    _ = try putString(arena, &auth, "type", switch (addition.auth) {
        .none => "none",
        .bearer => "bearer",
        .x_api_key => "x-api-key",
    });
    try definition.put(arena, "auth", .{ .object = auth });
    var metadata: std.json.ObjectMap = .empty;
    const model = addition.model orelse return error.ConfiguredModelNotSelected;
    const retained_model = if (addition.model_is_discovered) try savedProviderDefault(root.object, addition.id) else null;
    try metadata.put(arena, try mem_utils.dupe(arena, model), .{ .object = .empty });
    try definition.put(arena, "model_metadata", .{ .object = metadata });
    try providers.put(arena, try mem_utils.dupe(arena, addition.id), .{ .object = definition });
    if (retained_model == null) _ = try putModelPreference(arena, &root.object, .{ .provider = model_provider.parse(addition.id).?, .model = model });
    return .{ .changed = true, .retained_model = retained_model };
}

fn applyUserPatchToRoot(
    arena: Allocator,
    root: *std.json.Value,
    patch: UserSettingsPatch,
) !PatchApplication {
    var application = PatchApplication{};
    if (patch.model_preference) |preference| {
        application.changed = try putModelPreference(arena, &root.object, preference) or application.changed;
        application.changed = try syncTopLevelModel(arena, &root.object, preference) or application.changed;
    } else if (patch.fallback_model) |fallback| {
        if (try savedProviderDefault(root.object, fallback.provider.label()) == null) {
            application.changed = try putModelPreference(arena, &root.object, fallback) or application.changed;
        }
    }
    if (patch.review_model) |selection| {
        application.changed = if (selection) |model|
            try putString(arena, &root.object, "review_model", model) or application.changed
        else
            root.object.orderedRemove("review_model") or application.changed;
    }
    if (patch.code_llm_model) |selection| {
        application.changed = if (selection) |model|
            try putString(arena, &root.object, "code_llm_model", model) or application.changed
        else
            root.object.orderedRemove("code_llm_model") or application.changed;
    }
    if (patch.provider) |value| application.changed = try putString(arena, &root.object, "provider", value.label()) or application.changed;
    if (patch.permission_mode) |value| application.changed = try putString(arena, &root.object, "permission_mode", value.id()) or application.changed;
    if (patch.yolo_acknowledged) |value| application.changed = try putBool(arena, &root.object, "yolo_acknowledged", value) or application.changed;
    if (patch.effort) |value| application.changed = try putString(arena, &root.object, "effort", value.label()) or application.changed;
    if (patch.reply_style) |value| application.changed = try putString(arena, &root.object, "reply_style", value.id()) or application.changed;
    if (patch.language) |value| application.changed = try putString(arena, &root.object, "language", value.id()) or application.changed;
    if (patch.compaction) |value| application.changed = try putString(arena, &root.object, "compaction", value.id()) or application.changed;
    if (patch.auto_compaction) |value| application.changed = try putBool(arena, &root.object, "auto_compaction", value) or application.changed;
    if (patch.compaction_trigger_k) |selection| {
        application.changed = if (selection) |trigger_k|
            try put_integer(arena, &root.object, "compaction_trigger_k", trigger_k) or application.changed
        else
            root.object.orderedRemove("compaction_trigger_k") or application.changed;
    }
    if (patch.snapcompact_overflow) |value| application.changed = try putString(arena, &root.object, "snapcompact_overflow", value.id()) or application.changed;
    if (patch.tool_call_mode) |value| application.changed = try putString(arena, &root.object, "tool_call_mode", value.id()) or application.changed;
    if (patch.computer_use) |value| application.changed = try putBool(arena, &root.object, "computer_use", value) or application.changed;
    if (patch.computer_virtual_desktop) |value| application.changed = try putBool(arena, &root.object, "computer_virtual_desktop", value) or application.changed;
    if (patch.computer_native_tools) |value| application.changed = try putString(arena, &root.object, "computer_native_tools", value.id()) or application.changed;
    if (patch.code_language) |value| application.changed = try putString(arena, &root.object, "code_language", value.id()) or application.changed;
    if (patch.fast_mode) |value| application.changed = try putBool(arena, &root.object, "fast_mode", value) or application.changed;
    if (patch.model_preference != null and patch.fast_mode != null) {
        application.changed = try putBool(arena, &root.object, "fast_mode_model_bound", true) or application.changed;
    } else if ((patch.model_preference != null or patch.fast_mode != null) and root.object.contains("fast_mode_model_bound")) {
        _ = root.object.orderedRemove("fast_mode_model_bound");
        application.changed = true;
    }
    if (patch.update_check) |value| application.changed = try putBool(arena, &root.object, "update_check", value) or application.changed;
    if (patch.theme) |value| application.changed = try putString(arena, &root.object, "theme", value) or application.changed;
    if (patch.asr_url) |value| application.changed = try putString(arena, &root.object, "asr_url", value) or application.changed;
    if (patch.animations) |value| application.changed = try putString(arena, &root.object, "animations", value.id()) or application.changed;
    if (patch.session_search) |value| application.changed = try putBool(arena, &root.object, "session_search", value) or application.changed;
    if (patch.architecture) |value| application.changed = try putBool(arena, &root.object, "architecture", value) or application.changed;
    if (patch.shinu) |value| application.changed = try putBool(arena, &root.object, "shinu", value) or application.changed;
    if (patch.progress_tracker) |value| application.changed = try putBool(arena, &root.object, "progress_tracker", value) or application.changed;
    if (patch.daemon_autostart) |value| application.changed = try putBool(arena, &root.object, "daemon_autostart", value) or application.changed;
    if (patch.remote_access) |value| application.changed = try putBool(arena, &root.object, "remote_access", value) or application.changed;
    if (patch.telemetry_enabled != null or patch.telemetry_content != null) {
        var consent = if (root.object.getPtr("telemetry")) |value| blk: {
            if (value.* != .object) return error.InvalidSettingsFormat;
            break :blk value;
        } else blk: {
            try root.object.put(arena, "telemetry", .{ .object = .empty });
            break :blk root.object.getPtr("telemetry").?;
        };
        if (patch.telemetry_enabled) |enabled| application.changed = try putBool(arena, &consent.object, "enabled", enabled) or application.changed;
        if (patch.telemetry_content) |content| application.changed = try putBool(arena, &consent.object, "content", content) or application.changed;
        _ = TelemetrySettings.fromJson(consent.*) catch return error.InvalidSettingsFormat;
    }
    if (patch.prompt_correction) |value| application.changed = try putBool(arena, &root.object, "prompt_correction", value) or application.changed;
    if (patch.speculation) |value| application.changed = try putBool(arena, &root.object, "speculation", value) or application.changed;
    if (patch.review_engine) |value| application.changed = try putString(arena, &root.object, "review_engine", value.id()) or application.changed;
    if (patch.file_snapshots) |value| application.changed = try putBool(arena, &root.object, "file_snapshots", value) or application.changed;

    if (patch.cot_review) |value| application.changed = try putBool(arena, &root.object, "cot_review", value) or application.changed;

    if (patch.prompt_history_enabled) |enabled| {
        var prompt_history = if (root.object.getPtr("prompt_history")) |value| blk: {
            if (value.* != .object) return error.InvalidSettingsFormat;
            break :blk value;
        } else blk: {
            try root.object.put(arena, "prompt_history", .{ .object = .empty });
            break :blk root.object.getPtr("prompt_history").?;
        };
        application.changed = try putBool(arena, &prompt_history.object, "enabled", enabled) or application.changed;
    }

    if (patch.notification_turn_end != null or
        patch.notification_attention_required != null or
        patch.notification_max != null)
    {
        var notifications = if (root.object.getPtr("notifications")) |value| blk: {
            if (value.* != .object) return error.InvalidSettingsFormat;
            break :blk value;
        } else blk: {
            try root.object.put(arena, "notifications", .{ .object = .empty });
            break :blk root.object.getPtr("notifications").?;
        };
        if (patch.notification_turn_end) |enabled| {
            application.changed = try putBool(arena, &notifications.object, "turn_end", enabled) or application.changed;
        }
        if (patch.notification_attention_required) |enabled| {
            application.changed = try putBool(arena, &notifications.object, "attention_required", enabled) or application.changed;
        }
        if (patch.notification_max) |enabled| {
            application.changed = try putBool(arena, &notifications.object, "max", enabled) or application.changed;
        }
    }
    return application;
}

fn applyWorkspaceDirectoryMutationToRoot(
    arena: Allocator,
    root: *std.json.Value,
    mutation: WorkspaceDirectoryMutation,
) !PatchApplication {
    const workspace = try workspaceObject(arena, root, mutation.workspace_root);
    const existing = workspace.getPtr("additional_directories");
    var changed = false;
    var unseen_sources = switch (mutation.patch) {
        .add, .remove => try unseenWorkspaceSourceStrings(
            arena,
            existing,
            mutation.observed_sources,
        ),
        .clear => std.ArrayList([]const u8).empty,
    };
    defer unseen_sources.deinit(arena);

    switch (mutation.patch) {
        .add => |path| {
            var identities: std.ArrayList([]const u8) = .empty;
            defer identities.deinit(arena);
            var saved_contains_path = containsWorkspaceIdentity(unseen_sources.items, path);

            if (existing) |directories| {
                var index: usize = 0;
                while (index < directories.array.items.len) {
                    const entry = directories.array.items[index];
                    const observed = observedWorkspaceSource(mutation.observed_sources, entry.string) orelse {
                        index += 1;
                        continue;
                    };
                    saved_contains_path = saved_contains_path or std.mem.eql(u8, observed.identity, path);
                    if (containsWorkspaceIdentity(unseen_sources.items, observed.identity)) {
                        _ = directories.array.orderedRemove(index);
                        changed = true;
                        continue;
                    }
                    if (!try appendUniqueWorkspaceIdentity(arena, &identities, observed.identity)) {
                        _ = directories.array.orderedRemove(index);
                        changed = true;
                        continue;
                    }
                    if (!std.mem.eql(u8, entry.string, observed.identity)) {
                        directories.array.items[index] = .{
                            .string = try mem_utils.dupe(arena, observed.identity),
                        };
                        changed = true;
                    }
                    index += 1;
                }
            }
            for (mutation.command_line_directories) |command_line_path| {
                if (containsWorkspaceIdentity(unseen_sources.items, command_line_path)) continue;
                _ = try appendUniqueWorkspaceIdentity(arena, &identities, command_line_path);
            }
            if (!saved_contains_path) {
                _ = try appendUniqueWorkspaceIdentity(arena, &identities, path);
            }
            const effective_count = std.math.add(usize, identities.items.len, unseen_sources.items.len) catch {
                return error.TooManyDirectories;
            };
            if (effective_count > workspace_access.max_additional_directories) {
                return error.TooManyDirectories;
            }

            if (saved_contains_path) {
                removeWorkspaceIfEmpty(root, mutation.workspace_root);
                return .{ .changed = changed };
            }
            if (existing) |directories| {
                try directories.array.append(.{ .string = try mem_utils.dupe(arena, path) });
            } else {
                var directories = std.json.Array.init(arena);
                try directories.append(.{ .string = try mem_utils.dupe(arena, path) });
                try workspace.put(arena, "additional_directories", .{ .array = directories });
            }
            changed = true;
        },
        .remove => |path| {
            var target_was_saved = false;
            for (mutation.observed_sources) |source| {
                if (std.mem.eql(u8, source.identity, path)) {
                    target_was_saved = true;
                    break;
                }
            }
            if (!target_was_saved) {
                removeWorkspaceIfEmpty(root, mutation.workspace_root);
                return .{};
            }
            const directories = existing orelse {
                removeWorkspaceIfEmpty(root, mutation.workspace_root);
                return .{};
            };
            if (directories.* != .array) return error.InvalidSettingsFormat;
            var survivor_identities: std.ArrayList([]const u8) = .empty;
            defer survivor_identities.deinit(arena);
            var index: usize = 0;
            while (index < directories.array.items.len) {
                const entry = directories.array.items[index];
                if (entry != .string) return error.InvalidSettingsFormat;
                const observed = observedWorkspaceSource(mutation.observed_sources, entry.string) orelse {
                    if (std.mem.eql(u8, entry.string, path)) {
                        _ = directories.array.orderedRemove(index);
                        changed = true;
                        continue;
                    }
                    index += 1;
                    continue;
                };
                if (std.mem.eql(u8, observed.identity, path)) {
                    _ = directories.array.orderedRemove(index);
                    changed = true;
                    continue;
                }
                if (containsWorkspaceIdentity(unseen_sources.items, observed.identity)) {
                    _ = directories.array.orderedRemove(index);
                    changed = true;
                    continue;
                }
                if (!try appendUniqueWorkspaceIdentity(arena, &survivor_identities, observed.identity)) {
                    _ = directories.array.orderedRemove(index);
                    changed = true;
                    continue;
                }
                if (!std.mem.eql(u8, entry.string, observed.identity)) {
                    directories.array.items[index] = .{
                        .string = try mem_utils.dupe(arena, observed.identity),
                    };
                    changed = true;
                }
                index += 1;
            }
            if (directories.array.items.len == 0) _ = workspace.orderedRemove("additional_directories");
        },
        .clear => {
            changed = workspace.orderedRemove("additional_directories");
        },
    }

    removeWorkspaceIfEmpty(root, mutation.workspace_root);
    return .{ .changed = changed };
}

fn unseenWorkspaceSourceStrings(
    arena: Allocator,
    existing: ?*std.json.Value,
    observed_sources: []const workspace_access.SavedSource,
) !std.ArrayList([]const u8) {
    var unseen_sources: std.ArrayList([]const u8) = .empty;
    errdefer unseen_sources.deinit(arena);
    const directories = existing orelse return unseen_sources;
    if (directories.* != .array) return error.InvalidSettingsFormat;
    for (directories.array.items) |entry| {
        if (entry != .string) return error.InvalidSettingsFormat;
        if (observedWorkspaceSource(observed_sources, entry.string) == null) {
            try unseen_sources.append(arena, entry.string);
        }
    }
    return unseen_sources;
}

fn observedWorkspaceSource(
    observed_sources: []const workspace_access.SavedSource,
    source_path: []const u8,
) ?workspace_access.SavedSource {
    for (observed_sources) |source| {
        if (std.mem.eql(u8, source.source, source_path)) return source;
    }
    return null;
}

fn containsWorkspaceIdentity(identities: []const []const u8, identity: []const u8) bool {
    for (identities) |existing| {
        if (std.mem.eql(u8, existing, identity)) return true;
    }
    return false;
}

fn appendUniqueWorkspaceIdentity(
    arena: Allocator,
    identities: *std.ArrayList([]const u8),
    identity: []const u8,
) !bool {
    if (containsWorkspaceIdentity(identities.items, identity)) return false;
    try identities.append(arena, identity);
    return true;
}

fn removeWorkspaceIfEmpty(root: *std.json.Value, workspace_root: []const u8) void {
    const workspaces = root.object.getPtr("workspaces") orelse return;
    if (workspaces.* != .object) return;
    const workspace = workspaces.object.get(workspace_root) orelse return;
    if (workspace != .object or workspace.object.count() != 0) return;
    _ = workspaces.object.orderedRemove(workspace_root);
    if (workspaces.object.count() == 0) _ = root.object.orderedRemove("workspaces");
}

fn applyPermissionMutationToRoot(
    arena: Allocator,
    root: *std.json.Value,
    mutation: PermissionMutation,
) !PatchApplication {
    const target = switch (mutation.scope) {
        .user => &root.object,
        .local => try workspaceObject(arena, root, mutation.workspace_root.?),
    };
    return applyPermissionPatch(arena, target, mutation.patch);
}

fn applyProjectMcpMutationToRoot(
    arena: Allocator,
    root: *std.json.Value,
    mutation: ProjectMcpMutation,
) !PatchApplication {
    const existing_workspace = if (root.object.get("workspaces")) |workspaces|
        if (workspaces == .object) workspaces.object.get(mutation.workspace_root) else null
    else
        null;
    var diagnostics: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diagnostic| diagnostic.deinit(arena);
        diagnostics.deinit(arena);
    }
    var current = try project_config.parseChoices(arena, existing_workspace, &diagnostics);
    defer current.deinit(arena);
    var transition = try project_config.applyAction(arena, current, mutation.action);
    defer transition.choices.deinit(arena);

    const workspace = try workspaceObject(arena, root, mutation.workspace_root);
    var changed = false;
    if (transition.choices.approved.len == 0) {
        changed = workspace.orderedRemove(project_config.enabled_servers_key) or changed;
    } else {
        changed = try putStringArray(
            arena,
            workspace,
            project_config.enabled_servers_key,
            transition.choices.approved,
        ) or changed;
    }
    if (transition.choices.rejected.len == 0) {
        changed = workspace.orderedRemove(project_config.disabled_servers_key) or changed;
    } else {
        changed = try putStringArray(
            arena,
            workspace,
            project_config.disabled_servers_key,
            transition.choices.rejected,
        ) or changed;
    }
    if (transition.choices.enable_all) {
        changed = try putBool(arena, workspace, project_config.enable_all_key, true) or changed;
    } else {
        changed = workspace.orderedRemove(project_config.enable_all_key) or changed;
    }
    removeWorkspaceIfEmpty(root, mutation.workspace_root);
    return .{
        .changed = changed,
        .authority_reduced = transition.authority_reduced,
    };
}

fn workspaceObject(
    arena: Allocator,
    root: *std.json.Value,
    workspace_root: []const u8,
) !*std.json.ObjectMap {
    var workspaces = if (root.object.getPtr("workspaces")) |value| blk: {
        if (value.* != .object) return error.InvalidSettingsFormat;
        break :blk value;
    } else blk: {
        try root.object.put(arena, "workspaces", .{ .object = .empty });
        break :blk root.object.getPtr("workspaces").?;
    };
    const workspace = if (workspaces.object.getPtr(workspace_root)) |value| blk: {
        if (value.* != .object) return error.InvalidSettingsFormat;
        break :blk value;
    } else blk: {
        const owned_root = try mem_utils.dupe(arena, workspace_root);
        try workspaces.object.put(arena, owned_root, .{ .object = .empty });
        break :blk workspaces.object.getPtr(owned_root).?;
    };
    return &workspace.object;
}

fn putString(arena: Allocator, object: *std.json.ObjectMap, key: []const u8, value: []const u8) !bool {
    if (object.get(key)) |existing| {
        if (existing == .string and std.mem.eql(u8, existing.string, value)) return false;
    }
    try object.put(arena, key, .{ .string = try mem_utils.dupe(arena, value) });
    return true;
}

fn putStringArray(
    arena: Allocator,
    object: *std.json.ObjectMap,
    key: []const u8,
    values: []const []const u8,
) !bool {
    if (object.get(key)) |existing| {
        if (existing == .array and existing.array.items.len == values.len) {
            var equal = true;
            for (existing.array.items, values) |field, value| {
                if (field != .string or !std.mem.eql(u8, field.string, value)) {
                    equal = false;
                    break;
                }
            }
            if (equal) return false;
        }
    }
    var array = std.json.Array.init(arena);
    try array.ensureTotalCapacity(values.len);
    for (values) |value| array.appendAssumeCapacity(.{ .string = try mem_utils.dupe(arena, value) });
    try object.put(arena, key, .{ .array = array });
    return true;
}

fn savedProviderDefault(root: std.json.ObjectMap, provider: []const u8) !?[]const u8 {
    if (root.get("models")) |models| {
        if (models != .object) return error.InvalidSettingsFormat;
        if (models.object.get(provider)) |saved| {
            if (saved != .string) return error.InvalidSettingsFormat;
            try validateModel(saved.string);
            return saved.string;
        }
    }
    // A qualified legacy preference also supplies a default when the map
    // has no entry for this provider.
    if (root.get("model")) |legacy| {
        if (legacy != .string) return error.InvalidSettingsFormat;
        const ref = configured_provider.ModelRef.split(legacy.string) catch return null;
        if (std.mem.eql(u8, ref.provider_id, provider)) return ref.model;
    }
    return null;
}

fn putModelPreference(
    arena: Allocator,
    root: *std.json.ObjectMap,
    preference: ModelPreferencePatch,
) !bool {
    try validateModel(preference.model);
    var changed = false;
    const models = if (root.getPtr("models")) |value| blk: {
        if (value.* != .object) return error.InvalidSettingsFormat;
        break :blk &value.object;
    } else blk: {
        try root.put(arena, "models", .{ .object = .empty });
        changed = true;
        break :blk &root.getPtr("models").?.object;
    };
    const provider_key = try mem_utils.dupe(arena, preference.provider.label());
    return try putString(arena, models, provider_key, preference.model) or changed;
}

/// Keeps an existing top-level `model` reference in step with the patched
/// provider: its model changes when it names that provider. A reference to
/// another provider keeps its model (it still seeds that provider's default).
/// An absent `model` stays absent; `provider` and `models` already carry the
/// selection.
fn syncTopLevelModel(
    arena: Allocator,
    root: *std.json.ObjectMap,
    preference: ModelPreferencePatch,
) !bool {
    const existing = root.get("model") orelse return false;
    if (existing != .string) return false;
    const current = configured_provider.ModelRef.split(existing.string) catch return false;
    const updated = configured_provider.ModelRef{
        .provider_id = current.provider_id,
        .model = if (std.mem.eql(u8, current.provider_id, preference.provider.label())) preference.model else current.model,
    };
    return putString(arena, root, "model", try updated.format_alloc(arena));
}

test "configured model preference keys survive their producer frame" {
    const Producer = struct {
        noinline fn insert(arena: Allocator, root: *std.json.ObjectMap) !void {
            _ = try putModelPreference(arena, root, .{ .provider = model_provider.parse("workspace-only-connection").?, .model = "opaque-model" });
        }
        noinline fn overwrite_stack() void {
            var buffer: [8192]u8 = @splat(0xa5);
            std.mem.doNotOptimizeAway(&buffer);
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var root: std.json.ObjectMap = .empty;
    try Producer.insert(arena.allocator(), &root);
    Producer.overwrite_stack();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try std.json.Stringify.value(std.json.Value{ .object = root }, .{}, &output.writer);
    try std.testing.expectEqualStrings("{\"models\":{\"workspace-only-connection\":\"opaque-model\"}}", output.written());
}

fn putBool(arena: Allocator, object: *std.json.ObjectMap, key: []const u8, value: bool) !bool {
    if (object.get(key)) |existing| {
        if (existing != .bool) return error.InvalidSettingsFormat;
        if (existing.bool == value) return false;
    }
    try object.put(arena, key, .{ .bool = value });
    return true;
}

fn put_integer(arena: Allocator, object: *std.json.ObjectMap, key: []const u8, value: i64) !bool {
    if (object.get(key)) |existing| {
        if (existing == .integer and existing.integer == value) return false;
    }
    try object.put(arena, key, .{ .integer = value });
    return true;
}

fn applyPermissionPatch(
    arena: Allocator,
    workspace: *std.json.ObjectMap,
    patch: PermissionPatch,
) !PatchApplication {
    return switch (patch) {
        .add => |add| blk: {
            var permission = try permissionObject(arena, workspace, true) orelse {
                return error.InvalidSettingsFormat;
            };
            var category = if (permission.object.getPtr(add.category)) |value| category_blk: {
                if (value.* == .object) break :category_blk value;
                var replacement = std.json.Value{ .object = .empty };
                try replacement.object.put(arena, "*", value.*);
                try permission.object.put(arena, try mem_utils.dupe(arena, add.category), replacement);
                break :category_blk permission.object.getPtr(add.category).?;
            } else category_blk: {
                try permission.object.put(arena, try mem_utils.dupe(arena, add.category), .{ .object = .empty });
                break :category_blk permission.object.getPtr(add.category).?;
            };
            const action = @tagName(add.action);
            if (category.object.get(add.pattern)) |existing| {
                if (existing == .string and std.mem.eql(u8, existing.string, action)) break :blk .{};
            }
            try category.object.put(arena, try mem_utils.dupe(arena, add.pattern), .{ .string = action });
            break :blk .{ .changed = true };
        },
        .remove => |remove| blk: {
            const permission = try permissionObject(arena, workspace, false) orelse break :blk .{};
            const category_key = canonicalPermissionKey(&permission.object, remove.category) orelse break :blk .{};
            const category = permission.object.getPtr(category_key) orelse break :blk .{};
            if (category.* != .object) break :blk .{};
            const pattern_key = canonicalPermissionKey(&category.object, remove.pattern) orelse break :blk .{};
            _ = category.object.orderedRemove(pattern_key);
            if (category.object.count() == 0) _ = permission.object.orderedRemove(category_key);
            break :blk .{ .changed = true, .permission_rules_removed = 1 };
        },
        .reset => |scope| blk: {
            const permission = try permissionObject(arena, workspace, false) orelse break :blk .{};
            var removed: usize = 0;
            while (removeOneAllowlistRule(&permission.object, scope)) removed += 1;
            if (permission.object.count() == 0) _ = workspace.orderedRemove("permission");
            break :blk .{
                .changed = removed > 0,
                .permission_rules_removed = removed,
            };
        },
    };
}

fn permissionObject(
    arena: Allocator,
    workspace: *std.json.ObjectMap,
    create: bool,
) !?*std.json.Value {
    if (workspace.getPtr("permission")) |value| {
        if (value.* != .object) return error.InvalidSettingsFormat;
        return value;
    }
    if (!create) return null;
    try workspace.put(arena, "permission", .{ .object = .empty });
    return workspace.getPtr("permission").?;
}

fn removeOneAllowlistRule(permission: *std.json.ObjectMap, scope: AllowlistResetScope) bool {
    var it = permission.iterator();
    while (it.next()) |entry| {
        if (!scopeMatchesCategory(scope, entry.key_ptr.*)) continue;
        switch (entry.value_ptr.*) {
            .string => |action| {
                if (!std.ascii.eqlIgnoreCase(action, "allow")) continue;
                _ = permission.orderedRemove(entry.key_ptr.*);
                return true;
            },
            .object => |*category| {
                var category_it = category.iterator();
                while (category_it.next()) |rule| {
                    if (rule.value_ptr.* != .string or
                        !std.ascii.eqlIgnoreCase(rule.value_ptr.string, "allow"))
                    {
                        continue;
                    }
                    _ = category.orderedRemove(rule.key_ptr.*);
                    if (category.count() == 0) _ = permission.orderedRemove(entry.key_ptr.*);
                    return true;
                }
            },
            else => {},
        }
    }
    return false;
}

fn scopeMatchesCategory(scope: AllowlistResetScope, category: []const u8) bool {
    const canonical = std.mem.trim(u8, category, " \t\r\n");
    const is_url = std.mem.eql(u8, canonical, "url") or
        std.mem.eql(u8, canonical, "open_url") or
        std.mem.eql(u8, canonical, "browser_navigate");
    const is_fetch = std.mem.eql(u8, canonical, "web_fetch");
    return switch (scope) {
        .all => true,
        .commands => std.mem.eql(u8, canonical, "bash"),
        .urls => is_url,
        .web_fetch_domains => is_fetch,
        .tools => !std.mem.eql(u8, canonical, "bash") and !is_url and !is_fetch and
            !std.mem.eql(u8, canonical, "*"),
    };
}

fn canonicalPermissionKey(object: *const std.json.ObjectMap, expected: []const u8) ?[]const u8 {
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        if (std.mem.eql(
            u8,
            std.mem.trim(u8, entry.key_ptr.*, " \t\r\n"),
            expected,
        )) {
            return entry.key_ptr.*;
        }
    }
    return null;
}

fn serializeJson(alloc: Allocator, root: std.json.Value) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    try writeJsonValue(&out.writer, root);
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

fn writeJsonValue(writer: anytype, value: std.json.Value) !void {
    switch (value) {
        .null => try writer.writeAll("null"),
        .bool => |boolean| try writer.writeAll(if (boolean) "true" else "false"),
        .integer => |integer| try writer.print("{d}", .{integer}),
        .float => |float| try writer.print("{d}", .{float}),
        .string => |string| try std.json.Stringify.value(string, .{}, writer),
        .array => |array| {
            try writer.writeByte('[');
            for (array.items, 0..) |item, index| {
                if (index > 0) try writer.writeByte(',');
                try writeJsonValue(writer, item);
            }
            try writer.writeByte(']');
        },
        .object => |object| {
            try writer.writeByte('{');
            var first = true;
            var it = object.iterator();
            while (it.next()) |entry| {
                if (!first) try writer.writeByte(',');
                first = false;
                try std.json.Stringify.value(entry.key_ptr.*, .{}, writer);
                try writer.writeByte(':');
                try writeJsonValue(writer, entry.value_ptr.*);
            }
            try writer.writeByte('}');
        },
        .number_string => |number| try writer.writeAll(number),
    }
}

fn validateCandidate(
    alloc: Allocator,
    bytes: []const u8,
    mutation: SettingsMutation,
) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidSettingsFormat;
    try validateKnownSettingsObject(parsed.value.object, false);
    if (mutation == .provider_addition) {
        // Validate the entire resulting registry, not just the inserted entry.
        // This also enforces provider and per-provider model capacity limits.
        var registry = try configured_provider.Registry.parse(alloc, parsed.value.object.get("providers").?);
        defer registry.deinit(alloc);
    }
    const workspace_root = switch (mutation) {
        .user, .provider_default, .provider_addition => return,
        .workspace_directory => |workspace| workspace.workspace_root,
        .permission => |permission| switch (permission.scope) {
            .user => return,
            .local => permission.workspace_root.?,
        },
        .project_mcp => |project_mcp| project_mcp.workspace_root,
    };
    const workspace_may_be_absent = switch (mutation) {
        .workspace_directory => |workspace| workspace.patch != .add,
        .project_mcp => |project_mcp| project_mcp.action == .reset,
        else => false,
    };
    const workspaces = parsed.value.object.get("workspaces") orelse {
        if (workspace_may_be_absent) return;
        return error.InvalidSettingsFormat;
    };
    if (workspaces != .object) return error.InvalidSettingsFormat;
    const workspace = workspaces.object.get(workspace_root) orelse {
        if (workspace_may_be_absent) return;
        return error.InvalidSettingsFormat;
    };
    if (workspace != .object) return error.InvalidSettingsFormat;
    try validateKnownSettingsObject(workspace.object, true);
    if (mutation == .project_mcp) {
        var diagnostics: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty;
        defer {
            for (diagnostics.items) |*diagnostic| diagnostic.deinit(alloc);
            diagnostics.deinit(alloc);
        }
        var choices = project_config.parseChoices(alloc, workspace, &diagnostics) catch
            return error.InvalidSettingsFormat;
        choices.deinit(alloc);
    }
}

fn validateKnownSettingsObject(
    object: std.json.ObjectMap,
    tolerate_non_object_user_containers: bool,
) !void {
    if (object.get("model")) |value| {
        if (value != .string) return error.InvalidSettingsFormat;
        try validateModel(value.string);
    }
    if (object.get("provider")) |value| {
        if (value != .string or model_provider.parse(value.string) == null) {
            return error.InvalidSettingsFormat;
        }
    }
    if (object.get("models")) |value| {
        if (value != .object) return error.InvalidSettingsFormat;
        var iterator = value.object.iterator();
        while (iterator.next()) |entry| {
            const provider = model_provider.parse(entry.key_ptr.*) orelse
                return error.InvalidSettingsFormat;
            if (!std.mem.eql(u8, entry.key_ptr.*, provider.label()) or
                entry.value_ptr.* != .string)
            {
                return error.InvalidSettingsFormat;
            }
            try validateModel(entry.value_ptr.string);
        }
    }
    if (object.get("permission_mode")) |value| {
        if (value != .string or types.PermissionMode.parse(value.string) == null) {
            return error.InvalidSettingsFormat;
        }
    }
    if (object.get("theme")) |value| {
        if (value != .string) return error.InvalidSettingsFormat;
    }
    if (object.get("asr_url")) |value| {
        if (value != .string) return error.InvalidSettingsFormat;
    }
    if (object.get("max_agent_steps")) |value| {
        if (value != .integer or value.integer < 0) return error.InvalidSettingsFormat;
    }
    if (object.get("max_tool_result_bytes")) |value| {
        if (value != .integer or value.integer < tool_result_limits.min_configured_tool_result_bytes) {
            return error.InvalidSettingsFormat;
        }
    }
    if (object.get("context_limits")) |value| {
        _ = context_limits.parseJsonObject(value) catch return error.InvalidSettingsFormat;
    }
    if (object.get("telemetry")) |value| {
        _ = TelemetrySettings.fromJson(value) catch return error.InvalidSettingsFormat;
    }
    if (object.get("compaction_trigger_k")) |value| {
        if (value != .integer or value.integer < 1 or value.integer > 10000) {
            return error.InvalidSettingsFormat;
        }
    }
    inline for (&.{ "context", "fast_mode", "update_check", "yolo_acknowledged", "file_snapshots", "auto_compaction", "daemon_autostart", "remote_access" }) |key| {
        if (object.get(key)) |value| {
            if (value != .bool) return error.InvalidSettingsFormat;
        }
    }
    if (object.get("effort")) |value| {
        switch (value) {
            .null => {},
            .string => |raw| if (types.ReasoningEffort.parse(raw) == null) return error.InvalidSettingsFormat,
            else => return error.InvalidSettingsFormat,
        }
    }
    if (object.get("additional_directories")) |value| {
        if (value != .array or value.array.items.len > workspace_access.max_additional_directories) {
            return error.InvalidSettingsFormat;
        }
        for (value.array.items, 0..) |item, index| {
            if (item != .string) return error.InvalidSettingsFormat;
            const path = item.string;
            if (!validAdditionalDirectoryPath(path)) return error.InvalidSettingsFormat;
            for (value.array.items[0..index]) |previous| {
                if (previous == .string and std.mem.eql(u8, path, previous.string)) {
                    return error.InvalidSettingsFormat;
                }
            }
        }
    }
    if (object.get("prompt_history")) |value| {
        if (value == .object) {
            if (value.object.get("enabled")) |enabled| {
                if (enabled != .bool) return error.InvalidSettingsFormat;
            }
        } else if (!tolerate_non_object_user_containers) {
            return error.InvalidSettingsFormat;
        }
    }
}

fn fingerprintOptional(bytes: ?[]const u8) [std.crypto.hash.sha2.Sha256.digest_length]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    if (bytes) |value| {
        std.crypto.hash.sha2.Sha256.hash(value, &digest, .{});
    } else {
        std.crypto.hash.sha2.Sha256.hash("absent settings primary", &digest, .{});
    }
    return digest;
}

fn parseSequence(name: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, name, "settings.json.backup.") and
        !std.mem.startsWith(u8, name, "settings.json.corrupt."))
    {
        return null;
    }
    const first_dash = std.mem.indexOfScalar(u8, name, '-') orelse return null;
    const sequence_start = first_dash + 1;
    if (sequence_start + 16 >= name.len or name[sequence_start + 16] != '-') return null;
    return std.fmt.parseInt(u64, name[sequence_start .. sequence_start + 16], 16) catch null;
}

fn backupNameNewerThan(lhs: []const u8, rhs: []const u8) bool {
    const lhs_sequence = parseSequence(lhs).?;
    const rhs_sequence = parseSequence(rhs).?;
    if (lhs_sequence != rhs_sequence) return lhs_sequence > rhs_sequence;
    return std.mem.order(u8, lhs, rhs) == .gt;
}

fn nextBackupSequence(dir: std.Io.Dir) !u64 {
    var iterator = dir.iterate();
    var maximum: u64 = 0;
    while (try iterator.next(io_mod.getIo())) |entry| {
        const sequence = parseSequence(entry.name) orelse continue;
        maximum = @max(maximum, sequence);
    }
    return std.math.add(u64, maximum, 1) catch error.BackupSequenceExhausted;
}

fn containsCopyWithFingerprint(
    alloc: Allocator,
    dir: std.Io.Dir,
    kind: []const u8,
    bytes: []const u8,
) !bool {
    const expected = fingerprintOptional(bytes);
    const prefix = try std.fmt.allocPrint(alloc, "settings.json.{s}.", .{kind});
    defer mem_utils.free(alloc, prefix);
    var iterator = dir.iterate();
    while (try iterator.next(io_mod.getIo())) |entry| {
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
        const stat = dir.statFile(io_mod.getIo(), entry.name, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind != .file or stat.nlink != 1 or stat.size > max_settings_bytes) continue;
        var file = io_mod.openFileNoFollow(dir, entry.name, .{
            .allow_directory = false,
            .follow_symlinks = false,
            .resolve_beneath = true,
        }) catch continue;
        defer file.close(io_mod.getIo());
        const copy = io_mod.readFileToEnd(alloc, &file, max_settings_bytes + 1) catch continue;
        defer mem_utils.free(alloc, copy);
        const copy_fingerprint = fingerprintOptional(copy);
        if (std.mem.eql(u8, &expected, &copy_fingerprint)) return true;
    }
    return false;
}

fn pruneSequencedCopies(
    alloc: Allocator,
    dir: std.Io.Dir,
    kind: []const u8,
    keep_count: usize,
) !void {
    const prefix = try std.fmt.allocPrint(alloc, "settings.json.{s}.", .{kind});
    defer mem_utils.free(alloc, prefix);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| mem_utils.free(alloc, name);
        names.deinit(alloc);
    }
    var iterator = dir.iterate();
    while (try iterator.next(io_mod.getIo())) |entry| {
        if (!std.mem.startsWith(u8, entry.name, prefix) or parseSequence(entry.name) == null) continue;
        try names.append(alloc, try mem_utils.dupe(alloc, entry.name));
    }
    sort_utils.sort([]u8, names.items, {}, struct {
        fn lessThan(_: void, lhs: []u8, rhs: []u8) bool {
            return backupNameNewerThan(lhs, rhs);
        }
    }.lessThan);
    if (names.items.len <= keep_count) return;
    var deleted = false;
    for (names.items[keep_count..]) |name| {
        const stat = dir.statFile(io_mod.getIo(), name, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind != .file or stat.nlink != 1) continue;
        dir.deleteFile(io_mod.getIo(), name) catch |err| {
            telemetry.log(.warn, "config", .{}, "settings backup prune skipped err={s}", .{@errorName(err)});
            continue;
        };
        deleted = true;
    }
    if (deleted) try io_mod.syncVerifiedDir(dir);
}

test "user patch accepts case-insensitive full-access and preserves its spelling" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "full-access", "FULL-ACCESS" }) |mode| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
        const original = try std.fmt.allocPrint(alloc, "{{\"permission_mode\":\"{s}\"}}\n", .{mode});
        defer alloc.free(original);
        try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", original);
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        defer alloc.free(home);
        var store = try Store.initFromHome(alloc, home, .writable);
        defer store.deinit(alloc);
        const outcome = try store.applyUserPatch(alloc, .{ .yolo_acknowledged = true });
        try std.testing.expect(outcome == .committed);
        const bytes = try store.readPrimaryForTest(alloc);
        defer alloc.free(bytes);
        try std.testing.expect(std.mem.find(u8, bytes, mode) != null);
        try std.testing.expect(std.mem.find(u8, bytes, "\"yolo_acknowledged\":true") != null);
    }
}

test "user patch writes user preferences at top level" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", "{\"model\":\"remote/old-model\",\"future\":{\"nested\":7}}\n");

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    const outcome = try store.applyUserPatch(alloc, .{
        .provider = test_provider,
        .model_preference = .{ .provider = test_provider, .model = "openai/gpt-5.4" },
        .permission_mode = .full_access,
        .yolo_acknowledged = true,
        .effort = types.ReasoningEffort.literal("high"),
        .fast_mode = true,
        .update_check = false,
        .prompt_history_enabled = false,
        .file_snapshots = true,
        .notification_turn_end = true,
        .notification_attention_required = false,
    });

    try std.testing.expect(outcome == .committed);
    try std.testing.expectEqual(@as(usize, 1), store.commitCountForTest());
    try std.testing.expectEqual(SettingsScope.user, outcome.committed.scope);

    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "\"models\":{\"local\":\"openai/gpt-5.4\"}") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"permission_mode\":\"full-access\"") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"yolo_acknowledged\":true") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"effort\":\"high\"") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"fast_mode\":true") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"update_check\":false") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"prompt_history\":{\"enabled\":false}") != null);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("remote/old-model", parsed.value.object.get("model").?.string);
    try std.testing.expectEqualStrings("local", parsed.value.object.get("provider").?.string);
    try std.testing.expect(parsed.value.object.get("file_snapshots").?.bool);
    try std.testing.expect(std.mem.find(u8, bytes, "\"notifications\":{\"turn_end\":true,\"attention_required\":false}") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"future\":{\"nested\":7}") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"workspaces\"") == null);
}

test "notification user patch preserves sibling fields and valid workspace overrides" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try writeStoreFixture(
        tmp.dir,
        "home/.reirin/settings.json",
        "{\"notifications\":{\"attention_required\":true,\"future\":7}," ++
            "\"workspaces\":{\"/workspace\":{\"notifications\":{\"turn_end\":false," ++
            "\"attention_required\":false,\"future\":8}}}}\n",
    );

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    const outcome = try store.applyUserPatch(alloc, .{ .notification_turn_end = true, .notification_max = true });

    try std.testing.expect(outcome == .committed);

    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const notifications = parsed.value.object.get("notifications").?.object;
    try std.testing.expectEqual(true, notifications.get("turn_end").?.bool);
    try std.testing.expectEqual(true, notifications.get("attention_required").?.bool);
    try std.testing.expectEqual(true, notifications.get("max").?.bool);
    try std.testing.expectEqual(@as(i64, 7), notifications.get("future").?.integer);

    const workspace_notifications = parsed.value.object
        .get("workspaces").?.object
        .get("/workspace").?.object
        .get("notifications").?.object;
    try std.testing.expectEqual(false, workspace_notifications.get("turn_end").?.bool);
    try std.testing.expectEqual(false, workspace_notifications.get("attention_required").?.bool);
    try std.testing.expectEqual(@as(i64, 8), workspace_notifications.get("future").?.integer);
}

test "compaction handoff patch persists and reloads without changing workspace overrides" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", "{\"compaction\":\"summary\",\"future\":7,\"workspaces\":{\"/workspace\":{\"compaction\":\"snapcompact\"}}}\n");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const patch: UserSettingsPatch = .{ .compaction = .handoff };
    try std.testing.expect(!patch.isEmpty());
    {
        var store = try Store.initFromHome(alloc, home, .writable);
        defer store.deinit(alloc);
        const outcome = try store.applyUserPatch(alloc, patch);
        try std.testing.expect(outcome == .committed);
    }
    var reopened = try Store.initFromHome(alloc, home, .read_only);
    defer reopened.deinit(alloc);
    const bytes = try reopened.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("handoff", root.get("compaction").?.string);
    try std.testing.expectEqual(compaction_strategy.Strategy.handoff, compaction_strategy.Strategy.parse(root.get("compaction").?.string).?);
    try std.testing.expectEqual(@as(i64, 7), root.get("future").?.integer);
    try std.testing.expectEqualStrings("snapcompact", root.get("workspaces").?.object.get("/workspace").?.object.get("compaction").?.string);
}

test "durable validation rejects malformed profile compaction preferences without writing" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const fixtures = [_][]const u8{
        "{\"auto_compaction\":null}\n",
        "{\"auto_compaction\":\"false\"}\n",
        "{\"auto_compaction\":0}\n",
        "{\"compaction_trigger_k\":null}\n",
        "{\"compaction_trigger_k\":0}\n",
        "{\"compaction_trigger_k\":-1}\n",
        "{\"compaction_trigger_k\":10001}\n",
        "{\"compaction_trigger_k\":1.5}\n",
        "{\"compaction_trigger_k\":\"128\"}\n",
        "{\"compaction_trigger_k\":false}\n",
    };
    for (fixtures) |original| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, ".reirin");
        try writeStoreFixture(tmp.dir, ".reirin/settings.json", original);
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);
        var store = try Store.initFromHome(alloc, home, .writable);
        defer store.deinit(alloc);

        try std.testing.expectError(error.InvalidSettingsFormat, store.applyUserPatch(alloc, .{
            .update_check = false,
        }));
        const bytes = try store.readPrimaryForTest(alloc);
        defer alloc.free(bytes);
        try std.testing.expectEqualStrings(original, bytes);
    }
}

test "compaction trigger user patch persists integer bounds without changing workspace overrides" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try writeStoreFixture(tmp.dir, ".reirin/settings.json", "{\"auto_compaction\":false,\"future\":7,\"workspaces\":{\"/workspace\":{\"auto_compaction\":true,\"compaction_trigger_k\":64}}}\n");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    for ([_]u32{ 1, 128, 10000 }) |trigger_k| {
        const patch: UserSettingsPatch = .{ .compaction_trigger_k = @as(?u32, trigger_k) };
        try std.testing.expect(!patch.isEmpty());
        const outcome = try store.applyUserPatch(alloc, patch);
        try std.testing.expect(outcome == .committed);

        const bytes = try store.readPrimaryForTest(alloc);
        defer alloc.free(bytes);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        const root = parsed.value.object;
        try std.testing.expectEqual(@as(i64, trigger_k), root.get("compaction_trigger_k").?.integer);
        try std.testing.expect(!root.get("auto_compaction").?.bool);
        try std.testing.expectEqual(@as(i64, 7), root.get("future").?.integer);
        const workspace = root.get("workspaces").?.object.get("/workspace").?.object;
        try std.testing.expect(workspace.get("auto_compaction").?.bool);
        try std.testing.expectEqual(@as(i64, 64), workspace.get("compaction_trigger_k").?.integer);
        const repeated = try store.applyUserPatch(alloc, patch);
        try std.testing.expect(repeated == .unchanged);
    }
}

test "compaction trigger user patch removes only the profile preference" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try writeStoreFixture(tmp.dir, ".reirin/settings.json", "{\"auto_compaction\":false,\"compaction_trigger_k\":128,\"future\":7,\"workspaces\":{\"/workspace\":{\"auto_compaction\":true,\"compaction_trigger_k\":64}}}\n");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    const patch: UserSettingsPatch = .{ .compaction_trigger_k = @as(?u32, null) };
    try std.testing.expect(!patch.isEmpty());
    const outcome = try store.applyUserPatch(alloc, patch);
    try std.testing.expect(outcome == .committed);

    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expect(!root.contains("compaction_trigger_k"));
    try std.testing.expect(!root.get("auto_compaction").?.bool);
    try std.testing.expectEqual(@as(i64, 7), root.get("future").?.integer);
    const workspace = root.get("workspaces").?.object.get("/workspace").?.object;
    try std.testing.expect(workspace.get("auto_compaction").?.bool);
    try std.testing.expectEqual(@as(i64, 64), workspace.get("compaction_trigger_k").?.integer);
    const repeated = try store.applyUserPatch(alloc, patch);
    try std.testing.expect(repeated == .unchanged);
}

test "compaction trigger user patch rejects out of range values without writing" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    const original = "{\"auto_compaction\":false,\"compaction_trigger_k\":128}\n";
    try writeStoreFixture(tmp.dir, ".reirin/settings.json", original);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    for ([_]u32{ 0, 10001, std.math.maxInt(u32) }) |trigger_k| {
        try std.testing.expectError(error.InvalidDurableField, store.applyUserPatch(alloc, .{
            .compaction_trigger_k = @as(?u32, trigger_k),
        }));
        const bytes = try store.readPrimaryForTest(alloc);
        defer alloc.free(bytes);
        try std.testing.expectEqualStrings(original, bytes);
    }
}

test "user patch preserves unknown fields in unrelated workspaces" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    const original =
        "{\"workspaces\":{" ++
        "\"/workspace/current\":{\"output_level\":\"quiet\"}," ++
        "\"/workspace/unrelated\":{\"model\":123,\"future\":true}}}\n";
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", original);

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    const outcome = try store.applyUserPatch(
        alloc,
        .{ .update_check = false },
    );
    try std.testing.expect(outcome == .committed);

    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    try std.testing.expect(
        std.mem.find(u8, bytes, "\"model\":123") != null,
    );
    try std.testing.expect(
        std.mem.find(u8, bytes, "\"future\":true") != null,
    );
    try std.testing.expect(
        std.mem.find(u8, bytes, "\"output_level\":\"quiet\"") != null,
    );
}

test "user permission mutation preserves local rules" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const fixture = try std.fmt.allocPrint(
        alloc,
        "{{\"permission\":{{\"bash\":{{\"global *\":\"allow\"}}}},\"workspaces\":{{\"{s}\":{{\"permission\":{{\"bash\":{{\"local *\":\"allow\"}}}}}}}}}}\n",
        .{workspace},
    );
    defer alloc.free(fixture);
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", fixture);

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    const outcome = try store.applyPermissionPatch(alloc, .{
        .scope = .user,
        .workspace_root = null,
        .patch = .{ .add = .{
            .category = "bash",
            .pattern = "user *",
            .action = .allow,
        } },
    });

    try std.testing.expect(outcome == .committed);
    try std.testing.expectEqual(SettingsScope.user, outcome.committed.scope);
    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "\"global *\":\"allow\"") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"user *\":\"allow\"") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"local *\":\"allow\"") != null);
}

test "permission mutation validates scope paths and isolates remove and reset" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const fixture = try std.fmt.allocPrint(
        alloc,
        "{{\"permission\":{{\"bash\":{{\"user *\":\"allow\"}}}},\"workspaces\":{{\"{s}\":{{\"permission\":{{\"bash\":{{\"local *\":\"allow\",\"deny *\":\"deny\"}},\"read\":{{\"*\":\"allow\"}}}}}}}}}}\n",
        .{workspace},
    );
    defer alloc.free(fixture);
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", fixture);

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    try std.testing.expectError(error.InvalidDurableField, store.applyPermissionPatch(alloc, .{
        .scope = .user,
        .workspace_root = workspace,
        .patch = .{ .reset = .all },
    }));
    try std.testing.expectError(error.InvalidDurableField, store.applyPermissionPatch(alloc, .{
        .scope = .local,
        .workspace_root = null,
        .patch = .{ .reset = .all },
    }));
    try std.testing.expectError(error.InvalidDurableField, store.applyPermissionPatch(alloc, .{
        .scope = .local,
        .workspace_root = "relative",
        .patch = .{ .reset = .all },
    }));

    const remove_outcome = try store.applyPermissionPatch(alloc, .{
        .scope = .local,
        .workspace_root = workspace,
        .patch = .{ .remove = .{
            .category = "bash",
            .pattern = "local *",
        } },
    });
    try std.testing.expect(remove_outcome == .committed);

    const reset_outcome = try store.applyPermissionPatch(alloc, .{
        .scope = .local,
        .workspace_root = workspace,
        .patch = .{ .reset = .all },
    });
    try std.testing.expectEqual(@as(usize, 1), reset_outcome.committed.permission_rules_removed);

    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "\"user *\":\"allow\"") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"local *\":\"allow\"") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"deny *\":\"deny\"") != null);
}

test "permission mutation removes canonical rules stored with padded keys" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try writeStoreFixture(
        tmp.dir,
        "home/.reirin/settings.json",
        "{\"permission\":{\" bash \":{\" git status * \":\"allow\",\"keep *\":\"deny\"}}}\n",
    );

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    const remove_outcome = try store.applyPermissionPatch(alloc, .{
        .scope = .user,
        .workspace_root = null,
        .patch = .{ .remove = .{
            .category = "bash",
            .pattern = "git status *",
        } },
    });
    try std.testing.expectEqual(
        @as(usize, 1),
        remove_outcome.committed.permission_rules_removed,
    );

    const reset_outcome = try store.applyPermissionPatch(alloc, .{
        .scope = .user,
        .workspace_root = null,
        .patch = .{ .reset = .commands },
    });
    try std.testing.expect(reset_outcome == .unchanged);

    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    try std.testing.expect(
        std.mem.find(u8, bytes, "git status") == null,
    );
    try std.testing.expect(
        std.mem.find(u8, bytes, "\"keep *\":\"deny\"") != null,
    );
}

test "permission reset matches padded category keys" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try writeStoreFixture(
        tmp.dir,
        "home/.reirin/settings.json",
        "{\"permission\":{\" bash \":{\" one * \":\"allow\",\"two *\":\"allow\"}}}\n",
    );

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    const outcome = try store.applyPermissionPatch(alloc, .{
        .scope = .user,
        .workspace_root = null,
        .patch = .{ .reset = .commands },
    });
    try std.testing.expectEqual(
        @as(usize, 2),
        outcome.committed.permission_rules_removed,
    );

    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "one *") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "two *") == null);
}

test "user patch traces metadata without settings content" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeStoreFixture(
        tmp.dir,
        "home/.reirin/settings.json",
        "{\"sentinel_secret\":\"synthetic-settings-secret\",\"workspaces\":{}}\n",
    );

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const trace_path = try std.fs.path.join(alloc, &.{ home, "telemetry.jsonl" });
    defer alloc.free(trace_path);

    const consent = @import("../telemetry/consent.zig");
    const sink = @import("../telemetry/sink_local.zig");
    const test_env = @import("../shared/test_env.zig");
    const previous_upload = consent.uploadEnabled();
    const previous_content = consent.contentEnabled();
    const previous_local = sink.enabled();
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    _ = try test_env.stableEmptyTestEnviron();
    io_mod.setEnvironMap(&environment);
    defer test_env.restoreTestEnviron();
    telemetry.configure(.{ .enabled = false });
    sink.setEnabled(true);
    telemetry.setLogPath(trace_path);
    defer {
        telemetry.setLogPath("");
        sink.setEnabled(previous_local);
        telemetry.configure(.{ .enabled = previous_upload, .content = previous_content });
    }

    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    _ = try store.applyUserPatch(alloc, .{
        .model_preference = .{ .provider = test_provider, .model = "synthetic-model-secret" },
        .fast_mode = true,
    });

    telemetry.flush();
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 8192);
    defer alloc.free(trace);

    var found_commit = false;
    var lines = std.mem.splitScalar(u8, trace, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var record = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer record.deinit();
        if (!std.mem.eql(u8, record.value.object.get("type").?.string, "log")) continue;
        if (!std.mem.eql(u8, record.value.object.get("scope").?.string, "config")) continue;
        if (std.mem.find(u8, record.value.object.get("body").?.string, "outcome=committed") != null) {
            try std.testing.expectEqualStrings("info", record.value.object.get("level").?.string);
            found_commit = true;
        }
    }
    try std.testing.expect(found_commit);
    try std.testing.expect(std.mem.find(u8, trace, "operation=user_patch") != null);
    try std.testing.expect(std.mem.find(u8, trace, "path_category=user_settings") != null);
    try std.testing.expect(std.mem.find(u8, trace, "mutation_mode=runtime_first") != null);
    try std.testing.expect(std.mem.find(u8, trace, "outcome=committed") != null);
    try std.testing.expect(std.mem.find(u8, trace, "synthetic-settings-secret") == null);
    try std.testing.expect(std.mem.find(u8, trace, "synthetic-model-secret") == null);
    try std.testing.expect(std.mem.find(u8, trace, workspace) == null);
}

test "settings primary accepts exactly 64 KiB and rejects one byte more" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    const exact = try alloc.alloc(u8, max_settings_bytes);
    defer alloc.free(exact);
    const prefix = "{\"pad\":\"";
    const suffix = "\"}\n";
    @memcpy(exact[0..prefix.len], prefix);
    @memset(exact[prefix.len .. exact.len - suffix.len], 'x');
    @memcpy(exact[exact.len - suffix.len ..], suffix);
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", exact);

    var store = try Store.initFromHome(alloc, home, .read_only);
    defer store.deinit(alloc);
    var loaded = try store.loadPrimary(alloc);
    defer loaded.deinit(alloc);
    try std.testing.expect(loaded == .valid);
    try std.testing.expectEqual(max_settings_bytes, loaded.valid.len);

    var oversized = try alloc.alloc(u8, max_settings_bytes + 1);
    defer alloc.free(oversized);
    @memcpy(oversized[0..exact.len], exact);
    oversized[oversized.len - 1] = ' ';
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", oversized);
    var too_large = try store.loadPrimary(alloc);
    defer too_large.deinit(alloc);
    try std.testing.expect(too_large == .oversized);
}

test "missing user settings is created through private durable commit" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    _ = try store.applyUserPatch(alloc, .{
        .update_check = false,
        .provider = test_provider,
        .model_preference = .{ .provider = test_provider, .model = "m" },
    });
    const stat = try store.primaryStatForTest();
    if (@import("builtin").os.tag != .windows) try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.object.contains("model"));
    try std.testing.expectEqualStrings("m", parsed.value.object.get("models").?.object.get("local").?.string);
    const repeated = try store.applyUserPatch(alloc, .{ .update_check = false });
    try std.testing.expect(repeated == .unchanged);
}

test "invalid primary is not replaced by backup or mutation" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin/backups");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", "{broken");
    try writeStoreFixture(tmp.dir, "home/.reirin/backups/settings.json.backup.1-0000000000000001-00000000000000000000000000000000", "{}\n");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    try std.testing.expectError(
        error.InvalidSettingsFormat,
        store.applyUserPatch(alloc, .{ .fast_mode = true }),
    );
    const primary = try store.readPrimaryForTest(alloc);
    defer alloc.free(primary);
    try std.testing.expectEqualStrings("{broken", primary);

    var backups = try tmp.dir.openDir(io_mod.getIo(), "home/.reirin/backups", .{ .iterate = true });
    defer backups.close(io_mod.getIo());
    var iterator = backups.iterate();
    var corrupt_count: usize = 0;
    while (try iterator.next(io_mod.getIo())) |entry| {
        if (std.mem.startsWith(u8, entry.name, "settings.json.corrupt.")) {
            corrupt_count += 1;
            try std.testing.expect(parseSequence(entry.name) != null);
            const stat = try backups.statFile(io_mod.getIo(), entry.name, .{ .follow_symlinks = false });
            if (@import("builtin").os.tag != .windows) try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), corrupt_count);
}

test "oversized candidate leaves prior primary unchanged" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", "{}\n");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    const oversized_model = try alloc.alloc(u8, max_model_bytes + 1);
    defer alloc.free(oversized_model);
    @memset(oversized_model, 'm');
    try std.testing.expectError(
        error.InvalidDurableField,
        store.applyUserPatch(alloc, .{ .model_preference = .{ .provider = test_provider, .model = oversized_model } }),
    );
    const primary = try store.readPrimaryForTest(alloc);
    defer alloc.free(primary);
    try std.testing.expectEqualStrings("{}\n", primary);
}

test "update_check user patch persists toggles and leaves workspace overrides" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", "{\"future\":{\"nested\":7},\"workspaces\":{\"/workspace\":{\"update_check\":true,\"context\":false}}}\n");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    const outcome = try store.applyUserPatch(alloc, .{ .update_check = false });
    try std.testing.expect(outcome == .committed);
    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(false, parsed.value.object.get("update_check").?.bool);
    try std.testing.expectEqual(@as(i64, 7), parsed.value.object.get("future").?.object.get("nested").?.integer);
    const workspace = parsed.value.object.get("workspaces").?.object.get("/workspace").?.object;
    try std.testing.expectEqual(true, workspace.get("update_check").?.bool);
    try std.testing.expectEqual(false, workspace.get("context").?.bool);

    const repeated = try store.applyUserPatch(alloc, .{ .update_check = false });
    try std.testing.expect(repeated == .unchanged);
    const enabled = try store.applyUserPatch(alloc, .{ .update_check = true });
    try std.testing.expect(enabled == .committed);
    const enabled_bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(enabled_bytes);
    var enabled_parsed = try std.json.parseFromSlice(std.json.Value, alloc, enabled_bytes, .{});
    defer enabled_parsed.deinit();
    try std.testing.expectEqual(true, enabled_parsed.value.object.get("update_check").?.bool);
}

test "update_check invalid persisted values reject writes without data loss" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "null", "1", "\"off\"", "[]", "{}" }) |value| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
        const fixture = try std.fmt.allocPrint(alloc, "{{\"update_check\":{s},\"future\":7}}\n", .{value});
        defer alloc.free(fixture);
        try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", fixture);
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        defer alloc.free(home);
        var store = try Store.initFromHome(alloc, home, .writable);
        defer store.deinit(alloc);
        for ([_]UserSettingsPatch{
            .{ .update_check = false },
            .{ .update_check = true },
        }) |patch| {
            try std.testing.expectError(error.InvalidSettingsFormat, store.applyUserPatch(alloc, patch));
            const bytes = try store.readPrimaryForTest(alloc);
            defer alloc.free(bytes);
            try std.testing.expectEqualStrings(fixture, bytes);
        }
    }
}

test "unrelated user patch preserves inert output level values" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const fixture = try std.fmt.allocPrint(
        alloc,
        "{{\"output_level\":{{\"legacy\":true}},\"workspaces\":{{\"{s}\":{{\"output_level\":[\"quiet\",7],\"future\":true}}}}}}\n",
        .{workspace},
    );
    defer alloc.free(fixture);
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", fixture);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    const outcome = try store.applyUserPatch(alloc, .{ .update_check = false });
    try std.testing.expect(outcome == .committed);

    const primary = try store.readPrimaryForTest(alloc);
    defer alloc.free(primary);
    try std.testing.expect(std.mem.find(u8, primary, "\"output_level\":{\"legacy\":true}") != null);
    try std.testing.expect(std.mem.find(u8, primary, "\"output_level\":[\"quiet\",7]") != null);
    try std.testing.expect(std.mem.find(u8, primary, "\"future\":true") != null);
    try std.testing.expect(std.mem.find(u8, primary, "\"update_check\":false") != null);
}

test "second settings commit creates a sequenced private backup" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    _ = try store.applyUserPatch(alloc, .{ .fast_mode = true });
    _ = try store.applyUserPatch(alloc, .{ .effort = types.ReasoningEffort.literal("high") });

    var backups = try store.durable_home.?.dir.openDir(io_mod.getIo(), "backups", .{ .iterate = true, .follow_symlinks = false });
    defer backups.close(io_mod.getIo());
    var iterator = backups.iterate();
    var backup_count: usize = 0;
    while (try iterator.next(io_mod.getIo())) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "settings.json.backup.")) continue;
        backup_count += 1;
        try std.testing.expect(parseSequence(entry.name) != null);
        const stat = try backups.statFile(io_mod.getIo(), entry.name, .{ .follow_symlinks = false });
        if (@import("builtin").os.tag != .windows) try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }
    try std.testing.expectEqual(@as(usize, 1), backup_count);
}

test "symlinked settings primary is rejected without touching its target" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeStoreFixture(tmp.dir, "outside.json", "{\"outside\":true}\n");
    tmp.dir.symLink(io_mod.getIo(), "../../outside.json", "home/.reirin/settings.json", .{ .is_directory = false }) catch |err| switch (err) {
        error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is unavailable"),
        else => return err,
    };
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    try std.testing.expectError(
        error.DurablePathUnsafe,
        store.applyUserPatch(alloc, .{ .fast_mode = true }),
    );
    var outside = try tmp.dir.openFile(io_mod.getIo(), "outside.json", .{});
    defer outside.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &outside, 128);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("{\"outside\":true}\n", bytes);
}

test "symlinked durable home is rejected before reading settings" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "outside");
    try writeStoreFixture(tmp.dir, "outside/settings.json", "{\"model\":\"outside/model\"}\n");
    tmp.dir.symLink(io_mod.getIo(), "../outside", "home/.reirin", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is unavailable"),
        else => return err,
    };

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    try std.testing.expectError(
        error.DurablePathUnsafe,
        Store.initFromHome(alloc, home, .read_only),
    );
}

test "read only settings rejects group or world writable policy files" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    if (@import("builtin").os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX policy permissions are unavailable on Windows");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try writeStoreFixture(
        tmp.dir,
        "home/.reirin/settings.json",
        "{\"permission_mode\":\"auto\",\"permission\":{\"bash\":\"allow\"}}\n",
    );

    var root_dir = try tmp.dir.openDir(io_mod.getIo(), "home/.reirin", .{ .iterate = true });
    defer root_dir.close(io_mod.getIo());
    try root_dir.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o777));

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    try std.testing.expectError(
        error.PrivateStatePermissionsUnsupported,
        Store.initFromHome(alloc, home, .read_only),
    );

    try root_dir.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o755));
    var file = try root_dir.openFile(io_mod.getIo(), "settings.json", .{ .mode = .read_write });
    file.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o666)) catch |err| {
        file.close(io_mod.getIo());
        return err;
    };
    file.close(io_mod.getIo());

    var store = try Store.initFromHome(alloc, home, .read_only);
    defer store.deinit(alloc);
    try std.testing.expectError(
        error.PrivateStatePermissionsUnsupported,
        store.loadPrimary(alloc),
    );
}

test "backup ordering follows the sequence rather than the timestamp" {
    const older = "settings.json.backup.100-0000000000000001-ffffffffffffffffffffffffffffffff";
    const newer = "settings.json.backup.100-0000000000000002-00000000000000000000000000000000";
    try std.testing.expect(backupNameNewerThan(newer, older));
    try std.testing.expect(!backupNameNewerThan(older, newer));
}

test "project MCP mutation writes exact workspace keys and classifies reduction" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    const approved = try store.applyProjectMcpMutation(alloc, .{
        .workspace_root = workspace,
        .action = .{ .approve = "docs" },
    });
    try std.testing.expect(approved == .committed);
    try std.testing.expect(!approved.committed.authority_reduced);

    const rejected = try store.applyProjectMcpMutation(alloc, .{
        .workspace_root = workspace,
        .action = .{ .reject = "docs" },
    });
    try std.testing.expect(rejected == .committed);
    try std.testing.expect(rejected.committed.authority_reduced);
    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, project_config.disabled_servers_key) != null);
    try std.testing.expect(std.mem.find(u8, bytes, project_config.enabled_servers_key) == null);
    try std.testing.expect(std.mem.find(u8, bytes, "projectMcp") == null);

    const reset = try store.applyProjectMcpMutation(alloc, .{
        .workspace_root = workspace,
        .action = .reset,
    });
    try std.testing.expect(reset == .committed);
    try std.testing.expect(!reset.committed.authority_reduced);
    const reset_bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(reset_bytes);
    try std.testing.expect(std.mem.find(u8, reset_bytes, project_config.enabled_servers_key) == null);
    try std.testing.expect(std.mem.find(u8, reset_bytes, project_config.disabled_servers_key) == null);
    try std.testing.expect(std.mem.find(u8, reset_bytes, project_config.enable_all_key) == null);
}

test "indeterminate project MCP rejection may expose reduced settings" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    // Seed approval without a setup commit; the rejected commit keeps real sync.
    const fixture = try std.fmt.allocPrint(alloc, "{{\"workspaces\":{{\"{s}\":{{\"" ++ project_config.enabled_servers_key ++ "\":[\"docs\"]}}}}}}\n", .{workspace});
    defer alloc.free(fixture);
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", fixture);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    store.failParentSyncAfterRenameForTest();

    try std.testing.expectError(
        error.SettingsCommitIndeterminate,
        store.applyProjectMcpMutation(alloc, .{
            .workspace_root = workspace,
            .action = .{ .reject = "docs" },
        }),
    );
    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, project_config.disabled_servers_key) != null);
    try std.testing.expect(std.mem.find(u8, bytes, project_config.enabled_servers_key) == null);
}

test "read-only settings remain absent without creating a missing profile or home" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |home_exists| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        if (home_exists) try tmp.dir.createDir(std.testing.io, "home", .default_dir);
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const home = try std.fs.path.join(alloc, &.{ root, "home" });
        defer alloc.free(home);
        var store = try Store.initFromHome(alloc, home, .read_only);
        defer store.deinit(alloc);
        try std.testing.expect(store.availability == .read_only_absent);
        var loaded = try store.loadPrimary(alloc);
        defer loaded.deinit(alloc);
        try std.testing.expect(loaded == .absent);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, if (home_exists) "home/.reirin" else "home", .{}));
    }
}

test "workspace directory mutations compose against the latest settings state" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try writeStoreFixture(
        tmp.dir,
        "home/.reirin/settings.json",
        "{\"future\":true,\"workspaces\":{\"/workspace\":{\"additional_directories\":[\"/removed\"],\"future_workspace\":true},\"/empty\":{\"additional_directories\":[\"/orphan\"]},\"/other\":{\"sandbox\":\"none\"}}}\n",
    );

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var first = try Store.initFromHome(alloc, home, .writable);
    defer first.deinit(alloc);
    var stale_second = try Store.initFromHome(alloc, home, .writable);
    defer stale_second.deinit(alloc);
    const observed_sources = [_]workspace_access.SavedSource{.{
        .source = "/removed",
        .identity = "/removed",
    }};
    try std.testing.expectError(
        error.InvalidDurableField,
        first.applyWorkspaceDirectoryPatch(alloc, .{
            .workspace_root = "/workspace",
            .patch = .{ .add = "relative" },
        }),
    );

    _ = try first.applyWorkspaceDirectoryPatch(alloc, .{
        .workspace_root = "/workspace",
        .patch = .{ .remove = "/removed" },
        .observed_sources = &observed_sources,
    });
    _ = try stale_second.applyWorkspaceDirectoryPatch(alloc, .{
        .workspace_root = "/workspace",
        .patch = .{ .add = "/added" },
        .observed_sources = &observed_sources,
    });

    const composed = try first.readPrimaryForTest(alloc);
    defer alloc.free(composed);
    try std.testing.expect(std.mem.find(u8, composed, "\"additional_directories\":[\"/added\"]") != null);
    try std.testing.expect(std.mem.find(u8, composed, "/removed") == null);
    try std.testing.expect(std.mem.find(u8, composed, "\"future_workspace\":true") != null);
    try std.testing.expect(std.mem.find(u8, composed, "\"/other\":{\"sandbox\":\"none\"}") != null);

    _ = try first.applyWorkspaceDirectoryPatch(alloc, .{
        .workspace_root = "/workspace",
        .patch = .clear,
    });
    const cleared = try first.readPrimaryForTest(alloc);
    defer alloc.free(cleared);
    try std.testing.expect(std.mem.find(u8, cleared, "\"/workspace\":{\"future_workspace\":true}") != null);
    try std.testing.expect(std.mem.find(u8, cleared, "\"future\":true") != null);
    try std.testing.expect(std.mem.find(u8, cleared, "\"/other\":{\"sandbox\":\"none\"}") != null);

    _ = try first.applyWorkspaceDirectoryPatch(alloc, .{
        .workspace_root = "/empty",
        .patch = .clear,
    });
    const empty_cleared = try first.readPrimaryForTest(alloc);
    defer alloc.free(empty_cleared);
    try std.testing.expect(std.mem.find(u8, empty_cleared, "\"/empty\":") == null);
    try std.testing.expect(std.mem.find(u8, empty_cleared, "\"/other\":{\"sandbox\":\"none\"}") != null);
}

test "workspace directory clear removes the final empty workspace" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try writeStoreFixture(
        tmp.dir,
        "home/.reirin/settings.json",
        "{\"workspaces\":{\"/workspace\":{\"additional_directories\":[\"/shared\"]}}}\n",
    );

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);

    const outcome = try store.applyWorkspaceDirectoryPatch(alloc, .{
        .workspace_root = "/workspace",
        .patch = .clear,
    });
    try std.testing.expect(outcome == .committed);

    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("{}\n", bytes);
}

test "workspace directory mutations use workspace access path identity" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "shared", .default_dir);
    tmp.dir.symLink(std.testing.io, "shared", "shared-link", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is unavailable"),
        else => return err,
    };

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const shared = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "shared");
    defer alloc.free(shared);
    const shared_dot = try std.fmt.allocPrint(alloc, "{s}{c}.", .{ shared, std.fs.path.sep });
    defer alloc.free(shared_dot);
    const shared_link = try std.fs.path.resolve(alloc, &.{ primary, "../shared-link" });
    defer alloc.free(shared_link);
    const available_fixture = try std.fmt.allocPrint(
        alloc,
        "{{\"workspaces\":{{\"{s}\":{{\"additional_directories\":[\"{s}\",\"{s}\"]}}}}}}\n",
        .{ primary, shared_dot, shared_link },
    );
    defer alloc.free(available_fixture);
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", available_fixture);

    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    const available_sources = [_]workspace_access.SavedSource{
        .{ .source = shared_dot, .identity = shared },
        .{ .source = shared_link, .identity = shared },
    };
    const add_outcome = try store.applyWorkspaceDirectoryPatch(alloc, .{
        .workspace_root = primary,
        .patch = .{ .add = shared },
        .observed_sources = &available_sources,
    });
    try std.testing.expect(add_outcome == .committed);
    const stabilized_sources = [_]workspace_access.SavedSource{.{
        .source = shared,
        .identity = shared,
    }};

    const remove_available = try store.applyWorkspaceDirectoryPatch(alloc, .{
        .workspace_root = primary,
        .patch = .{ .remove = shared },
        .observed_sources = &stabilized_sources,
    });
    try std.testing.expect(remove_available == .committed);
    const available_removed = try store.readPrimaryForTest(alloc);
    defer alloc.free(available_removed);
    try std.testing.expect(std.mem.find(u8, available_removed, "additional_directories") == null);

    const missing = try std.fs.path.resolve(alloc, &.{ primary, "../missing" });
    defer alloc.free(missing);
    const missing_dot = try std.fmt.allocPrint(alloc, "{s}{c}.", .{ missing, std.fs.path.sep });
    defer alloc.free(missing_dot);
    const missing_parent = try std.fmt.allocPrint(
        alloc,
        "{s}{c}child{c}..",
        .{ missing, std.fs.path.sep, std.fs.path.sep },
    );
    defer alloc.free(missing_parent);
    const unavailable_fixture = try std.fmt.allocPrint(
        alloc,
        "{{\"workspaces\":{{\"{s}\":{{\"additional_directories\":[\"{s}\",\"{s}\"]}}}}}}\n",
        .{ primary, missing_dot, missing_parent },
    );
    defer alloc.free(unavailable_fixture);
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", unavailable_fixture);
    const unavailable_sources = [_]workspace_access.SavedSource{
        .{ .source = missing_dot, .identity = missing },
        .{ .source = missing_parent, .identity = missing },
    };

    const remove_unavailable = try store.applyWorkspaceDirectoryPatch(alloc, .{
        .workspace_root = primary,
        .patch = .{ .remove = missing },
        .observed_sources = &unavailable_sources,
    });
    try std.testing.expect(remove_unavailable == .committed);
    const unavailable_removed = try store.readPrimaryForTest(alloc);
    defer alloc.free(unavailable_removed);
    try std.testing.expect(std.mem.find(u8, unavailable_removed, "additional_directories") == null);
}

test "workspace directory removal uses observed sources and preserves unseen concurrent sources" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "first", .default_dir);
    try tmp.dir.createDir(std.testing.io, "second", .default_dir);
    tmp.dir.symLink(std.testing.io, "first", "observed-link", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is unavailable"),
        else => return err,
    };

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const first = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "first");
    defer alloc.free(first);
    const observed_source = try std.fs.path.resolve(alloc, &.{ primary, "../observed-link" });
    defer alloc.free(observed_source);
    const unseen_source = try std.fs.path.resolve(alloc, &.{ primary, "../unseen-link" });
    defer alloc.free(unseen_source);
    const observed_sources = [_]workspace_access.SavedSource{.{
        .source = observed_source,
        .identity = first,
    }};

    try tmp.dir.deleteFile(std.testing.io, "observed-link");
    try tmp.dir.symLink(std.testing.io, "second", "observed-link", .{ .is_directory = true });
    try tmp.dir.symLink(std.testing.io, "first", "unseen-link", .{ .is_directory = true });

    const fixture = try std.fmt.allocPrint(
        alloc,
        "{{\"workspaces\":{{\"{s}\":{{\"additional_directories\":[\"{s}\",\"{s}\"]}}}}}}\n",
        .{ primary, observed_source, unseen_source },
    );
    defer alloc.free(fixture);
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", fixture);

    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    const outcome = try store.applyWorkspaceDirectoryPatch(alloc, .{
        .workspace_root = primary,
        .patch = .{ .remove = first },
        .observed_sources = &observed_sources,
    });
    try std.testing.expect(outcome == .committed);

    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const directories = parsed.value.object
        .get("workspaces").?.object
        .get(primary).?.object
        .get("additional_directories").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), directories.len);
    try std.testing.expectEqualStrings(unseen_source, directories[0].string);
}

test "workspace directory removal stabilizes observed survivor identity" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "removed", .default_dir);
    try tmp.dir.createDir(std.testing.io, "survivor", .default_dir);
    try tmp.dir.createDir(std.testing.io, "retarget", .default_dir);
    tmp.dir.symLink(std.testing.io, "removed", "removed-link", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is unavailable"),
        else => return err,
    };
    try tmp.dir.symLink(std.testing.io, "survivor", "survivor-link", .{ .is_directory = true });

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const removed = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "removed");
    defer alloc.free(removed);
    const survivor = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "survivor");
    defer alloc.free(survivor);
    const removed_source = try std.fs.path.resolve(alloc, &.{ primary, "../removed-link" });
    defer alloc.free(removed_source);
    const survivor_source = try std.fs.path.resolve(alloc, &.{ primary, "../survivor-link" });
    defer alloc.free(survivor_source);
    const observed_sources = [_]workspace_access.SavedSource{
        .{ .source = removed_source, .identity = removed },
        .{ .source = survivor_source, .identity = survivor },
    };
    const fixture = try std.fmt.allocPrint(
        alloc,
        "{{\"workspaces\":{{\"{s}\":{{\"additional_directories\":[\"{s}\",\"{s}\"]}}}}}}\n",
        .{ primary, removed_source, survivor_source },
    );
    defer alloc.free(fixture);
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", fixture);

    try tmp.dir.deleteFile(std.testing.io, "survivor-link");
    try tmp.dir.symLink(std.testing.io, "retarget", "survivor-link", .{ .is_directory = true });

    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    const outcome = try store.applyWorkspaceDirectoryPatch(alloc, .{
        .workspace_root = primary,
        .patch = .{ .remove = removed },
        .observed_sources = &observed_sources,
    });
    try std.testing.expect(outcome == .committed);

    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const directories = parsed.value.object
        .get("workspaces").?.object
        .get(primary).?.object
        .get("additional_directories").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), directories.len);
    try std.testing.expectEqualStrings(survivor, directories[0].string);
}

test "workspace directory removal prefers an unseen canonical survivor" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try writeStoreFixture(
        tmp.dir,
        "home/.reirin/settings.json",
        "{\"workspaces\":{\"/workspace\":{\"additional_directories\":[\"/unseen-before\",\"/target-alias\",\"/survivor-alias-a\",\"/survivor\",\"/survivor-alias-b\",\"/unseen-after\"]}}}\n",
    );

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const observed_sources = [_]workspace_access.SavedSource{
        .{ .source = "/target-alias", .identity = "/target" },
        .{ .source = "/survivor-alias-a", .identity = "/survivor" },
        .{ .source = "/survivor-alias-b", .identity = "/survivor" },
    };

    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    const outcome = try store.applyWorkspaceDirectoryPatch(alloc, .{
        .workspace_root = "/workspace",
        .patch = .{ .remove = "/target" },
        .observed_sources = &observed_sources,
    });
    try std.testing.expect(outcome == .committed);

    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings(
        "{\"workspaces\":{\"/workspace\":{\"additional_directories\":[\"/unseen-before\",\"/survivor\",\"/unseen-after\"]}}}\n",
        bytes,
    );
}

test "workspace directory removal removes an unseen exact target replacement" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try writeStoreFixture(
        tmp.dir,
        "home/.reirin/settings.json",
        "{\"workspaces\":{\"/workspace\":{\"additional_directories\":[\"/unseen-before\",\"/target\",\"/unseen-after\"]}}}\n",
    );

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const observed_sources = [_]workspace_access.SavedSource{.{
        .source = "/target-alias",
        .identity = "/target",
    }};

    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    const outcome = try store.applyWorkspaceDirectoryPatch(alloc, .{
        .workspace_root = "/workspace",
        .patch = .{ .remove = "/target" },
        .observed_sources = &observed_sources,
    });
    try std.testing.expect(outcome == .committed);

    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings(
        "{\"workspaces\":{\"/workspace\":{\"additional_directories\":[\"/unseen-before\",\"/unseen-after\"]}}}\n",
        bytes,
    );
}

test "workspace directory add prefers an unseen canonical survivor" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try writeStoreFixture(
        tmp.dir,
        "home/.reirin/settings.json",
        "{\"workspaces\":{\"/workspace\":{\"additional_directories\":[\"/survivor-alias\",\"/survivor\"]}}}\n",
    );

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const observed_sources = [_]workspace_access.SavedSource{.{
        .source = "/survivor-alias",
        .identity = "/survivor",
    }};

    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    const outcome = try store.applyWorkspaceDirectoryPatch(alloc, .{
        .workspace_root = "/workspace",
        .patch = .{ .add = "/added" },
        .observed_sources = &observed_sources,
    });
    try std.testing.expect(outcome == .committed);

    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings(
        "{\"workspaces\":{\"/workspace\":{\"additional_directories\":[\"/survivor\",\"/added\"]}}}\n",
        bytes,
    );
}

test "workspace directory add counts an unseen command line root once" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");

    var fixture: std.Io.Writer.Allocating = .init(alloc);
    defer fixture.deinit();
    try fixture.writer.writeAll("{\"workspaces\":{\"/workspace\":{\"additional_directories\":[");
    for (0..workspace_access.max_additional_directories - 1) |index| {
        if (index > 0) try fixture.writer.writeByte(',');
        try fixture.writer.print("\"/unseen-{d}\"", .{index});
    }
    try fixture.writer.writeAll("]}}}\n");
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", fixture.written());

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    const outcome = try store.applyWorkspaceDirectoryPatch(alloc, .{
        .workspace_root = "/workspace",
        .patch = .{ .add = "/added" },
        .command_line_directories = &.{"/unseen-0"},
    });
    try std.testing.expect(outcome == .committed);

    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const directories = parsed.value.object
        .get("workspaces").?.object
        .get("/workspace").?.object
        .get("additional_directories").?.array.items;
    try std.testing.expectEqual(workspace_access.max_additional_directories, directories.len);
    for (directories[0 .. directories.len - 1], 0..) |directory, index| {
        const expected = try std.fmt.allocPrint(alloc, "/unseen-{d}", .{index});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, directory.string);
    }
    try std.testing.expectEqualStrings("/added", directories[directories.len - 1].string);
}

test "workspace directory existing add stabilizes a retargeted observed source" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "first", .default_dir);
    try tmp.dir.createDir(std.testing.io, "second", .default_dir);
    tmp.dir.symLink(std.testing.io, "first", "saved-link", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is unavailable"),
        else => return err,
    };

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const first = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "first");
    defer alloc.free(first);
    const source = try std.fs.path.resolve(alloc, &.{ primary, "../saved-link" });
    defer alloc.free(source);
    const observed_sources = [_]workspace_access.SavedSource{.{
        .source = source,
        .identity = first,
    }};
    const fixture = try std.fmt.allocPrint(
        alloc,
        "{{\"workspaces\":{{\"{s}\":{{\"additional_directories\":[\"{s}\"]}}}}}}\n",
        .{ primary, source },
    );
    defer alloc.free(fixture);
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", fixture);

    try tmp.dir.deleteFile(std.testing.io, "saved-link");
    try tmp.dir.symLink(std.testing.io, "second", "saved-link", .{ .is_directory = true });

    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    const outcome = try store.applyWorkspaceDirectoryPatch(alloc, .{
        .workspace_root = primary,
        .patch = .{ .add = first },
        .observed_sources = &observed_sources,
    });
    try std.testing.expect(outcome == .committed);

    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const directories = parsed.value.object
        .get("workspaces").?.object
        .get(primary).?.object
        .get("additional_directories").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), directories.len);
    try std.testing.expectEqualStrings(first, directories[0].string);
}

test "workspace directory capacity compaction uses observed source identities" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "shared", .default_dir);
    try tmp.dir.createDir(std.testing.io, "retarget", .default_dir);
    try tmp.dir.createDir(std.testing.io, "added", .default_dir);

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const shared = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "shared");
    defer alloc.free(shared);
    const added = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "added");
    defer alloc.free(added);

    var aliases: [workspace_access.max_additional_directories][]u8 = undefined;
    var observed: [workspace_access.max_additional_directories]workspace_access.SavedSource = undefined;
    var initialized: usize = 0;
    defer for (aliases[0..initialized]) |path| alloc.free(path);
    for (&aliases, &observed, 0..) |*alias, *source, index| {
        const name = try std.fmt.allocPrint(alloc, "stable-link-{d}", .{index});
        defer alloc.free(name);
        tmp.dir.symLink(std.testing.io, "shared", name, .{ .is_directory = true }) catch |err| switch (err) {
            error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is unavailable"),
            else => return err,
        };
        alias.* = try std.fs.path.resolve(alloc, &.{ primary, "..", name });
        source.* = .{ .source = alias.*, .identity = shared };
        initialized += 1;
    }

    var fixture: std.Io.Writer.Allocating = .init(alloc);
    defer fixture.deinit();
    try fixture.writer.writeAll("{\"workspaces\":{");
    try std.json.Stringify.value(primary, .{}, &fixture.writer);
    try fixture.writer.writeAll(":{\"additional_directories\":[");
    for (aliases, 0..) |alias, index| {
        if (index > 0) try fixture.writer.writeByte(',');
        try std.json.Stringify.value(alias, .{}, &fixture.writer);
    }
    try fixture.writer.writeAll("]}}}\n");
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", fixture.written());

    try tmp.dir.deleteFile(std.testing.io, "stable-link-15");
    try tmp.dir.symLink(std.testing.io, "retarget", "stable-link-15", .{ .is_directory = true });

    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    const outcome = try store.applyWorkspaceDirectoryPatch(alloc, .{
        .workspace_root = primary,
        .patch = .{ .add = added },
        .observed_sources = &observed,
    });
    try std.testing.expect(outcome == .committed);

    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const directories = parsed.value.object
        .get("workspaces").?.object
        .get(primary).?.object
        .get("additional_directories").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), directories.len);
    try std.testing.expectEqualStrings(shared, directories[0].string);
    try std.testing.expectEqualStrings(added, directories[1].string);
}

test "workspace directory add compacts saved aliases before applying effective capacity" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "shared", .default_dir);
    try tmp.dir.createDir(std.testing.io, "added", .default_dir);

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const shared = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "shared");
    defer alloc.free(shared);
    const added = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "added");
    defer alloc.free(added);

    var aliases: [workspace_access.max_additional_directories][]u8 = undefined;
    var observed: [workspace_access.max_additional_directories]workspace_access.SavedSource = undefined;
    var initialized: usize = 0;
    defer for (aliases[0..initialized]) |path| alloc.free(path);
    for (&aliases, &observed, 0..) |*alias, *source, index| {
        const name = try std.fmt.allocPrint(alloc, "shared-link-{d}", .{index});
        defer alloc.free(name);
        tmp.dir.symLink(std.testing.io, "shared", name, .{ .is_directory = true }) catch |err| switch (err) {
            error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is unavailable"),
            else => return err,
        };
        alias.* = try std.fs.path.resolve(alloc, &.{ primary, "..", name });
        source.* = .{ .source = alias.*, .identity = shared };
        initialized += 1;
    }

    var fixture: std.Io.Writer.Allocating = .init(alloc);
    defer fixture.deinit();
    try fixture.writer.writeAll("{\"workspaces\":{");
    try std.json.Stringify.value(primary, .{}, &fixture.writer);
    try fixture.writer.writeAll(":{\"additional_directories\":[");
    for (aliases, 0..) |alias, index| {
        if (index > 0) try fixture.writer.writeByte(',');
        try std.json.Stringify.value(alias, .{}, &fixture.writer);
    }
    try fixture.writer.writeAll("]}}}\n");
    try writeStoreFixture(tmp.dir, "home/.reirin/settings.json", fixture.written());

    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    const outcome = try store.applyWorkspaceDirectoryPatch(alloc, .{
        .workspace_root = primary,
        .patch = .{ .add = added },
        .observed_sources = &observed,
        .command_line_directories = &.{aliases[1]},
    });
    try std.testing.expect(outcome == .committed);

    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const directories = parsed.value.object
        .get("workspaces").?.object
        .get(primary).?.object
        .get("additional_directories").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), directories.len);
    const retained_identity = try workspace_access.storedDirectoryIdentityAlloc(
        alloc,
        primary,
        directories[0].string,
    );
    defer alloc.free(retained_identity);
    try std.testing.expectEqualStrings(shared, retained_identity);
    try std.testing.expectEqualStrings(added, directories[1].string);
}

test "daemon autostart helpers require home and read only the profile-global preference" {
    const alloc = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    try std.testing.expectError(error.HomeNotSet, readDaemonAutostart(alloc));
    try std.testing.expectError(error.HomeNotSet, writeDaemonAutostart(alloc, true));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try environment.put("HOME", home);
    try std.testing.expect(!try readDaemonAutostart(alloc));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, ".reirin", .{}));
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    const Case = struct { bytes: []const u8, expected: bool = false };
    for ([_]Case{
        .{ .bytes = "{}" },
        .{ .bytes = "{\"workspaces\":{\"/workspace\":{\"daemon_autostart\":true}}}" },
        .{ .bytes = "{\"daemon_autostart\":false}" },
        .{ .bytes = "{\"daemon_autostart\":true,\"provider\":\"missing\",\"providers\":false,\"model\":7}", .expected = true },
    }) |case| {
        try writeStoreFixture(tmp.dir, ".reirin/settings.json", case.bytes);
        try std.testing.expectEqual(case.expected, try readDaemonAutostart(alloc));
    }
    for ([_][]const u8{ "{broken", "[]", "{\"daemon_autostart\":null}", "{\"daemon_autostart\":\"true\"}", "{\"daemon_autostart\":1}" }) |bytes| {
        try writeStoreFixture(tmp.dir, ".reirin/settings.json", bytes);
        try std.testing.expectError(error.InvalidSettingsFormat, readDaemonAutostart(alloc));
    }
    const oversized = try alloc.alloc(u8, max_settings_bytes + 1);
    defer alloc.free(oversized);
    @memset(oversized, ' ');
    @memcpy(oversized[0..2], "{}");
    try writeStoreFixture(tmp.dir, ".reirin/settings.json", oversized);
    try std.testing.expectError(error.SettingsTooLarge, readDaemonAutostart(alloc));
}

test "daemon autostart write helper preserves profile data without requiring a configured provider" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try writeStoreFixture(tmp.dir, ".reirin/settings.json", "{\"future\":7,\"provider\":\"missing\",\"workspaces\":{\"/workspace\":{\"context\":false}}}\n");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    try environment.put("HOME", home);
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    for ([_]bool{ true, false }) |enabled| {
        try writeDaemonAutostart(alloc, enabled);
        try std.testing.expectEqual(enabled, try readDaemonAutostart(alloc));
        try writeDaemonAutostart(alloc, enabled);
        var store = try Store.initFromHome(alloc, home, .read_only);
        defer store.deinit(alloc);
        var primary = try store.loadPrimary(alloc);
        defer primary.deinit(alloc);
        try std.testing.expect(primary == .valid);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, primary.valid, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(i64, 7), parsed.value.object.get("future").?.integer);
        try std.testing.expectEqualStrings("missing", parsed.value.object.get("provider").?.string);
        try std.testing.expect(!parsed.value.object.get("workspaces").?.object.get("/workspace").?.object.get("context").?.bool);
    }
}

test "daemon autostart malformed saved value blocks unrelated writes" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    for ([_][]const u8{ "null", "1", "\"true\"", "{}", "[]" }) |value| {
        const bytes = try std.fmt.allocPrint(alloc, "{{\"daemon_autostart\":{s},\"future\":7}}\n", .{value});
        defer alloc.free(bytes);
        try writeStoreFixture(tmp.dir, ".reirin/settings.json", bytes);
        var store = try Store.initFromHome(alloc, home, .writable);
        defer store.deinit(alloc);
        try std.testing.expectError(error.InvalidSettingsFormat, store.applyUserPatch(alloc, .{ .update_check = false }));
        const saved = try store.readPrimaryForTest(alloc);
        defer alloc.free(saved);
        try std.testing.expectEqualStrings(bytes, saved);
    }
}
test "telemetry user patch persists independent consent preserves unknown fields and configures runtime" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const consent = @import("../telemetry/consent.zig");
    const test_env = @import("../shared/test_env.zig");
    const consent_scope = telemetry.overrideConsentForTest(.{ .enabled = false });
    defer consent_scope.restore();
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    // Consent persistence must not also initialize the implicit log/identity
    // stores. Metadata logging has its own test above.
    const debug = telemetry.overrideDebugForTest(.{ .log_level = .err });
    defer debug.restore();
    _ = try test_env.stableEmptyTestEnviron();
    io_mod.setEnvironMap(&environment);
    defer test_env.restoreTestEnviron();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try writeStoreFixture(tmp.dir, ".reirin/settings.json", "{\"future\":7,\"telemetry\":{\"enabled\":true,\"content\":false,\"future\":9},\"workspaces\":{\"/workspace\":{\"session_search\":false}}}\n");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    const Case = struct { patch: UserSettingsPatch, expected: TelemetrySettings };
    for ([_]Case{
        .{ .patch = .{ .telemetry_enabled = false }, .expected = .{ .enabled = false } },
        .{ .patch = .{ .telemetry_content = true }, .expected = .{ .enabled = false, .content = true } },
        .{ .patch = .{ .telemetry_enabled = true, .telemetry_content = false }, .expected = .{ .enabled = true, .content = false } },
    }) |case| {
        try std.testing.expect(!case.patch.isEmpty());
        const outcome = try store.applyUserPatch(alloc, case.patch);
        try std.testing.expect(outcome == .committed);
        const bytes = try store.readPrimaryForTest(alloc);
        defer alloc.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        const saved = parsed.value.object.get("telemetry").?;
        try std.testing.expectEqual(case.expected, try TelemetrySettings.fromJson(saved));
        try std.testing.expectEqual(case.expected.enabled, consent.uploadEnabled());
        try std.testing.expectEqual(case.expected.content, consent.contentEnabled());
        try std.testing.expectEqual(@as(i64, 9), saved.object.get("future").?.integer);
        try std.testing.expectEqual(@as(i64, 7), parsed.value.object.get("future").?.integer);
        try std.testing.expect(!parsed.value.object.get("workspaces").?.object.get("/workspace").?.object.get("session_search").?.bool);
    }
    telemetry.configure(.{ .enabled = false, .content = true });
    const unchanged = try store.applyUserPatch(alloc, .{ .telemetry_enabled = true, .telemetry_content = false });
    try std.testing.expect(unchanged == .unchanged);
    try std.testing.expect(consent.uploadEnabled());
    try std.testing.expect(!consent.contentEnabled());
}

test "telemetry user patch rejects malformed consent without changing disk or runtime" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const consent = @import("../telemetry/consent.zig");
    const test_env = @import("../shared/test_env.zig");
    const previous = telemetry.settings();
    defer telemetry.configure(previous);
    io_mod.setEnvironMap(try test_env.stableEmptyTestEnviron());
    defer test_env.restoreTestEnviron();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    for ([_][]const u8{
        "{\"telemetry\":false}",
        "{\"telemetry\":{\"enabled\":true,\"content\":\"false\"}}",
    }) |fixture| {
        try writeStoreFixture(tmp.dir, ".reirin/settings.json", fixture);
        var store = try Store.initFromHome(alloc, home, .writable);
        defer store.deinit(alloc);
        telemetry.configure(.{ .enabled = false });
        try std.testing.expectError(error.InvalidSettingsFormat, store.applyUserPatch(alloc, .{ .telemetry_enabled = true }));
        const bytes = try store.readPrimaryForTest(alloc);
        defer alloc.free(bytes);
        try std.testing.expectEqualStrings(fixture, bytes);
        try std.testing.expect(!consent.uploadEnabled());
        try std.testing.expect(!consent.contentEnabled());
    }
}

test "telemetry indeterminate commit leaves runtime consent unchanged" {
    const alloc = std.testing.allocator;
    const test_env = @import("../shared/test_env.zig");
    const previous = telemetry.settings();
    defer telemetry.configure(previous);
    io_mod.setEnvironMap(try test_env.stableEmptyTestEnviron());
    defer test_env.restoreTestEnviron();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".reirin");
    try writeStoreFixture(tmp.dir, ".reirin/settings.json", "{\"telemetry\":{\"enabled\":false,\"content\":false}}");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    telemetry.configure(.{ .enabled = false });
    store.failParentSyncAfterRenameForTest();
    try std.testing.expectError(error.SettingsCommitIndeterminate, store.applyUserPatch(alloc, .{ .telemetry_content = true }));
    try std.testing.expect(!telemetry.settings().enabled);
    try std.testing.expect(!telemetry.contentEnabled());
    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("telemetry").?.object.get("content").?.bool);
}
