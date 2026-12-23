const std = @import("std");
const host_mod = @import("host.zig");
const session_host = @import("session_host.zig");
const RootStopReason = @import("background.zig").StopReason;
const acp = @import("engine/runtime.zig");
const jsonrpc = @import("../shared/jsonrpc.zig");
const acp_adapter = @import("acp.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");
const i18n = @import("../i18n/i18n.zig");
const environment_mod = @import("environment.zig");
const session_store = @import("../session/session_store.zig");
const settings = @import("settings.zig");
const commands = @import("commands.zig");
const command_runtime = @import("command_runtime.zig");
const queries = @import("queries.zig");
const drafts = @import("drafts.zig");
const config_runtime = @import("../config/config_runtime.zig");
const localized_text = @import("../i18n/localized_text.zig");
const model_provider = @import("../config/model_provider.zig");
const host_target = @import("../hosts/target.zig");
const js_host_session_store = @import("../session/js_host_session_store.zig");
const session_display_metadata = @import("../session/session_display_metadata.zig");
const child_snapshot = @import("child_snapshot.zig");
const block_detail = @import("block_detail.zig");
const image_attachments = @import("../images/image_attachments.zig");
const startup_config = @import("engine/startup_config.zig");
const provider_keys = @import("../auth/provider_keys.zig");
const acp_sessions = @import("engine/sessions.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const transcript = @import("transcript.zig");
const visual_mod = @import("../visual/root.zig");
const whiteboard_runtime = @import("whiteboard_runtime.zig");
const Allocator = std.mem.Allocator;
pub const Config = acp.Config;
pub const park_after_ms: i64 = 5 * 60 * 1000;

/// Preamble data is copied once; sessions copy their own retained defaults.
const ConnectionConfig = struct {
    arena: *std.heap.ArenaAllocator,
    environment: environment_mod.Environment,
    model: ?[]const u8 = null,
    log_file: ?[]const u8 = null,
    locale: ?[]const u8 = null,
    permission_mode: ?types.PermissionMode = null,
    launch: ?Config.LaunchOverrides = null,
    context_limit_overrides: ?[]const config_runtime.context_limits.Override = null,
    additional_directories: ?[]const []const u8 = null,
    saved_directories_suppressed: ?bool = null,
    startup_snapshot: ?startup_config.StartupState = null,

    fn parse(alloc: Allocator, params: std.json.Value) !ConnectionConfig {
        if (params != .object) return error.InvalidParams;
        const arena = try alloc.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(alloc);
        errdefer {
            arena.deinit();
            alloc.destroy(arena);
        }
        const owned = arena.allocator();
        var result: ConnectionConfig = .{
            .arena = arena,
            .environment = try environment_mod.Environment.initValues(owned, field(params, "environment") orelse return error.InvalidParams),
        };
        result.model = try ownedOptionalString(owned, params, "model");
        if (try ownedOptionalString(owned, params, "permission_mode")) |mode| result.permission_mode = types.PermissionMode.parse(mode) orelse return error.InvalidParams;
        result.log_file = try ownedOptionalString(owned, params, "log_file");
        if (result.log_file) |path| {
            if (!std.fs.path.isAbsolute(path) or path.len >= std.Io.Dir.max_path_bytes) return error.InvalidParams;
        }
        if (field(params, "locale")) |value| {
            if (value != .null) {
                if (value != .string or std.meta.stringToEnum(i18n.Locale, value.string) == null) return error.InvalidParams;
                result.locale = try owned.dupe(u8, value.string);
            }
        }
        if (field(params, "context_limits")) |value| {
            if (value != .object) return error.InvalidParams;
            var entries = value.object.iterator();
            while (entries.next()) |entry| {
                const item = entry.value_ptr.*;
                if (!(item == .integer and item.integer >= 0) and !(item == .string and std.mem.eql(u8, item.string, "off"))) return error.InvalidParams;
            }
            const parsed = config_runtime.context_limits.parseJsonObject(value) catch return error.InvalidParams;
            var limits: std.ArrayList(config_runtime.context_limits.Override) = .empty;
            inline for (std.meta.fields(config_runtime.context_limits.Name)) |entry| {
                const name: config_runtime.context_limits.Name = @enumFromInt(entry.value);
                if (parsed.get(name)) |limit| try limits.append(owned, .{ .name = name, .value = limit.value });
            }
            result.context_limit_overrides = try limits.toOwnedSlice(owned);
        }
        if (field(params, "additional_workspace_dirs")) |value| {
            if (value != .array) return error.InvalidParams;
            const directories = try owned.alloc([]const u8, value.array.items.len);
            for (value.array.items, directories) |directory, *destination| {
                if (directory != .string or !std.fs.path.isAbsolute(directory.string) or std.mem.findScalar(u8, directory.string, 0) != null) return error.InvalidParams;
                destination.* = try owned.dupe(u8, directory.string);
            }
            result.additional_directories = directories;
        }
        if (field(params, "no_additional_dirs")) |value| {
            if (value != .bool) return error.InvalidParams;
            result.saved_directories_suppressed = value.bool;
        }
        if (field(params, "launch")) |value| {
            if (value != .object) return error.InvalidParams;
            var launch: Config.LaunchOverrides = .{};
            launch.model = try ownedOptionalString(owned, value, "model");
            if (launch.model != null and result.model != null and !std.mem.eql(u8, launch.model.?, result.model.?)) return error.InvalidParams;
            if (try ownedOptionalString(owned, value, "provider")) |provider| launch.provider = model_provider.parse(provider) orelse return error.InvalidParams;
            if (try ownedOptionalString(owned, value, "effort")) |effort| launch.effort = types.ReasoningEffort.parse(effort) orelse return error.InvalidParams;
            if (try ownedOptionalString(owned, value, "reply_style")) |style| launch.output_style = config_runtime.output_style.Style.parse(style) orelse return error.InvalidParams;
            if (try ownedOptionalString(owned, value, "language")) |language| launch.language = i18n.Language.parse(language) orelse return error.InvalidParams;
            if (field(value, "fast")) |fast| {
                if (fast != .null) {
                    if (fast != .bool) return error.InvalidParams;
                    launch.fast = fast.bool;
                }
            }
            result.launch = launch;
        }
        return result;
    }

    fn deinit(self: *ConnectionConfig, alloc: Allocator) void {
        if (self.startup_snapshot) |*snapshot| snapshot.deinit(alloc);
        self.arena.deinit();
        alloc.destroy(self.arena);
    }
};

fn ownedOptionalString(alloc: Allocator, params: std.json.Value, key: []const u8) !?[]const u8 {
    const value = field(params, key) orelse return null;
    if (value == .null) return null;
    if (value != .string or value.string.len == 0 or std.mem.findScalar(u8, value.string, 0) != null) return error.InvalidParams;
    return try alloc.dupe(u8, value.string);
}

const Entry = struct {
    session: *session_host.SessionHost,
    workspace_root: []u8,
    removed: bool = false,
    closing: bool = false,
    parking: bool = false,
    opening: bool = false,
    acp_connection_id: ?u64 = null,
    /// Short unlocked reads (registry polls, crew sampling) pinned under the
    /// registry mutex. Close waits for them before parking; idle parking
    /// skips a pinned session. Changes broadcast admission_cond.
    pins: usize = 0,
    /// Monotonic stamp assigned when a session parks, used for LRU eviction.
    parked_order: u64 = 0,
};

/// The registry is the sole admission point for writable session hosts. The
/// existing Store acquires session.lock, including on reopening a parked host.
pub const Registry = struct {
    pub const default_max_parked_sessions: usize = 32;
    pub const default_max_hot_detached_sessions: usize = 2;

    alloc: Allocator,
    cfg: Config,
    mutex: std.Io.Mutex = .init,
    sessions: std.StringHashMapUnmanaged(Entry) = .empty,
    opening_ids: std.StringHashMapUnmanaged(void) = .empty,
    active_by_connection: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    outbound_request_ids: std.atomic.Value(u64) = .init(1),
    connection_configs: std.AutoHashMapUnmanaged(u64, ConnectionConfig) = .empty,
    blobs: queries.BlobStore,
    daemon_event_ctx: ?*anyopaque = null,
    daemon_event_fn: ?*const fn (*anyopaque, []const u8) void = null,
    daemon_update: ?*@import("../update/service.zig").Daemon = null,
    autostart: ?settings.Autostart = null,
    stopped: bool = false,
    inflight: usize = 0,
    max_parked_sessions: usize = default_max_parked_sessions,
    max_hot_detached_sessions: usize = default_max_hot_detached_sessions,
    next_parked_order: u64 = 1,
    admission_cond: std.Io.Condition = .init,
    poll_pinned_hook: if (@import("builtin").is_test) ?session_host.TestHook else void = if (@import("builtin").is_test) null else {},
    open_unlocked_hook: if (@import("builtin").is_test) ?OpenHook else void = if (@import("builtin").is_test) null else {},
    admission_wait_event: if (@import("builtin").is_test) ?*std.Io.Event else void = if (@import("builtin").is_test) null else {},

    const OpenHookKind = enum { create, load, reopen, park };
    const OpenHook = struct {
        ctx: *anyopaque,
        run: *const fn (*anyopaque, OpenHookKind, ?[]const u8) void,
    };

    const AcpAdmission = struct {
        session: *session_host.SessionHost,
        claimed: bool,
    };

    /// Standard ACP opens acquire their exclusive claim atomically with host
    /// admission. Meta clients share the host without acquiring a claim.
    pub fn openAcp(self: *Registry, connection: *host_mod.Connection, options: union(enum) {
        create: session_host.CreateOptions,
        load: session_host.LoadOptions,
    }) !AcpAdmission {
        const plain = connection.info.kind == .acp and !connection.info.reirin;
        const acp_claim: ?u64 = if (plain) connection.id else null;
        return switch (options) {
            .create => |value| self.createWithClaim(value, acp_claim),
            .load => |value| self.loadWithClaim(value, acp_claim),
        };
    }

    /// A validated plain ACP target replaces only this connection's active
    /// attachment. Failed target admission never reaches this transition.
    pub fn switchAcp(self: *Registry, connection_id: u64, target_id: []const u8) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        const previous = self.active_by_connection.get(connection_id) orelse {
            self.mutex.unlock(io_mod.getIo());
            return;
        };
        if (std.mem.eql(u8, previous, target_id)) {
            self.mutex.unlock(io_mod.getIo());
            return;
        }
        self.mutex.unlock(io_mod.getIo());
        // The canonical registry key outlives cancellation and writer release.
        // Keep the old attachment live until its cancelled prompt response is
        // flushed; the caller attaches and responds for the target afterward.
        try self.closeAcpConnection(previous, connection_id, .cancel, null);
    }

    /// Only a newly acquired claim is rolled back after a rejected ACP open;
    /// a failed same-owner reload must not release its existing claim.
    pub fn rollbackAcpAdmission(self: *Registry, session_id: []const u8, connection_id: u64) void {
        self.closeAcpConnection(session_id, connection_id, .cancel, null) catch |err| {
            @import("../telemetry/telemetry.zig").log(.err, "host", .{}, "ACP admission rollback failed err={s}", .{@errorName(err)});
        };
    }

    pub fn init(alloc: Allocator, cfg: Config) !Registry {
        if (comptime host_target.is_wasm) return .{ .alloc = alloc, .cfg = cfg, .blobs = queries.BlobStore.init(alloc) };
        const configured_home = cfg.home_override orelse io_mod.getenv("HOME") orelse io_mod.getenv("USERPROFILE") orelse return error.HomeUnavailable;
        // Blob backing opens its profile path without following components, so
        // a symlinked HOME must be resolved first, as skills discovery does.
        const home = io_mod.realpathAlloc(alloc, configured_home) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try alloc.dupe(u8, configured_home),
        };
        defer alloc.free(home);
        const sessions_dir = try std.fs.path.join(alloc, &.{ home, ".reirin", "sessions" });
        defer alloc.free(sessions_dir);
        return .{ .alloc = alloc, .cfg = cfg, .blobs = try queries.BlobStore.initProfile(alloc, home, .{ .sessions_dir = sessions_dir }) };
    }

    pub fn deinit(self: *Registry) void {
        self.shutdown();
        var iterator = self.sessions.iterator();
        while (iterator.next()) |entry| {
            entry.value_ptr.session.deinit();
            self.alloc.destroy(entry.value_ptr.session);
            self.alloc.free(entry.value_ptr.workspace_root);
            self.alloc.free(entry.key_ptr.*);
        }
        self.sessions.deinit(self.alloc);
        var opening_keys = self.opening_ids.keyIterator();
        while (opening_keys.next()) |key| self.alloc.free(key.*);
        self.opening_ids.deinit(self.alloc);
        self.active_by_connection.deinit(self.alloc);
        var configs = self.connection_configs.valueIterator();
        while (configs.next()) |config| config.deinit(self.alloc);
        self.connection_configs.deinit(self.alloc);
        self.blobs.deinit();
    }

    pub fn setDaemonEvents(self: *Registry, ctx: ?*anyopaque, callback: ?*const fn (*anyopaque, []const u8) void) void {
        self.daemon_event_ctx = ctx;
        self.daemon_event_fn = callback;
    }

    pub fn setAutostart(self: *Registry, value: ?settings.Autostart) void {
        self.autostart = value;
    }
    /// The transport enforces first-message ordering before calling this seam.
    pub fn configureConnection(self: *Registry, connection: *host_mod.Connection, params: std.json.Value) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.stopped) return error.HostStopped;
        if (self.connection_configs.contains(connection.id)) return error.InvalidParams;
        var config = try ConnectionConfig.parse(self.alloc, params);
        errdefer config.deinit(self.alloc);
        try self.connection_configs.putNoClobber(self.alloc, connection.id, config);
        if (config.locale) |locale| connection.info.locale = locale;
    }

    /// Returned slices live in the request allocator; SessionHost retains copies.
    fn openOptions(self: *Registry, alloc: Allocator, connection: *host_mod.Connection, params: std.json.Value, workspace: []const u8) !session_host.CreateOptions {
        if (!std.fs.path.isAbsolute(workspace)) return error.InvalidParams;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var options: session_host.CreateOptions = .{ .workspace_root = workspace, .initialize_params = connection.initialize_params };
        if (self.connection_configs.getPtr(connection.id)) |config| {
            options.model = config.model;
            options.log_file = config.log_file;
            options.launch = config.launch;
            if (connection.info.remote_origin == null) options.permission_mode = config.permission_mode;
            options.context_limit_overrides = config.context_limit_overrides;
            options.additional_directories = config.additional_directories;
            options.saved_directories_suppressed = config.saved_directories_suppressed;
            options.environment = config.environment.map();
        }
        // Copy borrowed defaults while holding the map lock, so disconnect may
        // release the preamble without invalidating an admitted create/load.
        // A remote connection uses the daemon's environment, not its local defaults.
        const environment = try alloc.create(environment_mod.Environment);
        environment.* = if (connection.info.remote_origin != null)
            try environment_mod.Environment.init(alloc, null)
        else if (field(params, "environment")) |value|
            try environment_mod.Environment.initValues(alloc, value)
        else
            try environment_mod.Environment.init(alloc, options.environment);
        options.environment = environment.map();
        if (try ownedOptionalString(alloc, params, "model")) |model| options.model = model else if (options.model) |model| options.model = try alloc.dupe(u8, model);
        if (options.log_file) |path| options.log_file = try alloc.dupe(u8, path);
        if (options.launch) |*launch| {
            if (launch.model) |model| launch.model = try alloc.dupe(u8, model);
        }
        if (options.context_limit_overrides) |limits| options.context_limit_overrides = try alloc.dupe(config_runtime.context_limits.Override, limits);
        if (options.additional_directories) |directories| {
            const owned = try alloc.alloc([]const u8, directories.len);
            for (directories, owned) |directory, *destination| destination.* = try alloc.dupe(u8, directory);
            options.additional_directories = owned;
        }
        if (try ownedOptionalString(alloc, params, "permission_mode")) |permission| options.permission_mode = types.PermissionMode.parse(permission) orelse return error.InvalidParams;
        if (connection.info.kind == .acp and !connection.info.reirin) {
            if (self.connection_configs.getPtr(connection.id)) |config| if (config.startup_snapshot) |*snapshot| {
                const copy = try alloc.create(startup_config.StartupState);
                copy.* = try snapshot.dupe(alloc);
                options.startup_snapshot = copy;
            };
        }
        return options;
    }
    /// Request-arena snapshot for pre-attach settings and connection queries.
    pub fn connectionEnvironment(self: *Registry, alloc: Allocator, connection: *host_mod.Connection) !*environment_mod.Environment {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const config = self.connection_configs.getPtr(connection.id);
        const source = if (connection.info.remote_origin != null) null else if (config) |value| value.environment.map() else null;
        const environment = try alloc.create(environment_mod.Environment);
        environment.* = try environment_mod.Environment.init(alloc, source);
        if (config) |value| try environment.setLogPath(value.log_file);
        return environment;
    }

    pub fn connectionPresentation(self: *Registry, alloc: Allocator, connection: *host_mod.Connection) !struct {
        language: i18n.Language,
        animations: config_runtime.motion_level.MotionLevel,
        locale: i18n.Locale,
    } {
        const environment = try self.connectionEnvironment(alloc, connection);
        const values = environment.map();
        var detailed = try config_runtime.loadMergedSettingsDetailedFromHome(
            alloc,
            self.cfg.home_override orelse values.get("HOME") orelse values.get("USERPROFILE"),
            values.get("PWD") orelse self.cfg.workspace_root_override orelse ".",
        );
        defer detailed.deinit(alloc);
        const language = detailed.settings.language orelse .auto;
        return .{
            .language = language,
            .animations = config_runtime.motion_level.effective(detailed.settings.animations),
            .locale = i18n.resolve_environment(language, values.get("LC_ALL"), values.get("LC_MESSAGES"), values.get("LANG")),
        };
    }

    pub fn validateAcpInitialize(self: *Registry, connection: *host_mod.Connection) !?acp.InitializationRejection {
        if (connection.info.kind != .acp or connection.info.reirin or self.cfg.minimal_kernel or host_target.is_wasm) return null;
        self.mutex.lockUncancelable(io_mod.getIo());
        const captured = if (self.connection_configs.getPtr(connection.id)) |config| config.startup_snapshot != null else false;
        self.mutex.unlock(io_mod.getIo());
        if (captured) return null;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const alloc = arena.allocator();
        const workspace = try io_mod.realpathAlloc(alloc, self.cfg.workspace_root_override orelse ".");
        const options = try self.openOptions(alloc, connection, .{ .object = .empty }, workspace);
        defer if (options.startup_snapshot) |snapshot| snapshot.deinit(alloc);
        var binding = io_mod.bindEnvironmentWithLogPath(options.environment.?, options.log_file orelse self.cfg.log_file);
        defer binding.deinit();
        var cfg = self.cfg;
        cfg.workspace_root_override = options.environment.?.get("PWD") orelse workspace;
        cfg.model_override = options.model orelse cfg.model_override;
        if (options.launch) |launch| cfg.launch = launch;
        const locale = if (connection.info.locale) |value| std.meta.stringToEnum(i18n.Locale, value) orelse .en else .en;
        var snapshot: ?startup_config.StartupState = null;
        defer if (snapshot) |*value| value.deinit(self.alloc);
        if (try acp.validateAcpStartup(self.alloc, cfg, options.environment.?, locale, &snapshot)) |rejection| return rejection;
        // Native plain ACP never admits private libreirin tools; the record
        // lands in this connection's explicit telemetry destination.
        telemetry.log(.info, "acp", .{}, "libreirin host capabilities tools=0 instructions_bytes=0", .{});
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.stopped) return error.HostStopped;
        if (self.connection_configs.getPtr(connection.id)) |config| {
            if (config.startup_snapshot == null) {
                config.startup_snapshot = snapshot;
                snapshot = null;
            }
        } else {
            const retained = try self.alloc.create(std.heap.ArenaAllocator);
            retained.* = std.heap.ArenaAllocator.init(self.alloc);
            errdefer {
                retained.deinit();
                self.alloc.destroy(retained);
            }
            try self.connection_configs.putNoClobber(self.alloc, connection.id, .{
                .arena = retained,
                .environment = try environment_mod.Environment.init(retained.allocator(), options.environment),
                .startup_snapshot = snapshot,
            });
            snapshot = null;
        }
        return null;
    }

    pub fn create(self: *Registry, options: session_host.CreateOptions) !*session_host.SessionHost {
        return (try self.createWithClaim(options, null)).session;
    }

    fn createWithClaim(self: *Registry, options: session_host.CreateOptions, acp_claim: ?u64) !AcpAdmission {
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.stopped) {
            self.mutex.unlock(io_mod.getIo());
            return error.HostStopped;
        }
        self.inflight += 1;
        self.mutex.unlock(io_mod.getIo());
        var inflight_active = true;
        defer if (inflight_active) {
            self.mutex.lockUncancelable(io_mod.getIo());
            self.inflight -= 1;
            self.admission_cond.broadcast(io_mod.getIo());
            self.mutex.unlock(io_mod.getIo());
        };
        var bound_options = options;
        bound_options.blobs = &self.blobs;
        if (comptime @import("builtin").is_test) if (self.open_unlocked_hook) |hook| hook.run(hook.ctx, .create, null);
        const session = try session_host.SessionHost.create(self.alloc, self.cfg, bound_options);
        var inserted = false;
        errdefer if (!inserted) {
            session.deinit();
            self.alloc.destroy(session);
        };
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.stopped) return error.HostStopped;
        try self.insert(session, options.workspace_root);
        inserted = true;
        if (acp_claim) |connection_id| {
            self.sessions.getPtr(session.id()).?.acp_connection_id = connection_id;
        }
        self.inflight -= 1;
        inflight_active = false;
        self.admission_cond.broadcast(io_mod.getIo());
        return .{ .session = session, .claimed = acp_claim != null };
    }

    fn insert(self: *Registry, session: *session_host.SessionHost, workspace_root: []const u8) !void {
        const key = try self.alloc.dupe(u8, session.id());
        errdefer self.alloc.free(key);
        const workspace = try self.alloc.dupe(u8, workspace_root);
        errdefer self.alloc.free(workspace);
        session.daemon_event_ctx = self.daemon_event_ctx;
        session.daemon_event_fn = self.daemon_event_fn;
        session.daemon_update = self.daemon_update;
        session.new_session_context = self;
        session.new_session_fn = newSession;
        session.fork_fn = forkFromCommand;
        session.setting_changed_fn = settingChangedFromCommand;
        if (session.blobs == null) session.blobs = &self.blobs;
        if (session.drafts) |*store| try store.bindBlobs(session.blobs.?, session.id());
        session.resume_submission_fn = resumeSubmitted;
        session.fail_submission_fn = failSubmitted;
        session.runtime.outbound_request_ids = &self.outbound_request_ids;
        try self.sessions.putNoClobber(self.alloc, key, .{ .session = session, .workspace_root = workspace });
    }

    pub fn load(self: *Registry, options: session_host.LoadOptions) !*session_host.SessionHost {
        return (try self.loadWithClaim(options, null)).session;
    }

    fn loadWithClaim(self: *Registry, options: session_host.LoadOptions, acp_claim: ?u64) !AcpAdmission {
        self.mutex.lockUncancelable(io_mod.getIo());
        var locked = true;
        defer if (locked) self.mutex.unlock(io_mod.getIo());
        var lookup_id = options.session_id;
        while (true) {
            if (self.stopped) return error.HostStopped;
            if (self.opening_ids.contains(lookup_id)) {
                if (comptime @import("builtin").is_test) if (self.admission_wait_event) |ev| ev.set(io_mod.getIo());
                self.admission_cond.waitUncancelable(io_mod.getIo(), &self.mutex);
                continue;
            }
            if (self.sessions.getPtr(lookup_id)) |entry| {
                if (entry.opening or entry.closing) {
                    // A dead client's claim or an in-progress open/park remains
                    // reserved until its transition finishes. Join that transition.
                    if (comptime @import("builtin").is_test) if (self.admission_wait_event) |ev| ev.set(io_mod.getIo());
                    self.admission_cond.waitUncancelable(io_mod.getIo(), &self.mutex);
                    continue;
                }
                if (entry.removed) return error.SessionNotFound;
                if (acp_claim) |connection_id| {
                    if (entry.acp_connection_id) |owner| {
                        if (owner != connection_id) return error.AcpSessionBusy;
                    }
                }
                if (entry.session.state() != null) {
                    const claimed = if (acp_claim) |connection_id| blk: {
                        const fresh = entry.acp_connection_id == null;
                        if (fresh) entry.acp_connection_id = connection_id;
                        break :blk fresh;
                    } else false;
                    return .{ .session = entry.session, .claimed = claimed };
                }
                const session_key = self.sessions.getKey(lookup_id).?;
                const session = entry.session;
                entry.opening = true;
                self.inflight += 1;
                locked = false;
                self.mutex.unlock(io_mod.getIo());

                var reopen_options = options;
                reopen_options.session_id = session_key;
                if (comptime @import("builtin").is_test) if (self.open_unlocked_hook) |hook| hook.run(hook.ctx, .reopen, session_key);
                const reopen_result = session.reopen(reopen_options);

                self.mutex.lockUncancelable(io_mod.getIo());
                locked = true;
                const updated = self.sessions.getPtr(session_key).?;
                updated.opening = false;
                self.inflight -= 1;
                self.admission_cond.broadcast(io_mod.getIo());

                try reopen_result;
                if (self.stopped) return error.HostStopped;
                if (updated.removed) return error.SessionNotFound;
                updated.parked_order = 0;
                if (acp_claim) |connection_id| {
                    if (updated.acp_connection_id) |owner| {
                        if (owner != connection_id) return error.AcpSessionBusy;
                    }
                }
                const claimed = if (acp_claim) |connection_id| blk: {
                    const fresh = updated.acp_connection_id == null;
                    if (fresh) updated.acp_connection_id = connection_id;
                    break :blk fresh;
                } else false;
                return .{ .session = updated.session, .claimed = claimed };
            }

            const key = try self.alloc.dupe(u8, lookup_id);
            self.opening_ids.putNoClobber(self.alloc, key, {}) catch |err| {
                self.alloc.free(key);
                return err;
            };
            self.inflight += 1;
            locked = false;
            self.mutex.unlock(io_mod.getIo());

            var bound_options = options;
            bound_options.session_id = lookup_id;
            bound_options.blobs = &self.blobs;
            if (comptime @import("builtin").is_test) if (self.open_unlocked_hook) |hook| hook.run(hook.ctx, .load, key);
            const load_result = session_host.SessionHost.load(self.alloc, self.cfg, bound_options);

            self.mutex.lockUncancelable(io_mod.getIo());
            locked = true;

            const session = load_result catch |err| {
                _ = self.opening_ids.remove(key);
                self.alloc.free(key);
                self.inflight -= 1;
                self.admission_cond.broadcast(io_mod.getIo());
                return err;
            };
            if (self.stopped) {
                locked = false;
                self.mutex.unlock(io_mod.getIo());
                session.deinit();
                self.alloc.destroy(session);
                self.mutex.lockUncancelable(io_mod.getIo());
                locked = true;
                _ = self.opening_ids.remove(key);
                self.alloc.free(key);
                self.inflight -= 1;
                self.admission_cond.broadcast(io_mod.getIo());
                return error.HostStopped;
            }
            if (self.sessions.getKey(session.id())) |canonical_key| {
                locked = false;
                self.mutex.unlock(io_mod.getIo());
                session.deinit();
                self.alloc.destroy(session);
                self.mutex.lockUncancelable(io_mod.getIo());
                locked = true;
                _ = self.opening_ids.remove(key);
                self.alloc.free(key);
                self.inflight -= 1;
                self.admission_cond.broadcast(io_mod.getIo());
                lookup_id = canonical_key;
                continue;
            }
            self.insert(session, options.workspace_root) catch |err| {
                locked = false;
                self.mutex.unlock(io_mod.getIo());
                session.deinit();
                self.alloc.destroy(session);
                self.mutex.lockUncancelable(io_mod.getIo());
                locked = true;
                _ = self.opening_ids.remove(key);
                self.alloc.free(key);
                self.inflight -= 1;
                self.admission_cond.broadcast(io_mod.getIo());
                return err;
            };
            if (acp_claim) |connection_id| {
                self.sessions.getPtr(session.id()).?.acp_connection_id = connection_id;
            }
            _ = self.opening_ids.remove(key);
            self.alloc.free(key);
            self.inflight -= 1;
            self.admission_cond.broadcast(io_mod.getIo());
            return .{ .session = session, .claimed = acp_claim != null };
        }
    }

    pub fn get(self: *Registry, session_id: []const u8) ?*session_host.SessionHost {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.stopped) return null;
        const entry = self.sessions.get(session_id) orelse return null;
        return if (!entry.closing and !entry.opening and entry.session.state() != null) entry.session else null;
    }

    pub fn attach(self: *Registry, session_id: []const u8, connection: session_host.Connection) !*session_host.SessionHost {
        self.mutex.lockUncancelable(io_mod.getIo());
        var locked = true;
        defer if (locked) self.mutex.unlock(io_mod.getIo());
        while (true) {
            if (self.stopped) return error.HostStopped;
            const entry = self.sessions.getPtr(session_id) orelse return error.SessionNotFound;
            if (entry.removed) return error.SessionNotFound;
            if (entry.closing and !entry.parking) return error.SessionBusy;
            if (entry.opening or entry.parking) {
                self.admission_cond.waitUncancelable(io_mod.getIo(), &self.mutex);
                continue;
            }
            if (entry.session.state() == null) {
                const session_key = self.sessions.getKey(session_id).?;
                const workspace_root = entry.workspace_root;
                const session = entry.session;
                entry.opening = true;
                self.inflight += 1;
                locked = false;
                self.mutex.unlock(io_mod.getIo());

                if (comptime @import("builtin").is_test) if (self.open_unlocked_hook) |hook| hook.run(hook.ctx, .reopen, session_key);
                const reopen_result = session.reopen(.{ .session_id = session_key, .workspace_root = workspace_root });

                self.mutex.lockUncancelable(io_mod.getIo());
                locked = true;
                const reopened_entry = self.sessions.getPtr(session_key).?;
                reopened_entry.opening = false;
                if (reopen_result) |_| reopened_entry.parked_order = 0 else |_| {}
                self.inflight -= 1;
                self.admission_cond.broadcast(io_mod.getIo());

                try reopen_result;
                continue;
            }
            try entry.session.attach(connection);
            try self.active_by_connection.put(self.alloc, connection.id, self.sessions.getKey(session_id).?);
            return entry.session;
        }
    }

    pub fn detach(self: *Registry, session_id: []const u8, connection_id: u64) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.sessions.getPtr(session_id)) |entry| {
            if (!entry.opening) _ = entry.session.detach(connection_id);
        }
        if (self.active_by_connection.get(connection_id)) |active| {
            if (std.mem.eql(u8, active, session_id)) _ = self.active_by_connection.remove(connection_id);
        }
    }

    pub fn disconnected(self: *Registry, connection: *host_mod.Connection) void {
        self.disconnect(connection, .connection_lost);
    }

    pub fn eof(self: *Registry, connection: *host_mod.Connection) void {
        self.disconnect(connection, .eof);
    }

    fn disconnect(self: *Registry, connection: *host_mod.Connection, reason: RootStopReason) void {
        const connection_id = connection.id;
        defer self.blobs.closeConnection(connection_id) catch |err| {
            @import("../telemetry/telemetry.zig").log(.err, "host", .{}, "upload lease release failed err={s}", .{@errorName(err)});
        };
        const plain_acp = connection.info.kind == .acp and !connection.info.reirin;
        self.mutex.lockUncancelable(io_mod.getIo());
        var blob_sessions = self.sessions.valueIterator();
        while (blob_sessions.next()) |entry| {
            if (entry.opening) continue;
            entry.session.mutex.lockUncancelable(io_mod.getIo());
            const memory_blobs = entry.session.memoryBlobStore();
            entry.session.mutex.unlock(io_mod.getIo());
            if (memory_blobs) |blobs| blobs.closeConnection(connection_id) catch |err| {
                @import("../telemetry/telemetry.zig").log(.err, "host", .{}, "memory upload lease release failed err={s}", .{@errorName(err)});
            };
        }
        _ = self.active_by_connection.remove(connection_id);
        if (self.connection_configs.fetchRemove(connection_id)) |removed| {
            var config = removed.value;
            config.deinit(self.alloc);
        }
        if (self.stopped) {
            var iterator = self.sessions.valueIterator();
            while (iterator.next()) |entry| {
                if (!entry.opening) _ = entry.session.detach(connection_id);
                if (entry.acp_connection_id == connection_id) entry.acp_connection_id = null;
            }
            self.mutex.unlock(io_mod.getIo());
            return;
        }
        self.inflight += 1;
        self.mutex.unlock(io_mod.getIo());
        defer {
            self.mutex.lockUncancelable(io_mod.getIo());
            self.inflight -= 1;
            self.admission_cond.broadcast(io_mod.getIo());
            self.mutex.unlock(io_mod.getIo());
        }
        // Restart the iterator after each unlocked cleanup: another connection
        // may grow the registry while this connection's worker is being joined.
        while (true) {
            self.mutex.lockUncancelable(io_mod.getIo());
            var iterator = self.sessions.iterator();
            const session_id: ?[]const u8 = while (iterator.next()) |entry| {
                if (entry.value_ptr.opening) continue;
                const session = entry.value_ptr.session;
                session.mutex.lockUncancelable(io_mod.getIo());
                const attached = session.connections.contains(connection_id);
                session.mutex.unlock(io_mod.getIo());
                if (attached or entry.value_ptr.acp_connection_id == connection_id) break entry.key_ptr.*;
            } else null;
            const detached_session = if (session_id) |id| self.sessions.get(id).?.session else null;
            self.mutex.unlock(io_mod.getIo());
            const detached_id = session_id orelse break;
            @import("admission.zig").releaseConnection(detached_session.?, connection_id);
            if (plain_acp) {
                self.closeAcpConnection(detached_id, connection_id, reason, null) catch |err| {
                    @import("../telemetry/telemetry.zig").log(.err, "host", .{}, "ACP disconnect cleanup failed err={s}", .{@errorName(err)});
                };
            } else self.detach(detached_id, connection_id);
        }
    }

    const CloseHandoff = struct {
        alloc: Allocator,
        // Keep handoff persistence errors distinct from close failures on the wire.
        result: anyerror!?[]u8 = null,
    };

    fn closeAcp(self: *Registry, session_id: []const u8, connection_id: u64, handoff: ?*CloseHandoff) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        const entry = self.sessions.get(session_id) orelse {
            self.mutex.unlock(io_mod.getIo());
            return error.SessionNotFound;
        };
        if (entry.opening) {
            self.mutex.unlock(io_mod.getIo());
            return error.SessionNotFound;
        }
        entry.session.mutex.lockUncancelable(io_mod.getIo());
        const attached = entry.session.connections.contains(connection_id);
        entry.session.mutex.unlock(io_mod.getIo());
        if (!attached and entry.acp_connection_id != connection_id) {
            self.mutex.unlock(io_mod.getIo());
            return error.SessionNotFound;
        }
        self.mutex.unlock(io_mod.getIo());
        try self.closeAcpConnection(session_id, connection_id, .cancel, handoff);
    }

    fn closeAcpConnection(self: *Registry, requested_id: []const u8, connection_id: u64, reason: RootStopReason, handoff: ?*CloseHandoff) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        const session_id = self.sessions.getKey(requested_id) orelse {
            self.mutex.unlock(io_mod.getIo());
            return error.SessionNotFound;
        };
        // Serialize concurrent closes and reserve admission before touching the
        // runtime. Condition waits release the registry mutex while another
        // close joins workers and performs retryable writer release.
        while (blk: {
            const current = self.sessions.get(session_id).?;
            break :blk current.closing or current.opening;
        }) self.admission_cond.waitUncancelable(io_mod.getIo(), &self.mutex);
        const entry = self.sessions.getPtr(session_id).?;
        entry.closing = true;
        // Closing admits no new pins; reads pinned before it finish before
        // this close can park the session and free what they borrow.
        while (self.sessions.get(session_id).?.pins != 0) self.admission_cond.waitUncancelable(io_mod.getIo(), &self.mutex);
        const session = entry.session;
        self.mutex.unlock(io_mod.getIo());
        defer {
            self.mutex.lockUncancelable(io_mod.getIo());
            self.sessions.getPtr(session_id).?.closing = false;
            self.admission_cond.broadcast(io_mod.getIo());
            self.mutex.unlock(io_mod.getIo());
        }
        // Ordered EOF and explicit close still have a live output transport.
        // Their final prompt response must be published before detachment.
        const flush_pending = reason != .connection_lost;
        if (!flush_pending) self.detach(session_id, connection_id);
        const finalization_failure: ?anyerror = failure: {
            session.cancelConnectionPrompt(connection_id, reason) catch |err| break :failure err;
            break :failure null;
        };
        if (flush_pending) self.detach(session_id, connection_id);
        self.mutex.lockUncancelable(io_mod.getIo());
        const claimed = self.sessions.getPtr(session_id).?;
        if (claimed.acp_connection_id == connection_id) claimed.acp_connection_id = null;
        self.mutex.unlock(io_mod.getIo());
        var persistence_failed = finalization_failure != null;
        if (!persistence_failed) {
            if (handoff) |receipt| {
                // A streaming first turn can still look pristine until its
                // cancellation commits. Get the receipt before parking the writer.
                receipt.result = session.resumeHandoff(receipt.alloc);
                if (receipt.result) |_| {
                    // As with TUI process exit, let remote MCP sessions expire
                    // rather than sending DELETE when this close parks the writer.
                    const live = session.liveness();
                    if (live.attached == 0 and live.background == 0 and live.interactions == 0) if (session.state()) |active| if (active.mcp) |mcp| mcp.prepareForProcessExit();
                } else |_| {
                    persistence_failed = true;
                }
            }
        }
        // Client-started MCP sign-in, reloads and prompts end with the last
        // client, as with main's process exit; they never retain the session.
        if (session.state() != null and session.liveness().attached == 0) @import("command_extensions.zig").releaseClientJobs(session);
        if (comptime !host_target.is_wasm) {
            // The last client's close ends session command services, as
            // main's process exit did; parking stops and joins them.
            if (session.state() != null and !session.liveness().retainsSession()) {
                if (persistence_failed) {
                    session.parkAfterFinalizationFailure() catch |err| {
                        @import("../telemetry/telemetry.zig").log(.err, "host", .{}, "failed session retirement failed err={s}", .{@errorName(err)});
                    };
                } else try session.park();
                if (session.state() == null) {
                    self.mutex.lockUncancelable(io_mod.getIo());
                    if (self.sessions.getPtr(session_id)) |parked_entry| {
                        parked_entry.parked_order = self.next_parked_order;
                        self.next_parked_order +|= 1;
                    }
                    self.mutex.unlock(io_mod.getIo());
                }
            }
        }
        if (finalization_failure) |err| return err;
    }

    pub fn keepAlive(self: *Registry) host_mod.KeepAlive {
        self.pollSessions();
        self.parkIdleAt(io_mod.milliTimestamp()) catch {};
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.stopped) return .{};
        var result: host_mod.KeepAlive = .{};
        var iterator = self.sessions.valueIterator();
        while (iterator.next()) |entry| {
            if (entry.closing or entry.opening or entry.session.state() == null) continue;
            result.sessions_open += 1;
            const live = entry.session.liveness();
            result.attached_sessions += @intFromBool(live.attached != 0);
            result.running_turns += live.turns;
            result.background_roots += live.background;
            result.pending_interactions += live.interactions;
            result.retained_work = result.retained_work or live.retained_work or live.services;
        }
        return result;
    }

    pub fn parkIdle(self: *Registry, now_ms: i64) !void {
        self.pollSessions();
        try self.parkIdleAt(now_ms);
    }

    fn parkIdleAt(self: *Registry, now_ms: i64) !void {
        if (comptime host_target.is_wasm) return;
        const Candidate = struct { key: []const u8, session: *session_host.SessionHost };
        const HotIdle = struct { key: []const u8, session: *session_host.SessionHost, idle_since_ms: i64 };
        var candidates: std.ArrayList(Candidate) = .empty;
        defer candidates.deinit(self.alloc);
        var hot_idle: std.ArrayList(HotIdle) = .empty;
        defer hot_idle.deinit(self.alloc);
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            if (self.stopped) return;
            var iterator = self.sessions.iterator();
            while (iterator.next()) |item| {
                const entry = item.value_ptr;
                const session = entry.session;
                if (entry.closing or entry.opening or entry.pins != 0) continue;
                if (session.state() == null) continue;
                const live = session.liveness();
                if (live.active()) {
                    session.idle_since_ms = null;
                    continue;
                }
                if (session.idle_since_ms == null) session.idle_since_ms = now_ms;
                if (shouldPark(live, session.idle_since_ms, now_ms)) {
                    candidates.append(self.alloc, .{ .key = item.key_ptr.*, .session = session }) catch |err| {
                        for (candidates.items) |reserved| {
                            const reserved_entry = self.sessions.getPtr(reserved.key).?;
                            reserved_entry.closing = false;
                            reserved_entry.parking = false;
                        }
                        self.admission_cond.broadcast(io_mod.getIo());
                        return err;
                    };
                    entry.closing = true;
                    entry.parking = true;
                } else {
                    hot_idle.append(self.alloc, .{
                        .key = item.key_ptr.*,
                        .session = session,
                        .idle_since_ms = session.idle_since_ms.?,
                    }) catch |err| {
                        for (candidates.items) |reserved| {
                            const reserved_entry = self.sessions.getPtr(reserved.key).?;
                            reserved_entry.closing = false;
                            reserved_entry.parking = false;
                        }
                        self.admission_cond.broadcast(io_mod.getIo());
                        return err;
                    };
                }
            }
            if (hot_idle.items.len > self.max_hot_detached_sessions) {
                std.mem.sort(HotIdle, hot_idle.items, {}, struct {
                    fn lessThan(_: void, a: HotIdle, b: HotIdle) bool {
                        if (a.idle_since_ms != b.idle_since_ms) return a.idle_since_ms < b.idle_since_ms;
                        return std.mem.order(u8, a.key, b.key) == .lt;
                    }
                }.lessThan);
                const excess = hot_idle.items.len - self.max_hot_detached_sessions;
                for (hot_idle.items[0..excess]) |idle| {
                    candidates.append(self.alloc, .{ .key = idle.key, .session = idle.session }) catch |err| {
                        for (candidates.items) |reserved| {
                            const reserved_entry = self.sessions.getPtr(reserved.key).?;
                            reserved_entry.closing = false;
                            reserved_entry.parking = false;
                        }
                        self.admission_cond.broadcast(io_mod.getIo());
                        return err;
                    };
                    const idle_entry = self.sessions.getPtr(idle.key).?;
                    idle_entry.closing = true;
                    idle_entry.parking = true;
                }
            }
            if (candidates.items.len != 0) self.inflight += 1;
        }
        var parked_any = false;
        if (candidates.items.len != 0) {
            var parked_count: usize = 0;
            defer {
                self.mutex.lockUncancelable(io_mod.getIo());
                for (candidates.items[parked_count..]) |candidate| {
                    const candidate_entry = self.sessions.getPtr(candidate.key).?;
                    candidate_entry.closing = false;
                    candidate_entry.parking = false;
                }
                self.inflight -= 1;
                self.admission_cond.broadcast(io_mod.getIo());
                self.mutex.unlock(io_mod.getIo());
            }
            for (candidates.items) |candidate| {
                if (comptime @import("builtin").is_test) if (self.open_unlocked_hook) |hook| hook.run(hook.ctx, .park, candidate.key);
                const result = candidate.session.park();
                self.mutex.lockUncancelable(io_mod.getIo());
                const candidate_entry = self.sessions.getPtr(candidate.key).?;
                candidate_entry.closing = false;
                candidate_entry.parking = false;
                if (candidate.session.state() == null) {
                    candidate_entry.parked_order = self.next_parked_order;
                    self.next_parked_order +|= 1;
                    parked_any = true;
                }
                self.admission_cond.broadcast(io_mod.getIo());
                self.mutex.unlock(io_mod.getIo());
                parked_count += 1;
                try result;
            }
        }
        const evicted_count = self.evictInactiveSessionsCount();
        if (parked_any and evicted_count == 0) trimProcessHeap();
    }

    fn clearActiveConnectionsForKeyLocked(self: *Registry, session_id: []const u8) void {
        var to_remove: std.ArrayList(u64) = .empty;
        defer to_remove.deinit(self.alloc);
        var connections = self.active_by_connection.iterator();
        while (connections.next()) |item| {
            if (std.mem.eql(u8, item.value_ptr.*, session_id)) {
                to_remove.append(self.alloc, item.key_ptr.*) catch {};
            }
        }
        for (to_remove.items) |conn_id| _ = self.active_by_connection.remove(conn_id);
    }

    /// Destroys removed entries and excess oldest parked entries once no
    /// inflight registry operations hold borrowed `*SessionHost` pointers.
    pub fn evictInactiveSessions(self: *Registry) void {
        _ = self.evictInactiveSessionsCount();
    }

    fn evictInactiveSessionsCount(self: *Registry) usize {
        const Evicted = struct {
            key: []const u8,
            workspace_root: []u8,
            session: *session_host.SessionHost,
        };
        const ParkedCandidate = struct {
            key: []const u8,
            order: u64,
        };
        var evicted: std.ArrayList(Evicted) = .empty;
        defer evicted.deinit(self.alloc);
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            if (self.stopped or self.inflight != 0) return 0;

            var remove_keys: std.ArrayList([]const u8) = .empty;
            defer remove_keys.deinit(self.alloc);
            var parked: std.ArrayList(ParkedCandidate) = .empty;
            defer parked.deinit(self.alloc);

            var iterator = self.sessions.iterator();
            while (iterator.next()) |item| {
                const entry = item.value_ptr;
                if (entry.closing or entry.opening or entry.pins != 0) continue;
                if (entry.removed) {
                    remove_keys.append(self.alloc, item.key_ptr.*) catch break;
                } else if (entry.acp_connection_id == null and entry.session.state() == null) {
                    parked.append(self.alloc, .{ .key = item.key_ptr.*, .order = entry.parked_order }) catch break;
                }
            }

            if (parked.items.len > self.max_parked_sessions) {
                std.mem.sort(ParkedCandidate, parked.items, {}, struct {
                    fn lessThan(_: void, a: ParkedCandidate, b: ParkedCandidate) bool {
                        return a.order < b.order;
                    }
                }.lessThan);
                const excess = parked.items.len - self.max_parked_sessions;
                for (parked.items[0..excess]) |candidate| {
                    remove_keys.append(self.alloc, candidate.key) catch break;
                }
            }

            if (remove_keys.items.len == 0) return 0;
            evicted.ensureTotalCapacity(self.alloc, remove_keys.items.len) catch return 0;
            for (remove_keys.items) |key| {
                self.clearActiveConnectionsForKeyLocked(key);
                if (self.sessions.fetchRemove(key)) |removed| {
                    evicted.appendAssumeCapacity(.{
                        .key = removed.key,
                        .workspace_root = removed.value.workspace_root,
                        .session = removed.value.session,
                    });
                }
            }
            if (evicted.items.len == 0) return 0;
            self.inflight += 1;
        }
        {
            defer {
                self.mutex.lockUncancelable(io_mod.getIo());
                self.inflight -= 1;
                self.admission_cond.broadcast(io_mod.getIo());
                self.mutex.unlock(io_mod.getIo());
            }
            for (evicted.items) |item| {
                item.session.deinit();
                self.alloc.destroy(item.session);
                self.alloc.free(item.workspace_root);
                self.alloc.free(item.key);
            }
        }
        trimProcessHeap();
        return evicted.items.len;
    }

    /// Re-encode the current status for live attachments even if otherwise idle.
    pub fn republishStatus(self: *Registry) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.stopped) return;
        var iterator = self.sessions.valueIterator();
        while (iterator.next()) |entry| {
            if (entry.closing or entry.opening or entry.removed) continue;
            entry.session.publishStatus() catch |err| {
                telemetry.log(.warn, "host", .{}, "status republish failed err={s}", .{@errorName(err)});
            };
        }
    }

    pub fn pollSessions(self: *Registry) void {
        const Pinned = struct { key: []const u8, session: *session_host.SessionHost };
        var sessions: std.ArrayList(Pinned) = .empty;
        defer sessions.deinit(self.alloc);
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.stopped) {
            self.mutex.unlock(io_mod.getIo());
            return;
        }
        var iterator = self.sessions.iterator();
        while (iterator.next()) |entry| {
            if (entry.value_ptr.closing or entry.value_ptr.opening or entry.value_ptr.session.state() == null) continue;
            sessions.append(self.alloc, .{ .key = entry.key_ptr.*, .session = entry.value_ptr.session }) catch break;
            entry.value_ptr.pins += 1;
        }
        self.inflight += 1;
        self.mutex.unlock(io_mod.getIo());
        // Each session stays pinned until its own poll returns, so a close on
        // another thread waits instead of parking under this poll.
        var polled: usize = 0;
        defer {
            self.mutex.lockUncancelable(io_mod.getIo());
            for (sessions.items[polled..]) |pinned| self.sessions.getPtr(pinned.key).?.pins -= 1;
            self.inflight -= 1;
            self.admission_cond.broadcast(io_mod.getIo());
            self.mutex.unlock(io_mod.getIo());
        }
        self.blobs.maintenance() catch |err| {
            @import("../telemetry/telemetry.zig").log(.err, "host", .{}, "upload lease maintenance failed err={s}", .{@errorName(err)});
        };
        for (sessions.items) |pinned| {
            const session = pinned.session;
            session.mutex.lockUncancelable(io_mod.getIo());
            const memory_blobs = session.memoryBlobStore();
            session.mutex.unlock(io_mod.getIo());
            if (memory_blobs) |blobs| blobs.maintenance() catch |err| {
                @import("../telemetry/telemetry.zig").log(.err, "host", .{}, "memory upload lease maintenance failed err={s}", .{@errorName(err)});
            };
        }
        for (sessions.items) |pinned| {
            const session = pinned.session;
            session.poll() catch |err| {
                if (session.state() != null) session.publish(.{ .type = "notice", .level = "error", .text = @errorName(err) }) catch {};
            };
            if (comptime @import("builtin").is_test) if (self.poll_pinned_hook) |hook| hook.run(hook.ctx, session);
            self.unpin(pinned.key);
            polled += 1;
        }
    }

    /// Pins a live session for an unlocked read; null when closing or parked.
    /// Pass the returned registry-owned key to `unpin`.
    fn pin(self: *Registry, session_id: []const u8) ?struct { key: []const u8, session: *session_host.SessionHost } {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.stopped) return null;
        const entry = self.sessions.getEntry(session_id) orelse return null;
        if (entry.value_ptr.closing or entry.value_ptr.opening or entry.value_ptr.removed or entry.value_ptr.session.state() == null) return null;
        entry.value_ptr.pins += 1;
        return .{ .key = entry.key_ptr.*, .session = entry.value_ptr.session };
    }

    fn unpin(self: *Registry, key: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.sessions.getPtr(key).?.pins -= 1;
        self.admission_cond.broadcast(io_mod.getIo());
    }

    pub fn shutdown(self: *Registry) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.stopped) {
            self.mutex.unlock(io_mod.getIo());
            return;
        }
        self.stopped = true;
        self.admission_cond.broadcast(io_mod.getIo());
        while (self.inflight != 0) self.admission_cond.waitUncancelable(io_mod.getIo(), &self.mutex);
        // No admitted operation can mutate this map after stopped is published.
        var iterator = self.sessions.valueIterator();
        self.mutex.unlock(io_mod.getIo());
        while (iterator.next()) |entry| {
            entry.session.shutdown() catch |err| @import("../telemetry/telemetry.zig").log(.err, "host", .{}, "session shutdown failed err={s}", .{@errorName(err)});
        }
    }

    pub fn message(self: *Registry, connection: *host_mod.Connection, line: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.stopped) {
            self.mutex.unlock(io_mod.getIo());
            return;
        }
        self.inflight += 1;
        self.mutex.unlock(io_mod.getIo());
        defer {
            self.mutex.lockUncancelable(io_mod.getIo());
            self.inflight -= 1;
            self.admission_cond.broadcast(io_mod.getIo());
            self.mutex.unlock(io_mod.getIo());
        }
        var message_value = jsonrpc.parseMessage(self.alloc, line) catch |err| {
            self.sendError(connection, null, err, null) catch {};
            return;
        };
        defer jsonrpc.freeMessage(self.alloc, &message_value);
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const alloc = arena.allocator();
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, message_value.params_raw orelse "{}", .{}) catch {
            self.sendError(connection, message_value.id, error.InvalidParams, null) catch {};
            return;
        };
        defer parsed.deinit();
        self.route(alloc, connection, &message_value, parsed.value) catch |err| {
            if (message_value.id != null and !message_value.isResponse()) self.sendError(connection, message_value.id, err, null) catch {};
        };
    }

    /// Responses and request cancellation follow their origin even after a
    /// connection selects another session. Outbound ids are registry-wide.
    fn correlatedSession(self: *Registry, connection_id: u64, msg: *const jsonrpc.Message, params: std.json.Value) ?*session_host.SessionHost {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const request_id: jsonrpc.RequestId = if (msg.isResponse()) msg.id orelse return null else blk: {
            const value = field(params, "requestId") orelse return null;
            break :blk switch (value) {
                .integer => |id| .{ .integer = id },
                .string => |id| .{ .string = id },
                .null => .null,
                else => return null,
            };
        };
        var iterator = self.sessions.valueIterator();
        while (iterator.next()) |entry| {
            if (entry.removed or entry.opening) continue;
            const session = entry.session;
            if (!msg.isResponse()) {
                if (session.ownsAcpRequest(connection_id, request_id)) return session;
                continue;
            }
            if (request_id != .integer or request_id.integer <= 0) return null;
            session.runtime.outbound_mutex.lockUncancelable(io_mod.getIo());
            const pending = session.runtime.pending_outbound.get(@intCast(request_id.integer));
            const owner = if (pending) |value| if (value.target) |target| @as(?u64, target.connection_id) else null else null;
            session.runtime.outbound_mutex.unlock(io_mod.getIo());
            if (owner == connection_id) return session;
        }
        return null;
    }

    fn routeAcpSession(self: *Registry, alloc: Allocator, connection: *host_mod.Connection, msg: *jsonrpc.Message, params: std.json.Value) !void {
        if (msg.id == null) return;
        var writer = jsonrpc.Writer.initCallback(connection, sendLine);
        if (std.mem.eql(u8, msg.method, "session/list") or std.mem.eql(u8, msg.method, "session/remove")) {
            const environment = try self.connectionEnvironment(alloc, connection);
            var binding = environment.bind();
            defer binding.deinit();
            if (comptime host_target.is_wasm) {
                if (std.mem.eql(u8, msg.method, "session/remove")) {
                    if (optionalString(params, "sessionId")) |id| if (self.get(id)) |session| {
                        const live = session.liveness();
                        if (live.turns != 0 or live.background != 0 or live.interactions != 0) return writer.writeError(alloc, msg.id, .{ .code = jsonrpc.ErrorCode.internal_error, .message = "Session is busy" });
                    };
                }
            }
            var output = std.Io.Writer.Allocating.init(alloc);
            defer output.deinit();
            const Sink = struct {
                fn write(raw: ?*anyopaque, bytes: []const u8) !void {
                    const target: *std.Io.Writer = @ptrCast(@alignCast(raw.?));
                    try target.writeAll(bytes);
                }
            };
            var runtime = acp.runtimeState(alloc, self.cfg, jsonrpc.Writer.initCallback(&output.writer, Sink.write));
            defer runtime.deinit();
            runtime.initialized = true;
            runtime.locale = connectionLocale(connection);
            runtime.workspace_root = try alloc.dupe(u8, self.cfg.workspace_root_override orelse environment.map().get("PWD") orelse self.cfg.home_override orelse "/");
            try acp_adapter.dispatchMessage(&runtime, msg);
            if (comptime host_target.is_wasm) {
                if (std.mem.eql(u8, msg.method, "session/remove") and !try acpOutputHasError(alloc, output.written())) {
                    if (optionalString(params, "sessionId")) |id| {
                        if (self.get(id)) |session| {
                            {
                                session.dispatch_mutex.lockUncancelable(io_mod.getIo());
                                defer session.dispatch_mutex.unlock(io_mod.getIo());
                                self.mutex.lockUncancelable(io_mod.getIo());
                                if (self.sessions.getPtr(id)) |entry| {
                                    entry.removed = true;
                                    entry.closing = true;
                                    entry.acp_connection_id = null;
                                }
                                self.mutex.unlock(io_mod.getIo());
                            }
                            try self.finishSessionRemoval(session, id);
                        } else try self.blobs.releaseSession(id);
                    }
                }
            }
            return relayAcpOutput(connection, output.written());
        }
        if (msg.params_raw == null) return writer.writeError(alloc, msg.id, .{ .code = jsonrpc.ErrorCode.invalid_params, .message = "Missing params" });
        if (params != .object) return writer.writeError(alloc, msg.id, .{ .code = jsonrpc.ErrorCode.invalid_params, .message = "Invalid params" });
        const creating = std.mem.eql(u8, msg.method, "session/new");
        const session_id = if (creating) null else optionalString(params, "sessionId") orelse
            return writer.writeError(alloc, msg.id, .{ .code = jsonrpc.ErrorCode.invalid_params, .message = "Missing sessionId" });
        const environment = try self.connectionEnvironment(alloc, connection);
        const workspace = if (field(params, "cwd")) |cwd| workspace: {
            if (cwd != .string) return writer.writeError(alloc, msg.id, .{ .code = jsonrpc.ErrorCode.invalid_params, .message = "Invalid params" });
            break :workspace cwd.string;
        } else environment.map().get("PWD") orelse self.cfg.workspace_root_override orelse self.cfg.home_override orelse "/";
        var options = self.openOptions(alloc, connection, params, workspace) catch |err| return sendAcpOpenError(alloc, connection, msg.id, err, "");
        defer if (options.startup_snapshot) |snapshot| snapshot.deinit(alloc);
        var output = std.Io.Writer.Allocating.init(alloc);
        defer output.deinit();
        var config_diagnostic: ?config_runtime.ConfigDiagnostic = null;
        defer if (config_diagnostic) |*diagnostic| diagnostic.deinit(self.alloc);
        options.config_diagnostic = &config_diagnostic;
        options.acp_params = msg.params_raw;
        options.acp_request_id = msg.id;
        options.acp_output = &output.writer;
        options.acp_resume = std.mem.eql(u8, msg.method, "session/resume");
        options.acp_client = .{ .connection_id = connection.id, .capabilities = connection.client_capabilities };
        if (connection.info.kind == .acp and !connection.info.reirin) {
            if (self.sessionFor(connection.id, null)) |previous| {
                if (creating or !std.mem.eql(u8, previous.id(), session_id.?)) {
                    previous.dispatch_mutex.lockUncancelable(io_mod.getIo());
                    defer previous.dispatch_mutex.unlock(io_mod.getIo());
                    var binding = previous.environment.bind();
                    defer binding.deinit();
                    try acp_sessions.retireReducedActiveMcpForRequest(&previous.runtime, msg.params_raw, workspace);
                }
            }
        }
        const admission = if (creating)
            self.openAcp(connection, .{ .create = options }) catch |err| return sendAcpOpenError(alloc, connection, msg.id, err, output.written())
        else
            self.openAcp(connection, .{ .load = .{
                .session_id = session_id.?,
                .workspace_root = workspace,
                .model = options.model,
                .permission_mode = options.permission_mode,
                .environment = options.environment,
                .initialize_params = options.initialize_params,
                .startup_snapshot = options.startup_snapshot,
                .acp_params = options.acp_params,
                .acp_request_id = options.acp_request_id,
                .acp_output = options.acp_output,
                .acp_resume = options.acp_resume,
                .acp_client = options.acp_client,
                .launch = options.launch,
                .log_file = options.log_file,
                .context_limit_overrides = options.context_limit_overrides,
                .additional_directories = options.additional_directories,
                .saved_directories_suppressed = options.saved_directories_suppressed,
                .config_diagnostic = &config_diagnostic,
            } }) catch |err| return sendAcpOpenError(alloc, connection, msg.id, err, output.written());
        const session = admission.session;
        const target_id = session.id();
        var claimed = admission.claimed;
        errdefer if (claimed) self.rollbackAcpAdmission(target_id, connection.id);
        const client = sessionConnection(connection);
        if (output.written().len == 0) {
            const Sink = struct {
                fn write(raw: ?*anyopaque, bytes: []const u8) !void {
                    const target: *std.Io.Writer = @ptrCast(@alignCast(raw.?));
                    try target.writeAll(bytes);
                }
            };
            var restore_writer = jsonrpc.Writer.initCallback(&output.writer, Sink.write);
            if (!try session.restoreAcpFor(&client, msg, &restore_writer)) {
                if (claimed) {
                    claimed = false;
                    self.rollbackAcpAdmission(target_id, connection.id);
                }
                return relayAcpOutput(connection, output.written());
            }
        }
        if (connection.info.kind == .acp and !connection.info.reirin) try self.switchAcp(connection.id, target_id);
        _ = try self.attach(target_id, client);
        try relayAcpOutput(connection, output.written());
        self.sessionChanged(session);
    }

    fn sendAcpOpenError(alloc: Allocator, connection: *host_mod.Connection, request_id: ?jsonrpc.RequestId, err: anyerror, output: []const u8) !void {
        if (try acpOutputHasError(alloc, output)) return relayAcpOutput(connection, output);
        var writer = jsonrpc.Writer.initCallback(connection, sendLine);
        if (std.mem.eql(u8, errorCode(err), "session_unreadable")) {
            const runtime_messages = @import("../i18n/messages/app_runtime.zig");
            const text = std.mem.trimEnd(u8, runtime_messages.text(connectionLocale(connection), .invalid_session_format), "\n");
            return writer.writeError(alloc, request_id, .{ .code = jsonrpc.ErrorCode.internal_error, .message = text, .data_json = "{\"code\":\"session_unreadable\"}" });
        }
        const auth_notice = @import("../auth/auth_runtime.zig").preparationFailureNotice(err);
        return writer.writeError(alloc, request_id, .{
            .code = if (err == error.InvalidParams or err == error.InvalidEnvironment or err == error.InvalidProfileConfiguration or err == error.SessionNotFound or err == error.InvalidSessionId)
                jsonrpc.ErrorCode.invalid_params
            else if (auth_notice != null)
                jsonrpc.ErrorCode.invalid_request
            else
                jsonrpc.ErrorCode.internal_error,
            .message = if (err == error.AcpSessionBusy or err == error.SessionBusy or err == error.LockBusy)
                "Session is busy"
            else if (err == error.SessionNotFound)
                "Session not found"
            else if (err == error.InvalidSessionId)
                "Invalid session ID"
            else if (err == error.InvalidParams or err == error.InvalidEnvironment)
                "Invalid params"
            else if (err == error.InvalidProfileConfiguration)
                "Invalid profile configuration"
            else
                auth_notice orelse @errorName(err),
        });
    }

    fn acpOutputHasError(alloc: Allocator, output: []const u8) !bool {
        var lines = std.mem.splitScalar(u8, output, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            var response_message = try jsonrpc.parseMessage(alloc, line);
            defer jsonrpc.freeMessage(alloc, &response_message);
            if (response_message.error_raw != null) return true;
        }
        return false;
    }

    fn relayAcpOutput(connection: *host_mod.Connection, output: []const u8) !void {
        var lines = std.mem.splitScalar(u8, output, '\n');
        while (lines.next()) |line| {
            if (line.len != 0) try connection.send_fn(connection.ctx, std.mem.trimEnd(u8, line, "\r"));
        }
    }

    fn isAcpSessionMethod(method: []const u8) bool {
        inline for (.{ "session/new", "session/load", "session/resume", "session/list", "session/remove" }) |name| {
            if (std.mem.eql(u8, method, name)) return true;
        }
        return false;
    }

    /// Plain ACP has one active target. Resolve that connection first and let
    /// the canonical adapter validate sessionId, private methods and prompt state.
    fn routePlainAcp(self: *Registry, alloc: Allocator, connection: *host_mod.Connection, msg: *jsonrpc.Message, params: std.json.Value) !void {
        if (msg.id == null and !std.mem.eql(u8, msg.method, "session/cancel")) return;
        if (std.mem.eql(u8, msg.method, "session/new") or std.mem.eql(u8, msg.method, "session/load") or std.mem.eql(u8, msg.method, "session/resume")) {
            return self.routeAcpSession(alloc, connection, msg, params);
        }
        const session = self.sessionFor(connection.id, null);
        if (std.mem.eql(u8, msg.method, "session/close") and msg.id != null) {
            var writer = jsonrpc.Writer.initCallback(connection, sendLine);
            if (msg.params_raw == null) return writer.writeError(alloc, msg.id, .{ .code = jsonrpc.ErrorCode.invalid_params, .message = "Missing params" });
            const requested = optionalString(params, "sessionId") orelse "";
            if (requested.len == 0) return writer.writeError(alloc, msg.id, .{ .code = jsonrpc.ErrorCode.invalid_params, .message = "Missing sessionId" });
            // Any session this connection owns may be closed, not only its
            // active target; unowned and stale targets are not active here.
            self.closeAcp(requested, connection.id, null) catch |err| switch (err) {
                error.SessionNotFound => return writer.writeError(alloc, msg.id, .{ .code = jsonrpc.ErrorCode.invalid_params, .message = "Session is not active" }),
                else => return err,
            };
            return writer.writeResponse(alloc, msg.id, "{}");
        }
        if (session) |active| return active.dispatchFor(connection.id, msg);
        if (isAcpSessionMethod(msg.method)) return self.routeAcpSession(alloc, connection, msg, params);
        // Target-free errors need no provider/session admission. In particular,
        // do not translate canonical ACP errors into localized host errors.
        var state = acp.runtimeState(alloc, self.cfg, jsonrpc.Writer.initCallback(connection, sendLine));
        defer state.deinit();
        state.initialized = true;
        return acp_adapter.dispatchForClient(&state, msg, connection.id, connection.client_capabilities);
    }

    fn route(self: *Registry, alloc: Allocator, connection: *host_mod.Connection, message_value: *jsonrpc.Message, params: std.json.Value) !void {
        const method = message_value.method;
        if (message_value.isResponse() or std.mem.eql(u8, method, "$/cancel_request")) {
            if (self.correlatedSession(connection.id, message_value, params)) |session| try session.dispatchFor(connection.id, message_value);
            return;
        }
        if (connection.info.kind == .acp and !connection.info.reirin and !std.mem.startsWith(u8, method, "_reirin/")) {
            return self.routePlainAcp(alloc, connection, message_value, params);
        }
        const locale = connectionLocale(connection);
        const conn = sessionConnection(connection);
        if (isAcpSessionMethod(method)) return self.routeAcpSession(alloc, connection, message_value, params);
        if (std.mem.eql(u8, method, "_reirin/session/list")) return self.listSessions(alloc, connection, message_value.id, params);
        if (std.mem.eql(u8, method, "_reirin/session/create")) {
            const workspace = try string(params, "workspace_root");
            var options = try self.openOptions(alloc, connection, params, workspace);
            defer if (options.startup_snapshot) |snapshot| snapshot.deinit(alloc);
            var config_diagnostic: ?config_runtime.ConfigDiagnostic = null;
            defer if (config_diagnostic) |*diagnostic| diagnostic.deinit(self.alloc);
            options.config_diagnostic = &config_diagnostic;
            const session = self.create(options) catch |err| {
                return self.sendErrorWithDiagnostic(connection, message_value.id, err, null, config_diagnostic);
            };
            _ = try self.attach(session.id(), conn);
            var out = std.Io.Writer.Allocating.init(alloc);
            defer out.deinit();
            try out.writer.writeAll("{\"session\":");
            try session.summary(&out.writer, connectionLocale(connection));
            try out.writer.writeByte('}');
            try respond(connection, message_value.id, out.written(), alloc);
            self.sessionChanged(session);
            return;
        }
        if (std.mem.eql(u8, method, "_reirin/session/attach")) {
            const selector = optionalString(params, "resume_target");
            if (field(params, "resume_target") != null and selector == null) return error.InvalidParams;
            if (selector != null and (field(params, "session_id") != null or field(params, "since_seq") != null)) return error.InvalidParams;
            const session_id = if (selector) |target|
                try self.resumeTargetId(alloc, target, try string(params, "workspace_root"))
            else
                try string(params, "session_id");
            const workspace = optionalString(params, "workspace_root") orelse try self.workspaceForSession(alloc, session_id);
            if (!std.fs.path.isAbsolute(workspace)) return error.InvalidParams;
            const options = try self.openOptions(alloc, connection, params, workspace);
            defer if (options.startup_snapshot) |snapshot| snapshot.deinit(alloc);
            var config_diagnostic: ?config_runtime.ConfigDiagnostic = null;
            defer if (config_diagnostic) |*diagnostic| diagnostic.deinit(self.alloc);
            // Switching within one client keeps its shell handles live, as
            // main's in-process picker did; a fresh client starts without them.
            const current_executions = self.connectionManagedExecutions(connection.id);
            defer if (current_executions) |shared| shared.release();
            const session = self.load(.{
                .session_id = session_id,
                .workspace_root = workspace,
                .model = options.model,
                .permission_mode = options.permission_mode,
                .environment = options.environment,
                .initialize_params = options.initialize_params,
                .startup_snapshot = options.startup_snapshot,
                .launch = options.launch,
                .log_file = options.log_file,
                .context_limit_overrides = options.context_limit_overrides,
                .additional_directories = options.additional_directories,
                .saved_directories_suppressed = options.saved_directories_suppressed,
                .config_diagnostic = &config_diagnostic,
                .managed_executions = current_executions,
            }) catch |err| {
                return self.sendErrorWithDiagnostic(connection, message_value.id, err, null, config_diagnostic);
            };
            _ = try self.attach(session_id, conn);
            if (conn.presentation == .terminal) session.requestMaintenance();
            if (optionalInteger(params, "since_seq") == null and (selector == null or !std.mem.eql(u8, selector.?, "remembered"))) session.rememberSelection();
            // Sampling for the attaching connection is not a domain mutation.
            const crew = try session.crewGet(alloc, locale, .{});
            defer alloc.free(crew);
            if (optionalInteger(params, "since_seq")) |since| {
                var out = std.Io.Writer.Allocating.init(alloc);
                defer out.deinit();
                try out.writer.writeAll("{\"session_id\":");
                try std.json.Stringify.value(session.id(), .{}, &out.writer);
                try out.writer.print(",\"replay_from\":{d},\"crew\":", .{since + 1});
                try out.writer.writeAll(crew);
                try out.writer.writeByte('}');
                const Acknowledge = struct {
                    connection: *host_mod.Connection,
                    request_id: ?jsonrpc.RequestId,
                    result: []const u8,
                    alloc: Allocator,
                    pub fn send(acknowledge: @This()) !void {
                        return respond(acknowledge.connection, acknowledge.request_id, acknowledge.result, acknowledge.alloc);
                    }
                };
                if (try session.replay(conn, since, Acknowledge{ .connection = connection, .request_id = message_value.id, .result = out.written(), .alloc = alloc })) {
                    session.refreshAppInteractions(connection.id) catch {};
                    return;
                }
            }
            var spool: @import("snapshot_transport.zig").Spool = undefined;
            spool.init(alloc, session.blobs orelse &self.blobs, connection.id, .{ .frame_limit = connection.frame_limit });
            defer spool.deinit();
            const cutoff = try session.writeSnapshot(alloc, locale, .forClient(connection.info.kind), &spool.writer);
            var snapshot = try spool.finish(session.id(), cutoff);
            defer snapshot.deinit();
            const result = try snapshot.attachResult(session.id(), crew);
            defer alloc.free(result);
            try respond(connection, message_value.id, result, alloc);
            snapshot.publish();
            session.refreshAppInteractions(connection.id) catch {};
            return;
        }
        if (std.mem.eql(u8, method, "_reirin/session/detach")) {
            const session_id = try string(params, "session_id");
            const close = if (field(params, "close")) |value| blk: {
                if (value != .bool) return error.InvalidParams;
                break :blk value.bool;
            } else false;
            if (field(params, "resume_handoff")) |handoff| {
                if (handoff != .bool) return error.InvalidParams;
                if (handoff.bool) {
                    const session = self.sessionFor(connection.id, session_id) orelse return error.SessionNotFound;
                    const resume_id = if (close) blk: {
                        var receipt: CloseHandoff = .{ .alloc = alloc };
                        self.closeAcp(session_id, connection.id, &receipt) catch |err| return self.sendCloseError(connection, message_value.id, err);
                        break :blk try receipt.result;
                    } else blk: {
                        defer self.detach(session_id, connection.id);
                        break :blk try session.resumeHandoff(alloc);
                    };
                    var out: std.Io.Writer.Allocating = .init(alloc);
                    defer out.deinit();
                    try std.json.Stringify.value(.{ .resume_session_id = resume_id }, .{}, &out.writer);
                    return respond(connection, message_value.id, out.written(), alloc);
                }
            }
            if (close) self.closeAcp(session_id, connection.id, null) catch |err| return self.sendCloseError(connection, message_value.id, err) else self.detach(session_id, connection.id);
            return respond(connection, message_value.id, "{}", alloc);
        }
        if (std.mem.eql(u8, method, "session/close")) {
            self.closeAcp(try string(params, "sessionId"), connection.id, null) catch |err| return self.sendCloseError(connection, message_value.id, err);
            return respond(connection, message_value.id, "{}", alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/permissions/acknowledge_full_access")) {
            if (message_value.id == null) return;
            if (params != .object) return error.InvalidParams;
            const session = self.sessionFor(connection.id, null);
            const environment = if (session) |value| &value.environment else try self.connectionEnvironment(alloc, connection);
            var binding = environment.bind();
            defer binding.deinit();
            const workspace = if (session) |value| value.runtime.workspace_root else self.cfg.workspace_root_override orelse environment.map().get("PWD") orelse self.cfg.home_override orelse ".";
            const service: settings.Service = .{ .alloc = alloc, .workspace_root = workspace, .home_dir = self.cfg.home_override, .environment = environment.map(), .browser_terminal = self.cfg.browser_terminal };
            const result = try service.acknowledgeFullAccess(locale);
            defer if (result.message) |failure_message| alloc.free(failure_message);
            if (result.acknowledged) try self.publishPermissionConfigs(alloc);
            return responseValue(alloc, connection, message_value.id, result);
        }
        if (std.mem.eql(u8, method, "_reirin/providers/use")) {
            const session = self.sessionFor(connection.id, optionalString(params, "session_id")) orelse return error.SessionNotFound;
            const result = try command_runtime.useProvider(session, alloc, locale, try string(params, "id"));
            defer alloc.free(result);
            return respond(connection, message_value.id, result, alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/services/run")) {
            const service = std.meta.stringToEnum(command_runtime.Service, try string(params, "service")) orelse return error.InvalidParams;
            const session = self.sessionFor(connection.id, optionalString(params, "session_id")) orelse return error.SessionNotFound;
            const result = try command_runtime.runService(connection.info.kind, session, alloc, locale, service);
            defer alloc.free(result);
            return respond(connection, message_value.id, result, alloc);
        }
        if (std.mem.startsWith(u8, method, "_reirin/providers/")) {
            if (params != .object) return error.InvalidParams;
            const session = self.sessionFor(connection.id, optionalString(params, "session_id"));
            const environment = if (session) |value| &value.environment else try self.connectionEnvironment(alloc, connection);
            var binding = environment.bind();
            defer binding.deinit();
            const workspace = optionalString(params, "workspace_root") orelse if (session) |value| value.runtime.workspace_root else self.cfg.workspace_root_override orelse environment.map().get("PWD") orelse self.cfg.home_override orelse ".";
            const service: settings.Service = .{ .alloc = alloc, .workspace_root = workspace, .home_dir = self.cfg.home_override, .environment = environment.map(), .browser_terminal = self.cfg.browser_terminal };
            const result = if (std.mem.eql(u8, method, "_reirin/providers/list"))
                try service.providerList()
            else if (std.mem.eql(u8, method, "_reirin/providers/add"))
                try service.addProvider(locale, .{
                    .name = try string(params, "name"),
                    .protocol = try string(params, "protocol"),
                    .base_url = try string(params, "base_url"),
                    .auth = try string(params, "auth"),
                    .api_key = optionalString(params, "api_key") orelse "",
                })
            else if (std.mem.eql(u8, method, "_reirin/providers/set_key"))
                try service.setProviderKey(locale, try string(params, "id"), try string(params, "api_key"))
            else
                return error.MethodNotFound;
            defer alloc.free(result);
            return respond(connection, message_value.id, result, alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/settings/get") or std.mem.eql(u8, method, "_reirin/settings/set")) {
            const scope = std.meta.stringToEnum(settings.Scope, try string(params, "scope")) orelse return error.InvalidParams;
            const session = self.sessionFor(connection.id, optionalString(params, "session_id"));
            const environment = if (session) |value| &value.environment else try self.connectionEnvironment(alloc, connection);
            var binding = environment.bind();
            defer binding.deinit();
            const workspace = optionalString(params, "workspace_root") orelse if (session) |value| value.runtime.workspace_root else self.cfg.workspace_root_override orelse io_mod.getenv("PWD") orelse try io_mod.realpathAlloc(alloc, ".");
            const service: settings.Service = .{ .alloc = alloc, .workspace_root = workspace, .home_dir = self.cfg.home_override, .environment = environment.map(), .autostart = self.autostart, .presentation = .forClient(connection.info.kind), .permission_mode = if (session) |value| command_runtime.chosenPermissionMode(value) else null };
            if (std.mem.endsWith(u8, method, "/get")) return respond(connection, message_value.id, try service.get(scope, locale), alloc);
            const setting_id = try string(params, "id");
            const value = field(params, "value") orelse return error.InvalidParams;
            const announces = scope == .profile and settings.affectsProfile(setting_id);
            const before = if (announces) try service.profile() else null;
            const result = service.set(scope, locale, setting_id, value) catch |err| switch (err) {
                error.OutOfMemory, error.InvalidParams, error.PermissionDenied => return err,
                else => {
                    if (!std.mem.eql(u8, setting_id, "daemon_autostart")) return err;
                    // The platform registration failed; say why, as `reirin daemon autostart` does.
                    const daemon_messages = @import("../i18n/messages/daemon.zig");
                    return self.sendRenderedError(connection, message_value.id, -32000, "not_supported", daemon_messages.text(locale, daemon_messages.autostartFailure(err)), null, null);
                },
            };
            if (session) |owner| if (std.mem.eql(u8, setting_id, "permission_mode")) command_runtime.choosePermissionMode(owner, value);
            try self.applySettingToSessions(alloc, scope, workspace, setting_id);
            if (before) |previous| {
                // The write already persisted; a failed reread only skips the event.
                if (service.profile()) |after| {
                    try settings.announceProfile(alloc, previous, after, self.daemon_event_ctx, self.daemon_event_fn);
                } else |err| {
                    if (err == error.OutOfMemory) return err;
                    telemetry.log(.warn, "host", .{}, "profile announcement skipped id={s} err={s}", .{ setting_id, @errorName(err) });
                }
            }
            return respond(connection, message_value.id, result, alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/command/list")) {
            const result = try commands.list(alloc, locale, @import("../../builtins/commands.zig").slash_registry);
            return respond(connection, message_value.id, result, alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/command/execute")) {
            const session = self.sessionFor(connection.id, optionalString(params, "session_id"));
            const result = try command_runtime.executeWithClientSections(connection.info.kind, session, alloc, locale, try string(params, "line"), optionalString(params, "client_sections"), connection);
            return respond(connection, message_value.id, result, alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/usage/get")) {
            const requested_id = optionalString(params, "session_id");
            const owner = self.sessionFor(connection.id, requested_id);
            if (requested_id != null and owner == null) return error.SessionNotFound;
            const environment = if (owner) |value| &value.environment else try self.connectionEnvironment(alloc, connection);
            var binding = environment.bind();
            defer binding.deinit();
            const scope = std.meta.stringToEnum(@import("../session/usage_report.zig").Scope, try string(params, "scope")) orelse return error.InvalidParams;
            const home = self.cfg.home_override orelse environment.map().get("HOME") orelse environment.map().get("USERPROFILE");
            const result = try command_runtime.usageSnapshot(owner, alloc, locale, scope, home, connection.info.kind != .tui);
            return respond(connection, message_value.id, result, alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/history/list")) {
            const environment = try self.connectionEnvironment(alloc, connection);
            const history = @import("history.zig");
            const requested_workspace = try string(params, "workspace_root");
            if (!std.fs.path.isAbsolute(requested_workspace)) return error.InvalidParams;
            const workspace = if (self.cfg.browser_terminal) canonical: {
                if (self.sessionFor(connection.id, null)) |session| break :canonical session.runtime.workspace_root;
                if (self.cfg.workspace_host) |capability| break :canonical capability.info.root();
                break :canonical self.cfg.workspace_root_override orelse requested_workspace;
            } else requested_workspace;
            const service: history.Service = .{
                .alloc = alloc,
                .home_dir = self.cfg.home_override orelse environment.map().get("HOME") orelse environment.map().get("USERPROFILE"),
                .workspace_root = workspace,
                .environment = environment.map(),
                .browser_terminal = self.cfg.browser_terminal,
            };
            const limit = if (field(params, "limit") != null) std.math.cast(usize, try integer(params, "limit")) orelse return error.InvalidParams else history.max_entries;
            const result = try service.list(limit);
            return respond(connection, message_value.id, result, alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/history/record")) {
            // Client-local slash commands (`/help`, `/quit`, ...) never reach
            // `command/execute`; the host still owns their durable recall.
            const text = try string(params, "text");
            if (!std.mem.startsWith(u8, std.mem.trimStart(u8, text, " \t\r\n"), "/")) return error.InvalidParams;
            const session = self.sessionFor(connection.id, optionalString(params, "session_id")) orelse return error.SessionNotFound;
            command_runtime.recordAcceptedCommand(session, text);
            return respond(connection, message_value.id, "{}", alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/crew/get")) {
            const workspace = try string(params, "workspace_root");
            if (!std.fs.path.isAbsolute(workspace)) return error.InvalidParams;
            const options: @import("../crew/snapshot.zig").PageOptions = .{
                .offset = if (field(params, "cemetery_offset") != null) std.math.cast(usize, try integer(params, "cemetery_offset")) orelse return error.InvalidParams else 0,
                .limit = if (field(params, "cemetery_limit") != null) std.math.cast(usize, try integer(params, "cemetery_limit")) orelse return error.InvalidParams else 64,
            };
            const result = if (field(params, "session_id") != null) blk: {
                // Crew sampling reads side services that a concurrent close frees.
                const pinned = self.pin(try string(params, "session_id")) orelse return error.SessionNotFound;
                defer self.unpin(pinned.key);
                const active = pinned.session.state() orelse return error.SessionNotFound;
                if (!std.mem.eql(u8, active.workspace_root, workspace)) return error.InvalidParams;
                break :blk try pinned.session.crewGet(alloc, locale, options);
            } else blk: {
                const home = self.cfg.home_override orelse io_mod.getenv("HOME") orelse return error.HomeUnavailable;
                break :blk try queries.crewGet(alloc, home, workspace, locale, options);
            };
            return respond(connection, message_value.id, result, alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/blob/put")) {
            const blob_id = try self.putBlob(connection.id, try string(params, "mime_type"), optionalString(params, "name"), try integer(params, "size"), try string(params, "sha256"));
            return responseValue(alloc, connection, message_value.id, .{ .blob_id = blob_id });
        }
        if (std.mem.eql(u8, method, "_reirin/blob/chunk")) {
            const blob_id = try string(params, "blob_id");
            try self.blobStoreForId(blob_id).chunk(connection.id, blob_id, try integer(params, "offset"), try string(params, "data_b64"));
            return respond(connection, message_value.id, "{}", alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/blob/get")) {
            const blob_id = try string(params, "blob_id");
            const offset = try integer(params, "offset");
            const length = try integer(params, "length");
            var chunk = if (std.mem.startsWith(u8, blob_id, "image-"))
                try self.imageChunk(alloc, connection.id, blob_id, offset, length)
            else
                try self.blobStoreForId(blob_id).getForConnection(alloc, connection.id, try self.attachedSessionIds(alloc, connection.id), blob_id, offset, length);
            defer chunk.deinit(alloc);
            return responseValue(alloc, connection, message_value.id, .{ .data_b64 = chunk.data_b64, .eof = chunk.eof });
        }
        if (std.mem.eql(u8, method, "_reirin/session/child_snapshot")) {
            const parent_id = try string(params, "session_id");
            const parent = attached_parent: {
                self.mutex.lockUncancelable(io_mod.getIo());
                defer self.mutex.unlock(io_mod.getIo());
                const entry = self.sessions.get(parent_id) orelse return error.InvalidParams;
                if (entry.closing or entry.opening or entry.session.state() == null) return error.InvalidParams;
                const candidate = entry.session;
                candidate.mutex.lockUncancelable(io_mod.getIo());
                defer candidate.mutex.unlock(io_mod.getIo());
                if (!candidate.connections.contains(connection.id)) return error.InvalidParams;
                // Admission and parking share the registry lock. A disconnect
                // cannot release the parent while this read borrows its state.
                _ = candidate.query_jobs.fetchAdd(1, .acq_rel);
                break :attached_parent candidate;
            };
            defer _ = parent.query_jobs.fetchSub(1, .acq_rel);
            const child_id = try string(params, "child_session_id");
            var spool: @import("snapshot_transport.zig").Spool = undefined;
            spool.init(alloc, parent.blobs orelse &self.blobs, connection.id, .{ .frame_limit = connection.frame_limit });
            defer spool.deinit();
            const cutoff = try child_snapshot.read(parent, alloc, locale, child_id, &spool.writer);
            var snapshot = try spool.finish(child_id, cutoff);
            defer snapshot.deinit();
            const result = try snapshot.childResult(child_id);
            defer alloc.free(result);
            try respond(connection, message_value.id, result, alloc);
            snapshot.publish();
            return;
        }
        if (std.mem.eql(u8, method, "_reirin/session/background_snapshot") or std.mem.eql(u8, method, "_reirin/session/background_unsubscribe")) {
            const parent_id = try string(params, "session_id");
            const parent = attached_parent: {
                self.mutex.lockUncancelable(io_mod.getIo());
                defer self.mutex.unlock(io_mod.getIo());
                const entry = self.sessions.get(parent_id) orelse return error.InvalidParams;
                if (entry.closing or entry.opening or entry.removed or entry.session.state() == null) return error.InvalidParams;
                const candidate = entry.session;
                candidate.mutex.lockUncancelable(io_mod.getIo());
                defer candidate.mutex.unlock(io_mod.getIo());
                if (!candidate.connections.contains(connection.id)) return error.InvalidParams;
                _ = candidate.query_jobs.fetchAdd(1, .acq_rel);
                break :attached_parent candidate;
            };
            defer _ = parent.query_jobs.fetchSub(1, .acq_rel);
            const turn_id = try string(params, "turn_id");
            if (std.mem.eql(u8, method, "_reirin/session/background_unsubscribe")) {
                try parent.unsubscribeBackground(connection.id, turn_id);
                return respond(connection, message_value.id, "{}", alloc);
            }
            const subscribe = if (field(params, "subscribe")) |value| if (value == .bool) value.bool else return error.InvalidParams else false;
            var spool: @import("snapshot_transport.zig").Spool = undefined;
            spool.init(alloc, parent.blobs orelse &self.blobs, connection.id, .{ .frame_limit = connection.frame_limit });
            defer spool.deinit();
            const cutoff = try parent.writeBackgroundSnapshot(alloc, locale, .forClient(connection.info.kind), connection.id, turn_id, subscribe, &spool.writer);
            var snapshot = try spool.finish(parent_id, cutoff);
            defer snapshot.deinit();
            const result = try snapshot.backgroundResult(turn_id);
            defer alloc.free(result);
            try respond(connection, message_value.id, result, alloc);
            snapshot.publish();
            return;
        }
        if (std.mem.eql(u8, method, "_reirin/session/block_detail")) {
            const target_id = try string(params, "session_id");
            const parent = attached_owner: {
                self.mutex.lockUncancelable(io_mod.getIo());
                defer self.mutex.unlock(io_mod.getIo());
                const candidate_id = if (self.sessions.get(target_id)) |entry| attached_target: {
                    if (!entry.closing and !entry.opening) {
                        entry.session.mutex.lockUncancelable(io_mod.getIo());
                        defer entry.session.mutex.unlock(io_mod.getIo());
                        if (entry.session.connections.contains(connection.id)) break :attached_target target_id;
                    }
                    break :attached_target self.active_by_connection.get(connection.id) orelse return error.SessionNotFound;
                } else self.active_by_connection.get(connection.id) orelse return error.SessionNotFound;
                const entry = self.sessions.get(candidate_id) orelse return error.SessionNotFound;
                if (entry.closing or entry.opening or entry.removed or entry.session.state() == null) return error.SessionNotFound;
                const candidate = entry.session;
                candidate.mutex.lockUncancelable(io_mod.getIo());
                defer candidate.mutex.unlock(io_mod.getIo());
                if (!candidate.connections.contains(connection.id)) return error.SessionNotFound;
                _ = candidate.query_jobs.fetchAdd(1, .acq_rel);
                break :attached_owner candidate;
            };
            defer _ = parent.query_jobs.fetchSub(1, .acq_rel);
            var detail = try block_detail.read(parent, alloc, target_id, try string(params, "block_id"), message_value.id);
            defer detail.deinit(alloc);
            return responseValue(alloc, connection, message_value.id, detail);
        }
        if (std.mem.eql(u8, method, "_reirin/interaction/file_review")) {
            const session_id = try string(params, "session_id");
            const owner = attached_owner: {
                self.mutex.lockUncancelable(io_mod.getIo());
                defer self.mutex.unlock(io_mod.getIo());
                const entry = self.sessions.get(session_id) orelse return error.SessionNotFound;
                if (entry.closing or entry.opening or entry.removed or entry.session.state() == null) return error.SessionNotFound;
                const candidate = entry.session;
                candidate.mutex.lockUncancelable(io_mod.getIo());
                defer candidate.mutex.unlock(io_mod.getIo());
                if (!candidate.connections.contains(connection.id)) return error.SessionNotFound;
                _ = candidate.query_jobs.fetchAdd(1, .acq_rel);
                break :attached_owner candidate;
            };
            defer _ = owner.query_jobs.fetchSub(1, .acq_rel);
            const interaction_id = try string(params, "interaction_id");
            var spool: @import("snapshot_transport.zig").Spool = undefined;
            spool.init(alloc, owner.blobs orelse &self.blobs, connection.id, .{ .frame_limit = queries.wire_limit, .inline_limit_bytes = 262_144 });
            defer spool.deinit();
            try owner.interactions.writeFileReview(alloc, interaction_id, &spool.writer);
            const name = try std.fmt.allocPrint(alloc, "file-review-{s}.json", .{interaction_id});
            defer alloc.free(name);
            var document = try spool.finishNamed(name, 0);
            defer document.deinit();
            switch (document.body) {
                .inline_json => |json| try respond(connection, message_value.id, json, alloc),
                .blob => |ref| try responseValue(alloc, connection, message_value.id, .{ .review_blob = ref }),
            }
            document.publish();
            return;
        }
        // Unknown extension methods are not session lookups (main: -32601).
        if (std.mem.startsWith(u8, method, "_reirin/") and !isSessionMethod(method)) return error.MethodNotFound;
        const supplied_id = optionalString(params, if (std.mem.startsWith(u8, method, "session/")) "sessionId" else "session_id");
        const session = self.sessionFor(connection.id, supplied_id) orelse load_target: {
            const session_id = supplied_id orelse return error.SessionNotFound;
            const opens_session = std.mem.eql(u8, method, "_reirin/session/fork") or std.mem.eql(u8, method, "_reirin/session/tree") or std.mem.eql(u8, method, "_reirin/session/tree_action") or std.mem.eql(u8, method, "_reirin/session/remove") or std.mem.eql(u8, method, "_reirin/session/rename");
            if (!opens_session) return error.SessionNotFound;
            const workspace = try self.workspaceForSession(alloc, session_id);
            break :load_target try self.load(.{ .session_id = session_id, .workspace_root = workspace });
        };
        if (std.mem.eql(u8, method, "_reirin/models/list")) {
            const result = try command_runtime.modelsList(session, alloc, locale, optionalString(params, "query"));
            return respond(connection, message_value.id, result, alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/complete")) {
            const kind = std.meta.stringToEnum(queries.CompletionKind, try string(params, "kind")) orelse return error.InvalidParams;
            const limit = if (optionalInteger(params, "limit")) |value| std.math.cast(usize, value) orelse return error.InvalidParams else null;
            const refresh_files = if (params.object.get("refresh")) |value| if (value == .bool) value.bool else return error.InvalidParams else false;
            const result = try command_runtime.complete(session, alloc, locale, kind, try string(params, "query"), limit, refresh_files);
            return respond(connection, message_value.id, result, alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/suggest")) return session.suggestAsync(connection.id, message_value.id);
        if (@import("mcp_menu.zig").queryFor(method)) |kind| return session.menuQueryAsync(connection.id, message_value.id, kind, locale, params);
        if (std.mem.eql(u8, method, "_reirin/mcp/action") or std.mem.eql(u8, method, "_reirin/mcp/confirm")) {
            const request_id = message_value.id orelse return;
            const menu = @import("mcp_menu.zig");
            const ticket = try @import("command_extension_state.zig").MenuTicket.init(session.alloc, connection.id, request_id, locale);
            const result = (if (std.mem.eql(u8, method, "_reirin/mcp/action"))
                menu.action(session, alloc, locale, params, ticket) catch |err| {
                    if (err != error.InvalidParams) return err;
                    const rendered = try errorText("invalid_params").render(alloc, locale);
                    defer alloc.free(rendered);
                    var writer = jsonrpc.Writer.initCallback(connection, sendLine);
                    return writer.writeError(alloc, request_id, .{ .code = jsonrpc.ErrorCode.invalid_params, .message = rendered, .data_json = "{\"code\":\"invalid_params\"}" });
                }
            else
                try menu.confirm(session, alloc, locale, connection.id, params, ticket)) orelse return;
            defer alloc.free(result);
            return respond(connection, message_value.id, result, alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/session/remove")) {
            try self.removeSession(session);
            return respond(connection, message_value.id, "{}", alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/draft/update")) {
            session.dispatch_mutex.lockUncancelable(io_mod.getIo());
            defer session.dispatch_mutex.unlock(io_mod.getIo());
            const store = if (session.drafts) |*value| value else return error.SessionNotFound;
            const update = try drafts.parseUpdate(alloc, params);
            defer update.deinit();
            const revision = store.update(update.value.base_revision, update.value.text, update.value.attachments, update.value.skills, update.value.skill_tokens, update.value.skill_paths) catch |err| {
                if (err == error.DraftConflict) return self.draftConflict(alloc, connection, message_value.id, store, false);
                return err;
            };
            try self.publishDraft(alloc, session, connection.id);
            @import("admission.zig").draftUpdatedLocked(session, revision);
            return responseValue(alloc, connection, message_value.id, .{ .revision = store.current.draft.revision });
        }
        if (std.mem.eql(u8, method, "_reirin/clipboard/image")) {
            session.dispatch_mutex.lockUncancelable(io_mod.getIo());
            defer session.dispatch_mutex.unlock(io_mod.getIo());
            const store = if (session.drafts) |*value| value else return error.SessionNotFound;
            _ = try queries.clipboardImage(session.blobs orelse &self.blobs, store, try string(params, "blob_id"));
            try self.publishDraft(alloc, session, connection.id);
            return respond(connection, message_value.id, "{}", alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/interaction/respond")) {
            const id = try string(params, "interaction_id");
            const value = field(params, "value") orelse return error.InvalidParams;
            if (try command_runtime.resolveNewQuestion(session, alloc, connection.id, id, value)) |result| return respond(connection, message_value.id, result, alloc);
            try session.interactions.respond(connection.id, id, value);
            try session.pollCommands();
            return respond(connection, message_value.id, "{}", alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/interaction/cancel")) {
            const id = try string(params, "interaction_id");
            if (try command_runtime.resolveNewQuestion(session, alloc, connection.id, id, null)) |result| return respond(connection, message_value.id, result, alloc);
            try session.interactions.cancel(connection.id, id);
            try session.pollCommands();
            return respond(connection, message_value.id, "{}", alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/turn/submit")) {
            const mode = try string(params, "mode");
            const revision = try integer(params, "draft_revision");
            if (field(params, "visual_action")) |raw_action| return self.submitVisualAction(alloc, connection, message_value.id, session, raw_action, revision, mode);
            self.submitRevision(alloc, session, revision, mode, connection.id, .{ .session = session, .connection_id = connection.id, .request_id = message_value.id }) catch |err| {
                // A revision another client already sent is not this client's
                // unsent prompt: it must neither restore nor resend it.
                if (err == error.DraftConflict or err == error.DraftAlreadySubmitted) {
                    const store = &session.drafts.?;
                    return self.draftConflict(alloc, connection, message_value.id, store, err == error.DraftAlreadySubmitted or store.wasConsumed(revision));
                }
                return err;
            };
            self.sessionChanged(session);
            return;
        }
        if (std.mem.eql(u8, method, "_reirin/turn/cancel") or std.mem.eql(u8, method, "_reirin/turn/retract")) {
            const retract = std.mem.eql(u8, method, "_reirin/turn/retract");
            const pending_gate = session.hasPendingRecovery() or @import("admission.zig").hasPendingSubmission(session) or (if (session.command_wizards) |wizard| wizard.pending_auth_revision != null else false);
            if (!retract and session.liveness().turns == 0 and session.backgrounds.liveness().queued == 0 and !session.command_services.compacting.load(.acquire) and !pending_gate and session.pending_draft == null) {
                // Idle Esc stops background command services, as main's TUI did.
                const command_services = @import("command_services.zig");
                if (!command_services.cancellable(session)) return error.TurnNotRunning;
                _ = command_services.cancelIdle(session);
                try session.pollCommands();
                return responseValue(alloc, connection, message_value.id, .{ .restored_draft = @as(std.json.Value, .null), .restored = [_]std.json.Value{} });
            }
            var cancellation = if (retract) try session.prepareRetraction(alloc) else try session.prepareCancellation(alloc);
            defer cancellation.deinit();
            const preview = cancellation.restoredSnapshot();
            var publication: ?session_host.SessionHost.PreparedPublication = if (preview) |snapshot|
                try session_host.SessionHost.PreparedPublication.prepare(session, .{ .type = "draft", .draft = snapshot.draft, .origin_connection_id = connection.id }, cancellation.draft_sequence_offset)
            else
                null;
            defer if (publication) |*prepared| prepared.deinit();
            var response = if (preview) |snapshot|
                try PreparedReply.prepare(alloc, connection, message_value.id, .{ .restored_draft = snapshot.draft, .restored = cancellation.restored })
            else
                try PreparedReply.prepare(alloc, connection, message_value.id, .{ .restored_draft = @as(std.json.Value, .null), .restored = cancellation.restored });
            defer response.deinit();
            _ = try cancellation.publish();
            var restored = cancellation.commit(if (publication) |*prepared| prepared else null);
            defer if (restored) |*snapshot| snapshot.deinit();
            response.commit();
            return;
        }
        if (std.mem.eql(u8, method, "_reirin/turn/pause_recovery")) {
            return responseValue(alloc, connection, message_value.id, .{ .paused = session.pauseRecovery() });
        }
        if (std.mem.eql(u8, method, "_reirin/turn/background")) {
            const turn_id = try session.detachTurn();
            self.sessionChanged(session);
            return responseValue(alloc, connection, message_value.id, .{ .turn_id = turn_id });
        }
        if (std.mem.eql(u8, method, "_reirin/turn/cancel_background")) {
            try session.requestCancellation(.background, try string(params, "turn_id"));
            return respond(connection, message_value.id, "{}", alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/child/cancel")) {
            try session.requestCancellation(.child, try string(params, "child_id"));
            return respond(connection, message_value.id, "{}", alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/session/tree")) {
            const result = try (try session.sessionQueries(alloc)).tree();
            return respond(connection, message_value.id, result, alloc);
        }
        if (std.mem.eql(u8, method, "_reirin/session/tree_action")) return session.treeAction(alloc, connection, message_value.id, params);
        if (std.mem.eql(u8, method, "_reirin/session/fork")) return self.forkSession(alloc, connection, message_value.id, session, params);
        if (std.mem.eql(u8, method, "_reirin/session/rename")) {
            try session.rename(try string(params, "title"));
            self.sessionChanged(session);
            return respond(connection, message_value.id, "{}", alloc);
        }
        if (visualAction(method)) |kind| return self.visualRequest(alloc, connection, message_value.id, session, kind, params);
        if (whiteboardAction(method)) |kind| return self.whiteboardRequest(alloc, connection, message_value.id, session, kind, params);
        if (workspaceAction(method)) |kind| {
            const action: ?@import("../workspace/workspace_commands.zig").Action = switch (kind) {
                .folders => null,
                .add_folder => .{ .add = try string(params, "path") },
                .remove_folder => .{ .remove = try string(params, "path") },
            };
            switch (try @import("command_workspace.zig").typed(session, alloc, locale, action)) {
                .snapshot => |outcome| return respond(connection, message_value.id, outcome.snapshot.json, alloc),
                .failure => |failed| return self.sendRenderedError(connection, message_value.id, -32000, errorCode(failed.err), failed.body, null, null),
            }
        }
        if (std.mem.startsWith(u8, method, "session/") or message_value.isResponse() or std.mem.eql(u8, method, "$/cancel_request")) {
            try session.dispatchFor(connection.id, message_value);
            return;
        }
        return error.MethodNotFound;
    }

    fn resumeTargetId(self: *Registry, alloc: Allocator, target: []const u8, workspace: []const u8) ![]u8 {
        if (!std.fs.path.isAbsolute(workspace)) return error.InvalidParams;
        if (!std.mem.eql(u8, target, "remembered") and !std.mem.eql(u8, target, "last")) return error.InvalidParams;
        if (comptime host_target.is_wasm) {
            const saved = try js_host_session_store.list(alloc);
            defer {
                for (saved) |*item| item.deinit(alloc);
                alloc.free(saved);
            }
            if (saved.len == 0) return if (std.mem.eql(u8, target, "remembered")) error.NoRememberedSession else error.NoSavedSessions;
            // WASM has always treated remembered and last as the newest record
            // in the supplied sessionStore, independent of native profile files.
            var latest: usize = 0;
            for (saved[1..], 1..) |item, index| {
                if (item.updated_at_ms > saved[latest].updated_at_ms) latest = index;
            }
            return alloc.dupe(u8, saved[latest].id);
        }
        var store = if (self.cfg.home_override) |home| try session_store.Store.initFromHome(alloc, home, workspace) else try session_store.Store.init(alloc, workspace);
        defer store.deinit(alloc);
        if (std.mem.eql(u8, target, "last")) return store.selectLastSessionId(alloc);
        const remembered = store.readRememberedSessionId(alloc) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.RememberedSessionUnavailable,
        };
        return remembered orelse error.NoRememberedSession;
    }

    fn listWasmSessions(self: *Registry, alloc: Allocator, connection: *host_mod.Connection, request_id: ?jsonrpc.RequestId, params: std.json.Value) !void {
        const actionable_for = optionalString(params, "actionable_for");
        const limit = @min(optionalInteger(params, "limit") orelse 100, 100);
        if (limit == 0) return error.InvalidParams;
        const saved = try js_host_session_store.list(alloc);
        defer {
            for (saved) |*item| item.deinit(alloc);
            alloc.free(saved);
        }
        const cursor = optionalString(params, "cursor");
        var after_cursor = cursor == null;
        var count: u64 = 0;
        var next_cursor: ?[]const u8 = null;
        var out = std.Io.Writer.Allocating.init(alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"sessions\":[");
        for (saved) |item| {
            if (!after_cursor) {
                if (std.mem.eql(u8, item.id, cursor.?)) after_cursor = true;
                continue;
            }
            if (actionable_for) |id| if (std.mem.eql(u8, item.id, id)) continue;
            if (count == limit) break;
            const live = self.get(item.id);
            var loaded: ?js_host_session_store.Loaded = null;
            defer if (loaded) |*value| value.deinit(alloc);
            if (live == null) {
                loaded = try js_host_session_store.load(alloc, item.id);
                if (loaded == null) continue;
            }
            const workspace = if (live) |session| session.state().?.workspace_root else loaded.?.state.workspace_root;
            if (optionalString(params, "workspace_root")) |root| {
                if (!std.mem.eql(u8, workspace, root)) continue;
            }
            const history = if (live) |session| session.state().?.session_rt.agent.history.items else loaded.?.state.history;
            if (actionable_for != null and history.len == 0) {
                const has_checkpoint = if (live) |session|
                    if (session.state().?.wasm_state) |state| state.recovery_checkpoint != null else false
                else
                    loaded.?.state.recovery_checkpoint != null;
                if (!has_checkpoint) continue;
            }
            var display = try session_display_metadata.deriveFromHistory(alloc, history);
            defer display.deinit(alloc);
            const title = if (live) |session|
                session_display_metadata.displayTitle(connectionLocale(connection), .{ .text = session.title, .origin = session.title_origin })
            else
                session_display_metadata.displayTitle(connectionLocale(connection), display.presentationTitle());
            if (optionalString(params, "query")) |query| {
                if (std.ascii.indexOfIgnoreCase(title, query) == null and std.ascii.indexOfIgnoreCase(display.preview orelse "", query) == null and std.ascii.indexOfIgnoreCase(item.id, query) == null) continue;
            }
            if (count != 0) try out.writer.writeByte(',');
            if (live) |session| {
                try session.summary(&out.writer, connectionLocale(connection));
            } else {
                const durable = &loaded.?.state;
                try std.json.Stringify.value(.{ .session_id = item.id, .title = title, .workspace_root = workspace, .created_at_ms = durable.created_at_ms, .updated_at_ms = durable.updated_at_ms, .running = false, .background_turns = 0, .attention = 0, .model = durable.preferences.model, .attached_clients = 0, .history_len = history.len }, .{}, &out.writer);
            }
            count += 1;
            next_cursor = item.id;
        }
        try out.writer.writeByte(']');
        if (count == limit and next_cursor != null) {
            try out.writer.writeAll(",\"next_cursor\":");
            try jsonrpc.writeJsonStr(next_cursor.?, &out.writer);
        }
        try out.writer.writeByte('}');
        return respond(connection, request_id, out.written(), alloc);
    }

    fn listSessions(self: *Registry, alloc: Allocator, connection: *host_mod.Connection, request_id: ?jsonrpc.RequestId, params: std.json.Value) !void {
        const actionable_for = optionalString(params, "actionable_for");
        if (field(params, "actionable_for")) |value| {
            if (value != .null and value != .string) return error.InvalidParams;
        }
        if (actionable_for) |id| session_store.validateSessionId(id) catch return error.InvalidParams;
        if (comptime host_target.is_wasm) return self.listWasmSessions(alloc, connection, request_id, params);
        const environment = try self.connectionEnvironment(alloc, connection);
        var binding = environment.bind();
        defer binding.deinit();
        const workspace = optionalString(params, "workspace_root") orelse self.cfg.workspace_root_override orelse io_mod.getenv("PWD") orelse try io_mod.realpathAlloc(alloc, ".");
        var store = if (self.cfg.home_override) |home| try session_store.Store.initFromHome(alloc, home, workspace) else try session_store.Store.init(alloc, workspace);
        defer store.deinit(alloc);
        const limit = @min(optionalInteger(params, "limit") orelse 100, 100);
        if (limit == 0) return error.InvalidParams;
        var saved = if (actionable_for) |active_id| catalog: {
            const catalog_cache = @import("../session/session_catalog_cache.zig");
            var writer = catalog_cache.Writer.init(store) catch |err| unavailable: {
                @import("../telemetry/telemetry.zig").log(.warn, "host", .{}, "session catalog cache writer unavailable err={s}", .{@errorName(err)});
                break :unavailable null;
            };
            defer if (writer) |*value| value.deinit();
            const result = try @import("../subagent/resume_admission.zig").listActionableCatalog(store, alloc, active_id, null, if (writer) |*value| value else null);
            break :catalog result.summaries;
        } else try store.listDiscoverable(alloc);
        defer {
            for (saved.items) |*item| item.deinit(alloc);
            saved.deinit(alloc);
        }
        const cursor = optionalString(params, "cursor");
        var after_cursor = cursor == null;
        var count: u64 = 0;
        var next_cursor: ?[]const u8 = null;
        var out = std.Io.Writer.Allocating.init(alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"sessions\":[");
        for (saved.items) |item| {
            if (!after_cursor) {
                if (std.mem.eql(u8, item.id, cursor.?)) after_cursor = true;
                continue;
            }
            if (optionalString(params, "workspace_root")) |root| {
                if (!std.mem.eql(u8, item.workspace_root orelse "", root)) continue;
            }
            if (optionalString(params, "query")) |query| {
                if (actionable_for != null) {
                    if (@import("../session/session_catalog.zig").filteredCount(&.{item}, query) == 0) continue;
                } else if (std.ascii.indexOfIgnoreCase(item.title orelse "", query) == null and std.ascii.indexOfIgnoreCase(item.preview orelse "", query) == null and std.ascii.indexOfIgnoreCase(item.id, query) == null) continue;
            }
            const live_session = self.get(item.id);
            if (count == limit) break;
            if (count != 0) try out.writer.writeByte(',');
            if (live_session) |session| {
                try session.summary(&out.writer, connectionLocale(connection));
            } else if (item.source == .omp) {
                // Discovery is read-only; linking an omp mirror belongs to attach.
                const title = item.title orelse session_display_metadata.displayTitle(connectionLocale(connection), .{ .text = session_display_metadata.fallback_title, .origin = .untitled_fallback });
                try std.json.Stringify.value(.{ .session_id = item.id, .title = title, .workspace_root = item.workspace_root orelse workspace, .created_at_ms = item.created_at_ms, .updated_at_ms = item.updated_at_ms, .running = false, .background_turns = 0, .attention = 0, .model = "", .attached_clients = 0, .history_len = item.history_len }, .{}, &out.writer);
            } else {
                var durable = try store.loadReadOnly(alloc, item.id);
                defer durable.deinit(alloc);
                var derived: ?session_display_metadata.DisplayMetadata = null;
                defer if (derived) |*display| display.deinit(alloc);
                const title = if (item.title) |literal| literal else title: {
                    derived = try session_display_metadata.deriveFromHistory(alloc, durable.history);
                    break :title session_display_metadata.displayTitle(connectionLocale(connection), derived.?.presentationTitle());
                };
                try std.json.Stringify.value(.{ .session_id = item.id, .title = title, .workspace_root = item.workspace_root orelse workspace, .created_at_ms = item.created_at_ms, .updated_at_ms = item.updated_at_ms, .running = false, .background_turns = 0, .attention = 0, .model = durable.preferences.model, .attached_clients = 0, .history_len = item.history_len }, .{}, &out.writer);
            }
            count += 1;
            next_cursor = item.id;
        }
        try out.writer.writeByte(']');
        if (count == limit and next_cursor != null) {
            try out.writer.writeAll(",\"next_cursor\":");
            try jsonrpc.writeJsonStr(next_cursor.?, &out.writer);
        }
        try out.writer.writeByte('}');
        return respond(connection, request_id, out.written(), alloc);
    }

    fn removeSession(self: *Registry, session: *session_host.SessionHost) !void {
        const live = session.liveness();
        if (live.turns != 0 or live.background != 0 or live.interactions != 0 or live.retained_work or live.services) return error.SessionBusy;
        const removed_id: []u8 = blk: {
            session.dispatch_mutex.lockUncancelable(io_mod.getIo());
            defer session.dispatch_mutex.unlock(io_mod.getIo());
            const active = session.state() orelse return error.SessionNotFound;
            const id_copy = try self.alloc.dupe(u8, active.session_id);
            errdefer self.alloc.free(id_copy);
            if (comptime host_target.is_wasm) {
                try js_host_session_store.remove(active.session_id);
            } else {
                const store = active.store orelse return error.SessionPersistenceUnavailable;
                var writable = active.writable orelse return error.SessionPersistenceUnavailable;
                active.writable = null;
                const disposition = store.deleteCommittedSession(session.alloc, &writable);
                if (disposition != .discarded) {
                    try acp.releaseActiveSession(&session.runtime);
                    return error.SessionRemovalFailed;
                }
            }
            self.mutex.lockUncancelable(io_mod.getIo());
            if (self.sessions.getPtr(id_copy)) |entry| {
                entry.removed = true;
                entry.closing = true;
                entry.acp_connection_id = null;
            }
            self.mutex.unlock(io_mod.getIo());
            break :blk id_copy;
        };
        defer self.alloc.free(removed_id);
        try self.finishSessionRemoval(session, removed_id);
    }

    /// The durable session is already gone. Finalize every owner cleanup even
    /// if event publication or trace backing deletion fails independently.
    fn finishSessionRemoval(self: *Registry, session: *session_host.SessionHost, session_id: []const u8) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.sessions.getPtr(session_id)) |entry| {
            entry.removed = true;
            entry.closing = true;
            entry.acp_connection_id = null;
            while (self.sessions.get(session_id)) |current| {
                if (current.pins == 0) break;
                self.admission_cond.waitUncancelable(io_mod.getIo(), &self.mutex);
            }
        }
        self.clearActiveConnectionsForKeyLocked(session_id);
        self.mutex.unlock(io_mod.getIo());
        defer {
            self.mutex.lockUncancelable(io_mod.getIo());
            if (self.sessions.getPtr(session_id)) |entry| {
                entry.closing = false;
                self.admission_cond.broadcast(io_mod.getIo());
            }
            self.mutex.unlock(io_mod.getIo());
        }
        const publication = session.publish(.{ .type = "session_closed", .reason = "removed" });
        const blobs_released = (session.blobs orelse &self.blobs).releaseSession(session_id);
        const state_released = session.shutdown();
        session.releaseRemovedResources();
        try state_released;
        try blobs_released;
        try publication;
    }

    /// A daemon's working directory is never a session's workspace authority.
    fn workspaceForSession(self: *Registry, alloc: Allocator, session_id: []const u8) ![]const u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.stopped) {
            self.mutex.unlock(io_mod.getIo());
            return error.HostStopped;
        }
        if (self.sessions.get(session_id)) |entry| {
            defer self.mutex.unlock(io_mod.getIo());
            if (entry.removed) return error.SessionNotFound;
            if (entry.closing and !entry.parking) return error.SessionBusy;
            const workspace = if (!entry.opening and !entry.parking) (if (entry.session.state()) |active| active.workspace_root else entry.workspace_root) else entry.workspace_root;
            return alloc.dupe(u8, workspace);
        }
        self.mutex.unlock(io_mod.getIo());
        if (comptime host_target.is_wasm) {
            var loaded = (try js_host_session_store.load(alloc, session_id)) orelse return error.SessionNotFound;
            defer loaded.deinit(alloc);
            return alloc.dupe(u8, loaded.state.workspace_root);
        }
        const home = self.cfg.home_override orelse io_mod.getenv("HOME") orelse io_mod.getenv("USERPROFILE") orelse return error.SessionNotFound;
        var store = session_store.Store.initReadOnlyFromHome(alloc, home, home) catch |err| switch (err) {
            error.FileNotFound => return error.SessionNotFound,
            else => return err,
        };
        defer store.deinit(alloc);
        // The canonical public reader handles native, legacy and linked sessions.
        var durable = try store.loadReadOnly(alloc, session_id);
        defer durable.deinit(alloc);
        if (durable.workspace_root.len == 0) return error.SessionNotFound;
        return alloc.dupe(u8, durable.workspace_root);
    }

    /// A session-scoped request acts only through a session its connection is
    /// attached to. A supplied id names one of those sessions; it never grants
    /// authority on its own, so foreign and detached ids resolve to null.
    fn sessionFor(self: *Registry, connection_id: u64, supplied: ?[]const u8) ?*session_host.SessionHost {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const key = supplied orelse self.active_by_connection.get(connection_id) orelse return null;
        const entry = self.sessions.get(key) orelse return null;
        if (entry.closing or entry.opening or entry.session.state() == null) return null;
        entry.session.mutex.lockUncancelable(io_mod.getIo());
        defer entry.session.mutex.unlock(io_mod.getIo());
        return if (entry.session.connections.contains(connection_id)) entry.session else null;
    }

    /// Sessions whose owned blobs this connection may read, beyond its own
    /// upload and download leases. Registry keys live until deinit.
    fn attachedSessionIds(self: *Registry, alloc: Allocator, connection_id: u64) ![]const []const u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var ids: std.ArrayList([]const u8) = .empty;
        var iterator = self.sessions.iterator();
        while (iterator.next()) |entry| {
            if (entry.value_ptr.removed or entry.value_ptr.opening) continue;
            const session = entry.value_ptr.session;
            session.mutex.lockUncancelable(io_mod.getIo());
            const attached = session.connections.contains(connection_id);
            session.mutex.unlock(io_mod.getIo());
            if (attached) try ids.append(alloc, entry.key_ptr.*);
        }
        return ids.items;
    }

    /// Retained process group of the connection's attached session; the caller
    /// releases it.
    fn connectionManagedExecutions(self: *Registry, connection_id: u64) ?*managed_execution.SharedRuntime {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const key = self.active_by_connection.get(connection_id) orelse return null;
        const entry = self.sessions.get(key) orelse return null;
        if (entry.closing or entry.opening or entry.session.state() == null) return null;
        const shared = entry.session.runtime.managed_executions orelse return null;
        return shared.retain();
    }

    fn publishDraft(self: *Registry, alloc: Allocator, session: *session_host.SessionHost, origin: u64) !void {
        _ = self;
        var snapshot = try session.drafts.?.snapshot(alloc);
        defer snapshot.deinit();
        try session.publish(.{ .type = "draft", .draft = snapshot.draft, .origin_connection_id = origin });
    }

    /// Content-addressed transcript IDs are capabilities of attached session
    /// snapshots, never a global blob lookup or an input-derived file path.
    fn imageChunk(self: *Registry, alloc: Allocator, connection_id: u64, blob_id: []const u8, offset: u64, length: u64) !queries.BlobChunk {
        if (length > queries.max_chunk_bytes) return error.BlobTooLarge;
        if (blob_id.len != "image-".len + 64) return error.BlobNotFound;
        for (blob_id["image-".len..]) |byte| {
            if (!(byte >= '0' and byte <= '9') and !(byte >= 'a' and byte <= 'f')) return error.BlobNotFound;
        }
        var attached: std.ArrayList(*session_host.SessionHost) = .empty;
        defer attached.deinit(alloc);
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            try attached.ensureTotalCapacity(alloc, self.sessions.count());
            var iterator = self.sessions.valueIterator();
            while (iterator.next()) |entry| {
                if (entry.removed or entry.closing or entry.opening or entry.session.state() == null) continue;
                const candidate = entry.session;
                candidate.mutex.lockUncancelable(io_mod.getIo());
                const authorized = candidate.connections.contains(connection_id);
                candidate.mutex.unlock(io_mod.getIo());
                if (!authorized) continue;
                _ = candidate.query_jobs.fetchAdd(1, .acq_rel);
                attached.appendAssumeCapacity(candidate);
            }
        }
        defer {
            for (attached.items) |session| _ = session.query_jobs.fetchSub(1, .acq_rel);
        }
        for (attached.items) |session| {
            session.mutex.lockUncancelable(io_mod.getIo());
            defer session.mutex.unlock(io_mod.getIo());
            if (session.transcript.blobDetail(blob_id)) |image| {
                var verified = try image_attachments.loadVerifiedSnapshot(alloc, image.source, .{});
                defer verified.deinit(alloc);
                return encodeImageChunk(alloc, verified.bytes, offset, length);
            }
        }
        for (attached.items) |session| {
            if (try child_snapshot.imageBytes(session, alloc, blob_id)) |bytes| {
                defer alloc.free(bytes);
                return encodeImageChunk(alloc, bytes, offset, length);
            }
        }
        return error.BlobNotFound;
    }

    fn encodeImageChunk(alloc: Allocator, bytes: []const u8, offset: u64, length: u64) !queries.BlobChunk {
        if (offset > bytes.len) return error.BlobOffsetInvalid;
        const start: usize = @intCast(offset);
        const count: usize = @intCast(@min(length, bytes.len - start));
        const end = start + count;
        const encoder = std.base64.standard.Encoder;
        const encoded = try alloc.alloc(u8, encoder.calcSize(count));
        _ = encoder.encode(encoded, bytes[start..end]);
        return .{ .data_b64 = encoded, .eof = end == bytes.len };
    }

    /// `submitted` marks a submit whose revision was already sent by another
    /// client; the field is omitted otherwise so older clients see no change.
    fn draftConflict(self: *Registry, alloc: Allocator, connection: *host_mod.Connection, request_id: ?jsonrpc.RequestId, store: *drafts.Store, submitted: bool) !void {
        var snapshot = try store.snapshot(alloc);
        defer snapshot.deinit();
        var out = std.Io.Writer.Allocating.init(alloc);
        defer out.deinit();
        if (submitted)
            try std.json.Stringify.value(.{ .code = "draft_conflict", .draft = snapshot.draft, .submitted = true }, .{}, &out.writer)
        else
            try std.json.Stringify.value(.{ .code = "draft_conflict", .draft = snapshot.draft }, .{}, &out.writer);
        return self.sendError(connection, request_id, error.DraftConflict, out.written());
    }

    /// A visual's structured submission. The composer draft is only a
    /// revision fence: it is neither consumed nor cleared.
    fn submitVisualAction(self: *Registry, alloc: Allocator, connection: *host_mod.Connection, request_id: ?jsonrpc.RequestId, session: *session_host.SessionHost, raw: std.json.Value, revision: u64, mode: []const u8) !void {
        if (raw != .object) return error.InvalidParams;
        const action: transcript.VisualAction = .{
            .visual_id = try string(raw, "visual_id"),
            .state_rev = try integer(raw, "state_rev"),
            .action_id = try string(raw, "action_id"),
            .label = try string(raw, "label"),
            .payload = field(raw, "payload"),
        };
        if (action.visual_id.len == 0 or action.action_id.len == 0 or action.label.len == 0) return error.InvalidParams;
        try session.pollCommands();
        const turn_id = blk: {
            session.dispatch_mutex.lockUncancelable(io_mod.getIo());
            defer session.dispatch_mutex.unlock(io_mod.getIo());
            const store = if (session.drafts) |*value| value else return error.SessionNotFound;
            store.mutex.lockUncancelable(io_mod.getIo());
            const current = store.current.draft.revision;
            store.mutex.unlock(io_mod.getIo());
            if (current != revision) return self.draftConflict(alloc, connection, request_id, store, false);
            break :blk try session.submitVisualActionLocked(alloc, action, mode);
        };
        defer if (turn_id) |value| alloc.free(value);
        self.sessionChanged(session);
        return responseValue(alloc, connection, request_id, .{ .turn_id = turn_id });
    }

    fn whiteboardRequest(self: *Registry, alloc: Allocator, connection: *host_mod.Connection, request_id: ?jsonrpc.RequestId, session: *session_host.SessionHost, kind: WhiteboardMethod, params: std.json.Value) !void {
        switch (kind) {
            .get => {
                const body = try whiteboard_runtime.getJson(session, alloc);
                defer alloc.free(body);
                return respond(connection, request_id, body, alloc);
            },
            .mutate => {
                const body = try whiteboard_runtime.mutate(session, alloc, params);
                defer alloc.free(body);
                return respond(connection, request_id, body, alloc);
            },
            .transcribe => return session.whiteboardQueryAsync(connection.id, request_id, .transcribe, params),
            .codraw => return session.whiteboardQueryAsync(connection.id, request_id, .codraw, params),
            .implement => {
                const body = try whiteboard_runtime.implement(session, alloc, params);
                defer alloc.free(body);
                self.sessionChanged(session);
                return respond(connection, request_id, body, alloc);
            },
        }
    }

    fn visualRequest(self: *Registry, alloc: Allocator, connection: *host_mod.Connection, request_id: ?jsonrpc.RequestId, session: *session_host.SessionHost, kind: VisualMethod, params: std.json.Value) !void {
        const visual_id = try string(params, "visual_id");
        switch (kind) {
            .dispatch => {
                const event = try string(params, "event");
                const payload = field(params, "payload");
                const base_rev = if (field(params, "base_rev") != null) try integer(params, "base_rev") else null;
                var out = std.Io.Writer.Allocating.init(alloc);
                defer out.deinit();
                var needs_ticker = false;
                {
                    // One model lock serializes TUI and Desktop dispatches.
                    session.mutex.lockUncancelable(io_mod.getIo());
                    defer session.mutex.unlock(io_mod.getIo());
                    const prev_shared_rev = session.visuals.shared_rev;
                    const outcome = try session.visuals.dispatch(visual_id, .{ .event = event, .payload = payload, .base_rev = base_rev });
                    defer outcome.deinit(session.alloc);
                    // A failed reduce keeps the state; report it at the current revision.
                    const error_text = switch (outcome) {
                        .ok => null,
                        .rejected => |diag| try std.fmt.allocPrint(alloc, "{s}: {s}", .{ diag.path, diag.message }),
                    };
                    defer if (error_text) |text| alloc.free(text);
                    const record = session.visuals.get(visual_id).?;
                    try session.publishVisualLocked(record, error_text);
                    if (session.visuals.shared_rev != prev_shared_rev) {
                        try session.propagateSharedVisualsLocked(visual_id);
                    }
                    if (session.visuals.effectiveTickMs(record) != null) needs_ticker = true;
                    try writeVisualResult(alloc, session, &out.writer, record, error_text);
                }
                if (needs_ticker) session.ensureVisualTicker() else session.wakeVisualTicker();
                return respond(connection, request_id, out.written(), alloc);
            },
            .query => {
                var arena = std.heap.ArenaAllocator.init(alloc);
                defer arena.deinit();
                var query = visual_mod.snapshot.requestFromValue(arena.allocator(), params) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidRequest => return error.InvalidParams,
                };
                query.source = try string(params, "source");
                query.limit = @min(query.limit, visual_mod.snapshot.max_query_limit);
                var out = std.Io.Writer.Allocating.init(alloc);
                defer out.deinit();
                {
                    session.mutex.lockUncancelable(io_mod.getIo());
                    defer session.mutex.unlock(io_mod.getIo());
                    const result = session.visuals.query(alloc, visual_id, query) catch |err| switch (err) {
                        error.UnknownVisual, error.UnknownSource => return error.InvalidParams,
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    defer result.deinit(alloc);
                    var jw: std.json.Stringify = .{ .writer = &out.writer };
                    try jw.beginObject();
                    try jw.objectField("visual_id");
                    try jw.write(visual_id);
                    try jw.objectField("source");
                    try jw.write(query.source);
                    try result.writeFields(&jw);
                    try jw.endObject();
                }
                return respond(connection, request_id, out.written(), alloc);
            },
            .raster => {
                const node_id = try string(params, "node_id");
                const width = std.math.cast(u32, try integer(params, "width_px")) orelse return error.InvalidParams;
                const height = std.math.cast(u32, try integer(params, "height_px")) orelse return error.InvalidParams;
                const theme = visual_mod.raster.Theme.parse(try string(params, "theme")) orelse return error.InvalidParams;
                const encoding = visual_mod.raster.Encoding.parse(try string(params, "encoding")) orelse return error.InvalidParams;
                const bytes = blk: {
                    session.mutex.lockUncancelable(io_mod.getIo());
                    defer session.mutex.unlock(io_mod.getIo());
                    break :blk session.visuals.raster(alloc, visual_id, .{ .node_id = node_id, .width_px = width, .height_px = height, .theme = theme, .encoding = encoding }) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return error.InvalidParams,
                    };
                };
                defer alloc.free(bytes);
                if (bytes.len > session_host.SessionHost.visual_inline_scene_bytes) {
                    const entity_id = try std.fmt.allocPrint(alloc, "{s}:raster:{s}", .{ visual_id, node_id });
                    defer alloc.free(entity_id);
                    const ref = try (session.blobs orelse &self.blobs).importBytesForOwner(.{ .session_id = session.id(), .entity_id = entity_id, .lifetime = .until_park }, if (encoding == .png) "image/png" else "application/octet-stream", null, bytes);
                    return responseValue(alloc, connection, request_id, .{ .visual_id = visual_id, .node_id = node_id, .width_px = width, .height_px = height, .encoding = @tagName(encoding), .blob_id = ref.blob_id });
                }
                const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
                defer alloc.free(encoded);
                _ = std.base64.standard.Encoder.encode(encoded, bytes);
                return responseValue(alloc, connection, request_id, .{ .visual_id = visual_id, .node_id = node_id, .width_px = width, .height_px = height, .encoding = @tagName(encoding), .data_base64 = encoded });
            },
        }
    }

    /// `VisualDispatchResult`; caller holds `session.mutex`.
    fn writeVisualResult(alloc: Allocator, session: *session_host.SessionHost, writer: *std.Io.Writer, record: *const visual_mod.VisualRecord, error_text: ?[]const u8) !void {
        var jw: std.json.Stringify = .{ .writer = writer };
        try jw.beginObject();
        try jw.objectField("visual_id");
        try jw.write(record.visual_id);
        try jw.objectField("state_rev");
        try jw.write(record.state_rev);
        switch (try session.visualScene(alloc, record)) {
            .inline_json => |json| {
                try jw.objectField("scene");
                try jw.beginWriteRaw();
                try jw.writer.writeAll(json);
                jw.endWriteRaw();
            },
            .blob_id => |id| {
                defer alloc.free(id);
                try jw.objectField("scene_blob_id");
                try jw.write(id);
            },
        }
        try jw.objectField("state");
        try jw.beginWriteRaw();
        try jw.writer.writeAll(record.state_json);
        jw.endWriteRaw();
        if (error_text) |text| {
            try jw.objectField("error");
            try jw.write(text);
        }
        try jw.endObject();
    }

    fn putBlob(self: *Registry, connection_id: u64, mime_type: []const u8, name: ?[]const u8, size: u64, sha256: []const u8) ![]const u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var selected = &self.blobs;
        if (self.active_by_connection.get(connection_id)) |id| if (self.sessions.get(id)) |entry| {
            if (!entry.opening) {
                entry.session.mutex.lockUncancelable(io_mod.getIo());
                selected = entry.session.blobs orelse &self.blobs;
                entry.session.mutex.unlock(io_mod.getIo());
            }
        };
        const now_ms = io_mod.milliTimestamp();
        var remaining = @import("blob_leases.zig").max_unattached_bytes_per_connection;
        remaining -= @min(remaining, self.blobs.unattachedUploadBytes(connection_id, now_ms));
        var iterator = self.sessions.valueIterator();
        while (iterator.next()) |entry| {
            if (entry.opening) continue;
            entry.session.mutex.lockUncancelable(io_mod.getIo());
            const memory_blobs = entry.session.memoryBlobStore();
            entry.session.mutex.unlock(io_mod.getIo());
            if (memory_blobs) |blobs| remaining -= @min(remaining, blobs.unattachedUploadBytes(connection_id, now_ms));
        }
        if (size > remaining) return error.BlobTooLarge;
        return selected.put(connection_id, mime_type, name, size, sha256);
    }

    /// Memory stores have independent random namespaces. Resolve by identity,
    /// not the current tab: chunks and downloads survive attachment switches.
    /// The backend applies the same upload/download leases as the durable store.
    fn blobStoreForId(self: *Registry, blob_id: []const u8) *queries.BlobStore {
        if (blob_id.len < 23 or blob_id.len > 38 or !std.mem.startsWith(u8, blob_id, "blob-") or blob_id[21] != '-') return &self.blobs;
        const nonce = std.fmt.parseInt(u64, blob_id[5..21], 16) catch return &self.blobs;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var iterator = self.sessions.valueIterator();
        while (iterator.next()) |entry| {
            if (entry.opening) continue;
            entry.session.mutex.lockUncancelable(io_mod.getIo());
            const memory_blobs = entry.session.memoryBlobStore();
            entry.session.mutex.unlock(io_mod.getIo());
            if (memory_blobs) |blobs| if (blobs.nonce == nonce) return blobs;
        }
        return &self.blobs;
    }

    fn draftBlocks(alloc: Allocator, blobs: *queries.BlobStore, draft: drafts.Draft) ![]u8 {
        var prompt = std.Io.Writer.Allocating.init(alloc);
        defer prompt.deinit();
        try prompt.writer.writeByte('[');
        try std.json.Stringify.value(.{ .type = "text", .text = draft.text }, .{}, &prompt.writer);
        for (draft.attachments) |attachment| {
            var blob = try blobs.getVerified(alloc, attachment.blob_id);
            defer blob.deinit(alloc);
            const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(blob.bytes.len));
            defer alloc.free(encoded);
            _ = std.base64.standard.Encoder.encode(encoded, blob.bytes);
            try prompt.writer.writeByte(',');
            try std.json.Stringify.value(.{ .type = "image", .data = encoded, .mimeType = blob.mime_type }, .{}, &prompt.writer);
        }
        try prompt.writer.writeByte(']');
        return prompt.toOwnedSlice();
    }

    const PreparedReply = struct {
        delivery: @import("../shared/prepared_send.zig").PreparedSend,

        fn prepare(alloc: Allocator, connection: anytype, request_id: ?jsonrpc.RequestId, value: anytype) !PreparedReply {
            if (request_id == null) return .{ .delivery = .disconnected };
            var result = std.Io.Writer.Allocating.init(alloc);
            defer result.deinit();
            try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &result.writer);
            var frame = std.Io.Writer.Allocating.init(alloc);
            defer frame.deinit();
            const Sink = struct {
                fn write(raw: ?*anyopaque, bytes: []const u8) !void {
                    const writer: *std.Io.Writer = @ptrCast(@alignCast(raw.?));
                    try writer.writeAll(bytes);
                }
            };
            var writer = jsonrpc.Writer.initCallback(&frame.writer, Sink.write);
            try writer.writeResponse(alloc, request_id, result.written());
            return .{ .delivery = try connection.prepare_fn(connection.ctx, std.mem.trimEnd(u8, frame.written(), "\r\n")) };
        }

        fn prepareFailure(alloc: Allocator, connection: session_host.Connection, request_id: ?jsonrpc.RequestId, reason: anyerror, restored: ?drafts.Draft, notice_block_id: ?[]const u8) !PreparedReply {
            if (request_id == null) return .{ .delivery = .disconnected };
            const code = errorCode(reason);
            const data = try std.json.Stringify.valueAlloc(alloc, .{ .code = code, .draft = restored, .notice_block_id = notice_block_id }, .{ .emit_null_optional_fields = false });
            defer alloc.free(data);
            const rendered_message = if (reason == error.DurablePathUnsafe or reason == error.InvalidContextHistoryStart or reason == error.InvalidConversationEvent) actual_admission_failure: {
                const body = try @import("../agent/work_failure.zig").requestBody(alloc, reason);
                defer body.deinit(alloc);
                break :actual_admission_failure try body.render(alloc, connection.currentLocale());
            } else try errorText(code).render(alloc, connection.currentLocale());
            defer alloc.free(rendered_message);
            var frame = std.Io.Writer.Allocating.init(alloc);
            defer frame.deinit();
            const Sink = struct {
                fn write(raw: ?*anyopaque, bytes: []const u8) !void {
                    const writer: *std.Io.Writer = @ptrCast(@alignCast(raw.?));
                    try writer.writeAll(bytes);
                }
            };
            var writer = jsonrpc.Writer.initCallback(&frame.writer, Sink.write);
            try writer.writeError(alloc, request_id, .{ .code = -32000, .message = rendered_message, .data_json = data });
            return .{ .delivery = try connection.prepare_fn(connection.ctx, std.mem.trimEnd(u8, frame.written(), "\r\n")) };
        }

        fn commit(self: *PreparedReply) void {
            self.delivery.commit();
        }

        fn deinit(self: *PreparedReply) void {
            self.delivery.deinit();
        }
    };

    const SubmitReply = struct {
        session: *session_host.SessionHost,
        connection_id: u64,
        request_id: ?jsonrpc.RequestId,

        fn prepare(self: SubmitReply, alloc: Allocator, turn_id: ?[]const u8) !PreparedReply {
            self.session.mutex.lockUncancelable(io_mod.getIo());
            defer self.session.mutex.unlock(io_mod.getIo());
            return self.prepareLocked(alloc, turn_id);
        }

        /// Queued admission retains the host model fence until consumption.
        fn prepareLocked(self: SubmitReply, alloc: Allocator, turn_id: ?[]const u8) !PreparedReply {
            self.session.mutex.assertHeldByCurrentThread();
            const connection = self.session.connections.get(self.connection_id) orelse return .{ .delivery = .disconnected };
            return PreparedReply.prepare(alloc, connection, self.request_id, .{ .turn_id = turn_id });
        }
    };

    const PreparedDraftEvents = struct {
        cleared: session_host.SessionHost.PreparedPublication,
        warning: ?session_host.SessionHost.PreparedPublication,

        fn prepare(session: *session_host.SessionHost, prepared: *const drafts.PreparedConsume, origin: u64, sequence_offset: u64) !PreparedDraftEvents {
            var cleared = try session_host.SessionHost.PreparedPublication.prepare(session, .{ .type = "draft", .draft = drafts.Draft{ .revision = prepared.next_revision }, .origin_connection_id = origin }, sequence_offset);
            errdefer cleared.deinit();
            const warning = if (prepared.store.?.dir != null) try session_host.SessionHost.PreparedPublication.prepare(session, .{
                .type = "notice",
                .level = "warning",
                .text = errorText(errorCode(error.DurableReplacePostRenameFailed)),
                .code = errorCode(error.DurableReplacePostRenameFailed),
            }, try std.math.add(u64, sequence_offset, 1)) else null;
            return .{ .cleared = cleared, .warning = warning };
        }

        fn commit(self: *PreparedDraftEvents, persistence_error: ?error{DurableReplacePostRenameFailed}) void {
            self.cleared.commit();
            if (persistence_error != null) self.warning.?.commit();
        }

        fn deinit(self: *PreparedDraftEvents) void {
            if (self.warning) |*warning| warning.deinit();
            self.cleared.deinit();
        }
    };

    fn submitRevision(self: *Registry, alloc: Allocator, session: *session_host.SessionHost, revision: u64, mode: []const u8, origin: u64, reply: ?SubmitReply) !void {
        const prompt_mode = std.mem.eql(u8, mode, "prompt") or std.mem.eql(u8, mode, "background");
        const steer_mode = std.mem.eql(u8, mode, "steer");
        const follow_up = std.mem.eql(u8, mode, "follow_up");
        if (!prompt_mode and !steer_mode and !follow_up) return error.InvalidParams;
        try session.pollCommands();
        const admission = @import("admission.zig");
        if (prompt_mode and reply != null) {
            try admission.beginSubmission(session, revision, mode, origin, reply.?.request_id);
            self.submitPreparedRevision(alloc, session, revision, mode, origin, null) catch |err| {
                admission.failSubmission(session, revision, err) catch {
                    // A failed terminal enqueue retains the owned id for poll.
                    session.requestMaintenance();
                };
            };
            return;
        }
        return self.submitPreparedRevision(alloc, session, revision, mode, origin, reply);
    }

    fn submitPreparedRevision(self: *Registry, alloc: Allocator, session: *session_host.SessionHost, revision: u64, mode: []const u8, origin: u64, reply: ?SubmitReply) !void {
        const background_mode = std.mem.eql(u8, mode, "background");
        const prompt_mode = std.mem.eql(u8, mode, "prompt") or background_mode;
        const admission = @import("admission.zig");
        if (!try @import("admission.zig").prepareSubmission(session, revision, mode)) {
            try admission.deferSubmission(session, revision);
            return;
        }
        blk: {
            session.dispatch_mutex.lockUncancelable(io_mod.getIo());
            defer session.dispatch_mutex.unlock(io_mod.getIo());
            const retained = if (prompt_mode) (if (session.admission) |state| if (state.request) |*request| request else null else null) else null;
            const final_reply: ?SubmitReply = if (reply) |response| response else if (retained) |request| if (request.revision == revision) SubmitReply{
                .session = session,
                .connection_id = request.connection_id,
                .request_id = request.request_id,
            } else null else null;
            const final_origin = if (retained) |request| request.connection_id else origin;
            const store = if (session.drafts) |*value| value else return error.SessionNotFound;
            if (store.wasConsumed(revision)) return error.SubmissionAlreadyConsumed;
            if (session.pending_draft != null) return error.SessionPersistenceUncertain;
            var prepared = try store.prepareConsume(revision);
            defer prepared.deinit();
            if (prompt_mode and !background_mode and session.running.load(.acquire)) return error.SessionBusy;
            var preview = try prepared.copy(session.alloc);
            var owns_preview = true;
            defer if (owns_preview) preview.deinit();
            if (retained) |request| if (request.revision == revision) {
                preview.skill_selection = try request.original.skill_selection.?.dupe(preview.arena.allocator());
            };
            var admitted_draft = preview.draft;
            if (prompt_mode) admitted_draft.text = try @import("admission.zig").preparedText(session, revision, preview.draft.text);
            const blocks = try draftBlocks(alloc, session.blobs orelse &self.blobs, admitted_draft);
            defer alloc.free(blocks);
            try prepared.stage();
            if (prompt_mode) {
                var root = try session.prepareRootDraftLocked(&preview, blocks, background_mode, final_origin);
                defer root.deinit();
                var response_frame = if (final_reply) |response| try response.prepare(alloc, root.turnId()) else null;
                defer if (response_frame) |*frame| frame.deinit();
                var consumed: drafts.Snapshot = undefined;
                {
                    session.mutex.lockUncancelable(io_mod.getIo());
                    defer session.mutex.unlock(io_mod.getIo());
                    var events = try PreparedDraftEvents.prepare(session, &prepared, final_origin, 1);
                    defer events.deinit();
                    const authority = try store.persistPreparedConsume(&prepared);
                    consumed = store.commitConsume(authority);
                    events.commit(authority.persistence_error);
                }
                defer consumed.deinit();
                _ = root.commit(&preview);
                owns_preview = false;
                if (response_frame) |*response| response.commit();
                admission.completeSubmissionLocked(session, revision);
                session.recordAcceptedPrompt(consumed.draft.text, consumed.draft.attachments.len != 0);
                break :blk;
            }
            var queue = try session.prepareQueuedDraftLocked(alloc, &preview, blocks, mode);
            var queue_live = true;
            defer if (queue_live) queue.deinit();
            var response_frame = if (final_reply) |response| try response.prepareLocked(alloc, queue.wire) else null;
            defer if (response_frame) |*frame| frame.deinit();
            var events = try PreparedDraftEvents.prepare(session, &prepared, final_origin, 2);
            defer events.deinit();
            const authority = try store.persistPreparedConsume(&prepared);
            var consumed = store.commitConsume(authority);
            defer consumed.deinit();
            _ = queue.commit(&preview);
            owns_preview = false;
            events.commit(authority.persistence_error);
            queue.deinit();
            queue_live = false;
            if (response_frame) |*response| response.commit();
            session.recordAcceptedPrompt(consumed.draft.text, consumed.draft.attachments.len != 0);
        }
    }

    fn resumeSubmitted(raw: *anyopaque, session: *session_host.SessionHost, revision: u64, mode: []const u8) !void {
        const self: *Registry = @ptrCast(@alignCast(raw));
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.stopped) {
            self.mutex.unlock(io_mod.getIo());
            return error.HostStopped;
        }
        self.inflight += 1;
        self.mutex.unlock(io_mod.getIo());
        defer {
            self.mutex.lockUncancelable(io_mod.getIo());
            self.inflight -= 1;
            self.admission_cond.broadcast(io_mod.getIo());
            self.mutex.unlock(io_mod.getIo());
        }
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        session.dispatch_mutex.lockUncancelable(io_mod.getIo());
        const resumed_mode = if (session.admission) |state| if (state.request) |request|
            if (request.revision == revision) @tagName(request.mode) else mode
        else
            mode else mode;
        session.dispatch_mutex.unlock(io_mod.getIo());
        self.submitRevision(arena.allocator(), session, revision, resumed_mode, 0, null) catch |err| {
            try @import("admission.zig").failSubmission(session, revision, err);
            return;
        };
        self.sessionChanged(session);
    }

    fn failSubmitted(raw: *anyopaque, session: *session_host.SessionHost, connection_id: u64, request_id: ?jsonrpc.RequestId, reason: anyerror) !void {
        const self: *Registry = @ptrCast(@alignCast(raw));
        // Caller holds dispatch_mutex, so the original cannot be replaced while
        // reserving its merge, event delivery and one terminal error response.
        session.mutex.lockUncancelable(io_mod.getIo());
        defer session.mutex.unlock(io_mod.getIo());
        var restoration: ?drafts.PreparedRestoreQueued = if (reason == error.SubmissionSuperseded) blk: {
            const request = session.admission.?.request orelse return;
            break :blk try session.drafts.?.prepareRestoreQueued(self.alloc, &.{request.original.draft});
        } else null;
        defer if (restoration) |*prepared| prepared.deinit();
        const preview = if (restoration) |*prepared| prepared.restoredSnapshot() else null;
        var publication = if (preview) |snapshot|
            try session_host.SessionHost.PreparedPublication.prepare(session, .{ .type = "draft", .draft = snapshot.draft, .origin_connection_id = connection_id }, 1)
        else
            null;
        defer if (publication) |*prepared| prepared.deinit();
        var warning = if (preview != null and session.drafts.?.dir != null)
            try session_host.SessionHost.PreparedPublication.prepare(session, .{ .type = "notice", .level = "warning", .text = errorText(errorCode(error.DurableReplacePostRenameFailed)), .code = errorCode(error.DurableReplacePostRenameFailed) }, 2)
        else
            null;
        defer if (warning) |*prepared| prepared.deinit();
        const notice_block_id = if (session.admission) |state| if (state.request) |request| request.failure_notice_id else null else null;
        var response = if (session.connections.get(connection_id)) |connection|
            try PreparedReply.prepareFailure(self.alloc, connection, request_id, reason, if (preview) |snapshot| snapshot.draft else null, notice_block_id)
        else
            PreparedReply{ .delivery = .disconnected };
        defer response.deinit();
        if (restoration) |*prepared| {
            const persistence_error = try prepared.publish();
            var restored = prepared.commit();
            defer if (restored) |*snapshot| snapshot.deinit();
            publication.?.commit();
            if (persistence_error != null) warning.?.commit();
        }
        response.commit();
    }

    fn forkSession(self: *Registry, alloc: Allocator, connection: *host_mod.Connection, request_id: ?jsonrpc.RequestId, session: *session_host.SessionHost, params: std.json.Value) !void {
        const created = try forkFromCommand(self, session, optionalInteger(params, "entry_id"));
        var out = std.Io.Writer.Allocating.init(alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"session\":");
        try created.summary(&out.writer, connectionLocale(connection));
        try out.writer.writeByte('}');
        return respond(connection, request_id, out.written(), alloc);
    }

    fn forkFromCommand(raw: *anyopaque, session: *session_host.SessionHost, entry_id: ?u64) !*session_host.SessionHost {
        const self: *Registry = @ptrCast(@alignCast(raw));
        var forked = try (try session.sessionQueries(self.alloc)).fork(entry_id);
        defer forked.navigation.deinit(self.alloc);
        const forked_id = try self.alloc.dupe(u8, forked.writable.active_id);
        defer self.alloc.free(forked_id);
        forked.writable.deinit(self.alloc);
        const created = try self.load(.{
            .session_id = forked_id,
            .workspace_root = session.runtime.workspace_root,
            .environment = session.environment.map(),
            .launch = session.runtime.cfg.launch,
            .log_file = session.environment.log_path,
            .context_limit_overrides = session.runtime.cfg.context_limit_overrides,
            .additional_directories = session.runtime.cfg.additional_directories,
            .saved_directories_suppressed = session.runtime.cfg.saved_directories_suppressed,
        });
        // Forking at a user entry hands that message back for editing in the
        // new session, as main did; the source history is unchanged.
        if (forked.navigation.editor_user) |user| {
            if (created.drafts) |*store| {
                var prior = try store.snapshot(self.alloc);
                defer prior.deinit();
                _ = try store.update(prior.draft.revision, user.text, prior.draft.attachments, prior.draft.skills, &.{}, prior.draft.skill_paths);
            }
        }
        return created;
    }

    fn newSession(raw: *anyopaque, previous: *session_host.SessionHost) !*session_host.SessionHost {
        const self: *Registry = @ptrCast(@alignCast(raw));
        const source = previous.state() orelse return error.SessionNotFound;
        const session = try self.create(.{
            .workspace_root = previous.runtime.workspace_root,
            .model = if (source.model.len == 0) null else source.model,
            .permission_mode = source.permission_mode,
            .environment = previous.environment.map(),
            .launch = previous.runtime.cfg.launch,
            .log_file = previous.environment.log_path,
            .context_limit_overrides = previous.runtime.cfg.context_limit_overrides,
            .additional_directories = previous.runtime.cfg.additional_directories,
            .saved_directories_suppressed = previous.runtime.cfg.saved_directories_suppressed,
        });
        session.inheritManagedExecutions(previous);
        return session;
    }

    fn sessionChanged(self: *Registry, session: *session_host.SessionHost) void {
        const callback = self.daemon_event_fn orelse return;
        const ctx = self.daemon_event_ctx orelse return;
        var out = std.Io.Writer.Allocating.init(self.alloc);
        defer out.deinit();
        out.writer.writeAll("{\"type\":\"session_changed\",\"session\":") catch return;
        session.summary(&out.writer, null) catch return;
        out.writer.writeByte('}') catch return;
        callback(ctx, out.written());
    }

    fn publishPermissionConfigs(self: *Registry, alloc: Allocator) !void {
        var sessions: std.ArrayList(*session_host.SessionHost) = .empty;
        defer sessions.deinit(alloc);
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            try sessions.ensureTotalCapacity(alloc, self.sessions.count());
            var iterator = self.sessions.valueIterator();
            while (iterator.next()) |entry| {
                if (!entry.removed and !entry.closing and !entry.opening and entry.session.state() != null) sessions.appendAssumeCapacity(entry.session);
            }
        }
        for (sessions.items) |session| {
            session.dispatch_mutex.lockUncancelable(io_mod.getIo());
            defer session.dispatch_mutex.unlock(io_mod.getIo());
            if (session.state() != null) try session.publishConfig();
        }
    }

    fn settingChangedFromCommand(raw: *anyopaque, session: *session_host.SessionHost, id: []const u8) !void {
        const self: *Registry = @ptrCast(@alignCast(raw));
        try self.applySettingToSessions(self.alloc, .profile, session.runtime.workspace_root, id);
    }

    /// A persisted settings write reaches every live session it affects, the
    /// same reload and `config` publication `/settings <id> <value>` performs.
    /// Profile writes affect every session; project writes only sessions in
    /// that workspace. Each session defers runtime reload while a turn runs.
    fn applySettingToSessions(self: *Registry, alloc: Allocator, scope: settings.Scope, workspace: []const u8, id: []const u8) !void {
        var sessions: std.ArrayList(*session_host.SessionHost) = .empty;
        defer sessions.deinit(alloc);
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            try sessions.ensureTotalCapacity(alloc, self.sessions.count());
            var iterator = self.sessions.valueIterator();
            while (iterator.next()) |entry| {
                if (entry.removed or entry.closing or entry.opening or entry.session.state() == null) continue;
                if (scope == .project and !std.mem.eql(u8, entry.session.runtime.workspace_root, workspace)) continue;
                sessions.appendAssumeCapacity(entry.session);
            }
        }
        for (sessions.items) |session| {
            // The write already persisted; a session that rejects the reload
            // publishes its own localized notice instead of failing the write.
            command_runtime.settingChanged(session, alloc, id) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => @import("../telemetry/telemetry.zig").log(.warn, "host", .{}, "settings live apply failed id={s} err={s}", .{ id, @errorName(err) }),
            };
        }
    }

    fn sendCloseError(self: *Registry, connection: *host_mod.Connection, request_id: ?jsonrpc.RequestId, err: anyerror) !void {
        if (err == error.SessionNotFound or err == error.SessionBusy) return self.sendError(connection, request_id, err, null);
        const body = localized_text.format(.app_runtime, "session_save_failed", &.{.{ .string = @errorName(err) }});
        const rendered = try body.render(self.alloc, connectionLocale(connection));
        defer self.alloc.free(rendered);
        const data = try std.json.Stringify.valueAlloc(self.alloc, .{ .code = "session_save_failed", .cause = @errorName(err) }, .{});
        defer self.alloc.free(data);
        var writer = jsonrpc.Writer.initCallback(connection, sendLine);
        try writer.writeError(self.alloc, request_id, .{ .code = -32000, .message = rendered, .data_json = data });
    }

    fn sendError(self: *Registry, connection: *host_mod.Connection, request_id: ?jsonrpc.RequestId, err: anyerror, data: ?[]const u8) !void {
        return self.sendErrorWithDiagnostic(connection, request_id, err, data, null);
    }

    fn sendErrorWithDiagnostic(self: *Registry, connection: *host_mod.Connection, request_id: ?jsonrpc.RequestId, err: anyerror, data: ?[]const u8, diagnostic: ?config_runtime.ConfigDiagnostic) !void {
        const code = errorCode(err);
        const locale = connectionLocale(connection);
        const text = if (err == error.UnknownModelProvider) localized_text.text(.app_commands, "host_error_unknown_model_provider") else errorText(code);
        const rendered = try text.render(self.alloc, locale);
        defer self.alloc.free(rendered);
        var error_message: std.Io.Writer.Allocating = .init(self.alloc);
        defer error_message.deinit();
        try error_message.writer.writeAll(rendered);
        if (diagnostic) |value| try config_runtime.writeDiagnosticMetadataLocalized(&error_message.writer, value, locale);
        // An unclassified failure names its cause, as main's prompt errors do.
        const detail: ?[]const u8 = if (std.mem.eql(u8, code, "internal_error")) @errorName(err) else null;
        if (detail) |name| try error_message.writer.print(" ({s})", .{name});
        return self.sendRenderedError(connection, request_id, if (err == error.MethodNotFound) jsonrpc.ErrorCode.method_not_found else -32000, code, error_message.written(), detail, data);
    }

    /// `data` replaces the default `{code, detail}` payload when supplied.
    fn sendRenderedError(self: *Registry, connection: *host_mod.Connection, request_id: ?jsonrpc.RequestId, numeric_code: i32, code: []const u8, text: []const u8, detail: ?[]const u8, data: ?[]const u8) !void {
        var out = std.Io.Writer.Allocating.init(self.alloc);
        defer out.deinit();
        if (data == null) try std.json.Stringify.value(.{ .code = code, .detail = detail }, .{ .emit_null_optional_fields = false }, &out.writer);
        var writer = jsonrpc.Writer.initCallback(connection, sendLine);
        try writer.writeError(self.alloc, request_id, .{ .code = numeric_code, .message = text, .data_json = data orelse out.written() });
    }
};

fn trimProcessHeap() void {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .linux and builtin.abi.isGnu()) {
        const glibc = struct {
            extern "c" fn malloc_trim(pad: usize) c_int;
        };
        _ = glibc.malloc_trim(0);
    }
}

fn shouldPark(liveness: session_host.Liveness, idle_since_ms: ?i64, now_ms: i64) bool {
    if (liveness.active()) return false;
    const since = idle_since_ms orelse return false;
    return now_ms >= since and now_ms - since >= park_after_ms;
}

/// Extension methods routed through `route`'s session lookup. Keep in sync
/// with the handlers that follow it.
fn isSessionMethod(method: []const u8) bool {
    if (@import("mcp_menu.zig").queryFor(method) != null) return true;
    inline for (.{
        "_reirin/models/list",         "_reirin/complete",           "_reirin/suggest",                "_reirin/mcp/action",
        "_reirin/mcp/confirm",         "_reirin/session/remove",     "_reirin/draft/update",           "_reirin/clipboard/image",
        "_reirin/interaction/respond", "_reirin/interaction/cancel", "_reirin/turn/submit",            "_reirin/turn/cancel",
        "_reirin/turn/retract",        "_reirin/turn/background",    "_reirin/turn/cancel_background", "_reirin/turn/pause_recovery",
        "_reirin/child/cancel",        "_reirin/session/tree",       "_reirin/session/tree_action",    "_reirin/session/fork",
        "_reirin/session/rename",
    }) |name| if (std.mem.eql(u8, method, name)) return true;
    return workspaceAction(method) != null or visualAction(method) != null or whiteboardAction(method) != null;
}

const WhiteboardMethod = enum { get, mutate, transcribe, codraw, implement };

fn whiteboardAction(method: []const u8) ?WhiteboardMethod {
    const prefix = "_reirin/whiteboard/";
    if (!std.mem.startsWith(u8, method, prefix)) return null;
    return std.meta.stringToEnum(WhiteboardMethod, method[prefix.len..]);
}

const WorkspaceMethod = enum { folders, add_folder, remove_folder };

/// `_reirin/workspace/<name>`: the session's additional accessible folders.
fn workspaceAction(method: []const u8) ?WorkspaceMethod {
    const prefix = "_reirin/workspace/";
    if (!std.mem.startsWith(u8, method, prefix)) return null;
    return std.meta.stringToEnum(WorkspaceMethod, method[prefix.len..]);
}

const VisualMethod = enum { dispatch, query, raster };

fn visualAction(method: []const u8) ?VisualMethod {
    const prefix = "_reirin/visual/";
    if (!std.mem.startsWith(u8, method, prefix)) return null;
    return std.meta.stringToEnum(VisualMethod, method[prefix.len..]);
}

fn errorCode(err: anyerror) []const u8 {
    return switch (err) {
        error.SessionBusy, error.LockBusy => "session_busy",
        error.SessionNotFound, error.InvalidSessionId => "session_not_found",
        error.NoRememberedSession => "no_remembered_session",
        error.RememberedSessionUnavailable => "remembered_session_unavailable",
        error.NoSavedSessions => "no_saved_sessions",
        error.InvalidSessionFormat, error.InvalidSessionMetadata, error.UnsupportedSessionSchema, error.InvalidConversationFrame => "session_unreadable",
        error.DraftConflict => "draft_conflict",
        error.SubmissionSuperseded, error.SubmissionAlreadyConsumed => "submission_superseded",
        error.SubmissionCancelled => "submission_cancelled",
        error.InteractionClosed, error.InteractionNotFound => "interaction_closed",
        error.TurnNotRunning => "turn_not_running",
        error.PermissionDenied => "permission_denied",
        error.ProviderCredentialUnavailable => "provider_credential_unavailable",
        error.ProviderSettingsBlocked => "provider_settings_blocked",
        error.BlobTooLarge => "blob_too_large",
        error.NotSupported, error.CatalogUnavailable => "not_supported",
        error.EmptyTitle, error.TitleTooLong, error.InvalidTitle, error.InvalidParams, error.InvalidProfileConfiguration, error.InvalidEnvironment, error.ParseError, error.InvalidRequest, error.BlobHashMismatch, error.BlobIncomplete, error.BlobOffsetInvalid, error.BlobAlreadyComplete, error.BlobNotFound, error.UnknownCommand, error.UnknownModelProvider => "invalid_params",
        error.MethodNotFound => "method_not_found",
        else => "internal_error",
    };
}

fn errorText(code: []const u8) localized_text.LocalizedText {
    inline for (.{ "no_remembered_session", "remembered_session_unavailable", "no_saved_sessions" }) |name| {
        if (std.mem.eql(u8, code, name)) return localized_text.text(.app_runtime, name);
    }
    if (std.mem.eql(u8, code, "session_unreadable")) return localized_text.text(.app_runtime, "invalid_session_format");
    if (std.mem.eql(u8, code, "provider_credential_unavailable")) return localized_text.text(.app_auth, "missing_configured_credential");
    if (std.mem.eql(u8, code, "provider_settings_blocked")) return localized_text.text(.app_auth, "repair_settings");
    inline for (.{ "session_busy", "session_not_found", "draft_conflict", "interaction_closed", "turn_not_running", "invalid_params", "permission_denied", "not_supported", "blob_too_large" }) |name| {
        if (std.mem.eql(u8, code, name)) return localized_text.text(.app_commands, "host_error_" ++ name);
    }
    if (std.mem.eql(u8, code, "submission_superseded")) return localized_text.text(.app_commands, "host_error_draft_conflict");
    if (std.mem.eql(u8, code, "submission_cancelled")) return localized_text.text(.app_commands, "host_error_interaction_closed");
    if (std.mem.eql(u8, code, "method_not_found")) return localized_text.text(.app_commands, "host_error_not_supported");
    return localized_text.text(.app_commands, "host_error_internal");
}

fn field(params: std.json.Value, key: []const u8) ?std.json.Value {
    return if (params == .object) params.object.get(key) else null;
}
fn optionalString(params: std.json.Value, key: []const u8) ?[]const u8 {
    const value = field(params, key) orelse return null;
    return if (value == .string) value.string else null;
}
fn string(params: std.json.Value, key: []const u8) ![]const u8 {
    return optionalString(params, key) orelse error.InvalidParams;
}
fn optionalInteger(params: std.json.Value, key: []const u8) ?u64 {
    const value = field(params, key) orelse return null;
    return if (value == .integer and value.integer >= 0) @intCast(value.integer) else null;
}
fn integer(params: std.json.Value, key: []const u8) !u64 {
    return optionalInteger(params, key) orelse error.InvalidParams;
}
fn connectionLocale(connection: *const host_mod.Connection) i18n.Locale {
    return connection.locale(.en);
}
fn sessionConnection(connection: *host_mod.Connection) session_host.Connection {
    return .{
        .id = connection.id,
        .ctx = connection,
        .send_fn = sendLine,
        .prepare_fn = prepareLine,
        .locale = connectionLocale(connection),
        .profile_locale = if (connection.profile_locale) |*current| current else null,
        .acp = connection.info.kind == .acp and !connection.info.reirin,
        .presentation = .forClient(connection.info.kind),
        .client_capabilities = connection.client_capabilities,
    };
}
fn sendLine(raw: ?*anyopaque, bytes: []const u8) !void {
    const connection: *host_mod.Connection = @ptrCast(@alignCast(raw.?));
    try connection.send_fn(connection.ctx, std.mem.trimEnd(u8, bytes, "\r\n"));
}
fn prepareLine(raw: ?*anyopaque, bytes: []const u8) !host_mod.PreparedSend {
    const connection: *host_mod.Connection = @ptrCast(@alignCast(raw.?));
    return connection.prepare_fn(connection.ctx, std.mem.trimEnd(u8, bytes, "\r\n"));
}
fn respond(connection: *host_mod.Connection, request_id: ?jsonrpc.RequestId, result: []const u8, alloc: Allocator) !void {
    if (request_id == null) return;
    var writer = jsonrpc.Writer.initCallback(connection, sendLine);
    try writer.writeResponse(alloc, request_id, result);
}
fn responseValue(alloc: Allocator, connection: *host_mod.Connection, request_id: ?jsonrpc.RequestId, value: anytype) !void {
    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer);
    try respond(connection, request_id, out.written(), alloc);
}

fn acpRoutingResponse(capture: *@import("connection_capture.zig").Capture, id: i64) !std.json.Parsed(std.json.Value) {
    while (capture.queue.tryNext()) |frame| {
        defer capture.queue.finish(frame);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame.bytes, .{ .allocate = .alloc_always });
        if (parsed.value.object.get("id")) |value| {
            if (value == .integer and value.integer == id) return parsed;
        }
        parsed.deinit();
    }
    return error.MissingAcpResponse;
}

fn acpRoutingResult(response: std.json.Value) !std.json.Value {
    if (response.object.get("error") != null) {
        const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, response, .{});
        defer std.testing.allocator.free(encoded);
        std.debug.print("ACP routing request rejected: {s}\n", .{encoded});
        return error.AcpRoutingRequestRejected;
    }
    return response.object.get("result") orelse error.MissingAcpResult;
}

fn acpRoutingSessionId(response: std.json.Value) ![]const u8 {
    const result = try acpRoutingResult(response);
    if (result != .object) return error.ExpectedAcpObjectResult;
    const id = result.object.get("sessionId") orelse return error.MissingAcpSessionId;
    if (id != .string or id.string.len == 0) return error.MissingAcpSessionId;
    return id.string;
}

fn expectAcpRoutingError(capture: *@import("connection_capture.zig").Capture, id: i64, code: i64, message: []const u8) !void {
    const response = try acpRoutingResponse(capture, id);
    defer response.deinit();
    const failure = response.value.object.get("error").?.object;
    try std.testing.expectEqual(code, failure.get("code").?.integer);
    try std.testing.expectEqualStrings(message, failure.get("message").?.string);
    try std.testing.expectEqual(@as(usize, 2), failure.count());
}

fn acpRoutingConfig(home: []const u8, gateway: *@import("../agent/runtime/tests/support.zig").FakeGateway) Config {
    var cfg = host_mod.defaultConfig();
    cfg.auth_mode = .host_managed;
    cfg.default_model = "acp-routing";
    cfg.home_override = home;
    cfg.provider_set = .{
        .host_bundle = .{ .agent_stream = gateway.provider() },
        .host_settings_json = "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:1/v1\",\"auth\":{\"type\":\"none\"}}},\"model\":\"local/acp-routing\"}",
    };
    cfg.allow_native_tools = false;
    cfg.allow_acp_mcp = false;
    cfg.minimal_kernel = true;
    cfg.cooperative = true;
    return cfg;
}

test "ACP routing rejects private methods without admitting a session" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc, .cfg = host_mod.defaultConfig(), .blobs = queries.BlobStore.init(alloc) };
    defer registry.deinit();
    const Capture = @import("connection_capture.zig").Capture;
    var capture = Capture.init(alloc);
    defer capture.deinit();
    var connection: host_mod.Connection = .{ .id = 91, .info = .{ .kind = .acp }, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    for ([_][]const u8{ "libreirin/checkpoint", "libreirin/restore", "libreirin/new", "libreirin/steer" }) |method| {
        const request = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = @as(i64, 1), .method = method, .params = .{} }, .{});
        defer alloc.free(request);
        registry.message(&connection, request);
        try expectAcpRoutingError(&capture, 1, -32601, "Method not found");
        try std.testing.expectEqual(@as(usize, 0), registry.sessions.count());
        try std.testing.expectEqual(@as(usize, 0), registry.active_by_connection.count());
    }
}

test "ACP routing preserves canonical no active session errors" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc, .cfg = host_mod.defaultConfig(), .blobs = queries.BlobStore.init(alloc) };
    defer registry.deinit();
    const Capture = @import("connection_capture.zig").Capture;
    var capture = Capture.init(alloc);
    defer capture.deinit();
    var connection: host_mod.Connection = .{ .id = 92, .info = .{ .kind = .acp }, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    for ([_][]const u8{ "session/prompt", "session/set_mode", "session/set_config_option", "session/cancel" }) |method| {
        const request = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = @as(i64, 1), .method = method, .params = .{ .sessionId = "missing-session", .modeId = "code", .configId = "mode", .value = "code", .prompt = &.{.{ .type = "text", .text = "not executed" }} } }, .{});
        defer alloc.free(request);
        registry.message(&connection, request);
        try expectAcpRoutingError(&capture, 1, -32602, "No active session");
    }
}

test "ACP initialize snapshot preserves captured providers and credentials after profile replacement" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try provider_keys.put(alloc, "local", "captured-connection-key");
    try home.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".reirin/settings.json", .data = "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:1/v1\",\"auth\":{\"type\":\"bearer\"},\"model_metadata\":{\"captured\":{\"context_window\":8192,\"max_output_tokens\":1024,\"supports_tool_use\":false}}}},\"model\":\"local/captured\",\"telemetry\":{\"enabled\":false}}" });
    var cfg = host_mod.defaultConfig();
    cfg.home_override = home.home;
    cfg.allow_native_tools = false;
    cfg.allow_acp_mcp = false;
    cfg.cooperative = true;
    cfg.workspace_root_override = home.root;
    var registry = try Registry.init(alloc, cfg);
    defer registry.deinit();
    const Capture = @import("connection_capture.zig").Capture;
    var capture = Capture.init(alloc);
    defer capture.deinit();
    var connection: host_mod.Connection = .{ .id = 97, .info = .{ .kind = .acp }, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    defer registry.disconnected(&connection);
    var rejection = try registry.validateAcpInitialize(&connection);
    defer if (rejection) |*value| value.deinit(alloc);
    try std.testing.expect(rejection == null);
    try home.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".reirin/settings.json", .data = "{}" });
    try provider_keys.put(alloc, "local", "later-profile-key");
    const request = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = @as(i64, 1), .method = "session/new", .params = .{ .cwd = home.root, .mcpServers = &.{} } }, .{});
    defer alloc.free(request);
    registry.message(&connection, request);
    const created = try acpRoutingResponse(&capture, 1);
    defer created.deinit();
    const id = try acpRoutingSessionId(created.value);
    const session = registry.get(id).?;
    try std.testing.expectEqualStrings("captured", session.state().?.model);
    try std.testing.expectEqualStrings("captured-connection-key", session.runtime.api_key);
    try std.testing.expect(session.runtime.cfg.startup_snapshot == null);
}

test "parked ACP rebuild delivers load rejection to requesting connection capture" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try provider_keys.put(alloc, "local", "connection-a-key");
    try home.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".reirin/settings.json", .data = "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:1/v1\",\"auth\":{\"type\":\"bearer\"},\"model_metadata\":{\"captured\":{\"context_window\":8192,\"max_output_tokens\":1024,\"supports_tool_use\":false}}}},\"model\":\"local/captured\",\"telemetry\":{\"enabled\":false}}" });
    var cfg = host_mod.defaultConfig();
    cfg.home_override = home.home;
    cfg.workspace_root_override = home.root;
    cfg.allow_native_tools = false;
    cfg.allow_acp_mcp = false;
    cfg.cooperative = true;
    var registry = try Registry.init(alloc, cfg);
    defer registry.deinit();
    const Capture = @import("connection_capture.zig").Capture;
    var first_capture = Capture.init(alloc);
    defer first_capture.deinit();
    var second_capture = Capture.init(alloc);
    defer second_capture.deinit();
    var first: host_mod.Connection = .{ .id = 101, .info = .{ .kind = .acp }, .ctx = &first_capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    defer registry.disconnected(&first);
    var second: host_mod.Connection = .{ .id = 102, .info = .{ .kind = .acp }, .ctx = &second_capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    defer registry.disconnected(&second);
    try std.testing.expect(try registry.validateAcpInitialize(&first) == null);
    const create = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = @as(i64, 1), .method = "session/new", .params = .{ .cwd = home.root, .mcpServers = &.{} } }, .{});
    defer alloc.free(create);
    registry.message(&first, create);
    const created = try acpRoutingResponse(&first_capture, 1);
    defer created.deinit();
    const id = try acpRoutingSessionId(created.value);
    const parked = registry.get(id).?;
    try registry.closeAcp(id, first.id, null);
    try std.testing.expect(parked.state() == null);
    while (first_capture.queue.tryNext()) |frame| first_capture.queue.finish(frame);
    try provider_keys.put(alloc, "local", "connection-b-key");
    try std.testing.expect(try registry.validateAcpInitialize(&second) == null);
    try home.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".reirin/settings.json", .data = "{}" });
    const load = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = @as(i64, 2), .method = "session/load", .params = .{ .sessionId = id, .cwd = home.root, .mcpServers = &.{.{ .name = "invalid" }} } }, .{});
    defer alloc.free(load);
    registry.message(&second, load);
    const rejected = try acpRoutingResponse(&second_capture, 2);
    defer rejected.deinit();
    try std.testing.expectEqual(jsonrpc.ErrorCode.invalid_params, rejected.value.object.get("error").?.object.get("code").?.integer);
    try std.testing.expectEqualStrings("connection-b-key", parked.runtime.api_key);
    try std.testing.expect(parked.state() == null);
    try std.testing.expect(first_capture.queue.tryNext() == null);
}

test "registry session list excludes owned child sessions" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();

    var cfg = host_mod.defaultConfig();
    cfg.home_override = home.home;
    cfg.workspace_root_override = home.root;
    var registry = try Registry.init(alloc, cfg);
    defer registry.deinit();
    var store = try session_store.Store.initFromHome(alloc, home.home, home.root);
    defer store.deinit(alloc);
    var history = [_]@import("../session/session.zig").HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("Inspect the workspace") },
        .assistant = @constCast("Done"),
    } }};
    for ([_][]const u8{ "parent", "owned-child" }, 1..) |id, index| {
        var saved = try store.startWritableSession(alloc, .{
            .id = @constCast(id),
            .origin_workspace_root = home.root,
            .workspace_root = home.root,
            .created_at_ms = @intCast(index),
            .updated_at_ms = @intCast(index),
            .conversation_language = .literal("en"),
            .history = &history,
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .preferences = .{ .model = @constCast("test"), .effort = .auto, .fast_mode = false },
        });
        saved.deinit(alloc);
    }
    const owner = @import("../subagent/child_state.zig").Store{ .sessions = &store, .parent_id = "parent" };
    try owner.markChildSession(alloc, "owned-child");

    const Capture = @import("connection_capture.zig").Capture;
    var capture = Capture.init(alloc);
    defer capture.deinit();
    var desktop: host_mod.Connection = .{ .id = 1, .info = .{ .kind = .desktop, .reirin = true }, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    defer registry.disconnected(&desktop);
    registry.message(&desktop, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"_reirin/session/list\",\"params\":{}}");
    const response = try acpRoutingResponse(&capture, 1);
    defer response.deinit();
    const rows = (try acpRoutingResult(response.value)).object.get("sessions").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("parent", rows[0].object.get("session_id").?.string);
}

test "registry list attach and completion defer native blob backing until image import" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try home.tmp.dir.createDir(io_mod.getIo(), ".reirin", io_mod.private_dir_permissions);
    const settings_json = "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:1/v1\",\"auth\":{\"type\":\"none\"}}},\"model\":\"local/acp-routing\"}";
    try home.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".reirin/settings.json", .data = settings_json });
    var gateway = @import("../agent/runtime/tests/support.zig").FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var cfg = acpRoutingConfig(home.home, &gateway);
    cfg.workspace_root_override = home.root;
    var registry = try Registry.init(alloc, cfg);
    defer registry.deinit();
    const Capture = @import("connection_capture.zig").Capture;
    var capture = Capture.init(alloc);
    defer capture.deinit();
    var plain: host_mod.Connection = .{ .id = 95, .info = .{ .kind = .acp }, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    defer registry.disconnected(&plain);
    registry.message(&plain, "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"session/list\",\"params\":{}}");
    const listed = try acpRoutingResponse(&capture, 10);
    defer listed.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try acpRoutingResult(listed.value)).object.get("sessions").?.array.items.len);
    var profile = try home.tmp.dir.openDir(io_mod.getIo(), ".reirin", .{ .iterate = true });
    defer profile.close(io_mod.getIo());
    var entries = profile.iterate();
    const only = (try entries.next(io_mod.getIo())) orelse return error.MissingProviderSettings;
    try std.testing.expectEqualStrings("settings.json", only.name);
    try std.testing.expect((try entries.next(io_mod.getIo())) == null);
    const create = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = @as(i64, 11), .method = "session/new", .params = .{ .cwd = home.root, .mcpServers = &.{} } }, .{});
    defer alloc.free(create);
    registry.message(&plain, create);
    const created = try acpRoutingResponse(&capture, 11);
    defer created.deinit();
    const id = try acpRoutingSessionId(created.value);
    var meta: host_mod.Connection = .{ .id = 96, .info = .{ .kind = .desktop, .reirin = true }, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    defer registry.disconnected(&meta);
    const attach = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = @as(i64, 12), .method = "_reirin/session/attach", .params = .{ .workspace_root = home.root, .session_id = id } }, .{});
    defer alloc.free(attach);
    registry.message(&meta, attach);
    const attached = try acpRoutingResponse(&capture, 12);
    defer attached.deinit();
    _ = try acpRoutingResult(attached.value);
    const complete = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = @as(i64, 13), .method = "_reirin/complete", .params = .{ .session_id = id, .kind = "command", .query = "/" } }, .{});
    defer alloc.free(complete);
    registry.message(&meta, complete);
    const completed = try acpRoutingResponse(&capture, 13);
    defer completed.deinit();
    _ = try acpRoutingResult(completed.value);
    try std.testing.expectError(error.FileNotFound, profile.openDir(io_mod.getIo(), "daemon", .{}));
    const settings_after = try profile.readFileAlloc(io_mod.getIo(), "settings.json", alloc, .unlimited);
    defer alloc.free(settings_after);
    try std.testing.expectEqualStrings(settings_json, settings_after);
    const image = try registry.blobs.importImage("image/png", null, "first image");
    var data = try registry.blobs.getVerified(alloc, image.blob_id);
    defer data.deinit(alloc);
    try std.testing.expectEqualStrings("first image", data.bytes);
    var backing = try profile.openDir(io_mod.getIo(), "daemon/blobs", .{});
    defer backing.close(io_mod.getIo());
}

test "ACP routing validates stale targets against the connections active session" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = @import("../agent/runtime/tests/support.zig").FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var registry = try Registry.init(alloc, acpRoutingConfig(home.home, &gateway));
    defer registry.deinit();
    const Capture = @import("connection_capture.zig").Capture;
    var capture = Capture.init(alloc);
    defer capture.deinit();
    var connection: host_mod.Connection = .{ .id = 93, .info = .{ .kind = .acp }, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    defer registry.disconnected(&connection);
    const create = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = @as(i64, 1), .method = "session/new", .params = .{ .cwd = home.root, .mcpServers = &.{} } }, .{});
    defer alloc.free(create);
    registry.message(&connection, create);
    const first = try acpRoutingResponse(&capture, 1);
    defer first.deinit();
    const stale = try acpRoutingSessionId(first.value);
    registry.message(&connection, create);
    const second = try acpRoutingResponse(&capture, 1);
    defer second.deinit();
    const active_id = try acpRoutingSessionId(second.value);
    try std.testing.expect(!std.mem.eql(u8, stale, active_id));
    for ([_][]const u8{ "session/prompt", "session/set_mode", "session/set_config_option", "session/cancel", "session/close" }) |method| {
        const request = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = @as(i64, 2), .method = method, .params = .{ .sessionId = stale, .modeId = "code", .configId = "mode", .value = "code", .prompt = &.{.{ .type = "text", .text = "not executed" }} } }, .{});
        defer alloc.free(request);
        registry.message(&connection, request);
        try expectAcpRoutingError(&capture, 2, -32602, "Session is not active");
        try std.testing.expectEqualStrings(active_id, registry.sessionFor(connection.id, null).?.id());
    }
    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
}

test "ACP routing guards list config and second prompt while a hosted prompt is active" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = @import("../agent/runtime/tests/support.zig").FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var registry = try Registry.init(alloc, acpRoutingConfig(home.home, &gateway));
    defer registry.deinit();
    const Capture = @import("connection_capture.zig").Capture;
    var capture = Capture.init(alloc);
    defer capture.deinit();
    var connection: host_mod.Connection = .{ .id = 94, .info = .{ .kind = .acp }, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    defer registry.disconnected(&connection);
    const create = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = @as(i64, 1), .method = "session/new", .params = .{ .cwd = home.root, .mcpServers = &.{} } }, .{});
    defer alloc.free(create);
    registry.message(&connection, create);
    const created = try acpRoutingResponse(&capture, 1);
    defer created.deinit();
    const id = try acpRoutingSessionId(created.value);
    const prompt = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = @as(i64, 2), .method = "session/prompt", .params = .{ .sessionId = id, .prompt = &.{.{ .type = "text", .text = "held before provider execution" }} } }, .{});
    defer alloc.free(prompt);
    registry.message(&connection, prompt);
    const session = registry.sessionFor(connection.id, null).?;
    try std.testing.expect(session.backgrounds.foreground() != null);
    try std.testing.expect(session.running.load(.acquire));
    for ([_][]const u8{ "session/list", "session/set_config_option", "session/prompt" }) |method| {
        const request = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = @as(i64, 3), .method = method, .params = .{ .sessionId = id, .configId = "model", .value = "not-selected", .prompt = &.{.{ .type = "text", .text = "not admitted" }} } }, .{});
        defer alloc.free(request);
        registry.message(&connection, request);
        try expectAcpRoutingError(&capture, 3, -32600, "Prompt already in progress");
    }
    const cancel = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = @as(i64, 4), .method = "session/cancel", .params = .{ .sessionId = id } }, .{});
    defer alloc.free(cancel);
    registry.message(&connection, cancel);
    const cancelled = try acpRoutingResponse(&capture, 4);
    defer cancelled.deinit();
    try std.testing.expect((try acpRoutingResult(cancelled.value)) == .null);
    try std.testing.expectEqual(@as(usize, 1), session.backgrounds.roots.items.len);
    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
}

test "registry a delayed submit of a consumed revision beats a running root" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = @import("../agent/runtime/tests/support.zig").FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var registry = try Registry.init(alloc, acpRoutingConfig(home.home, &gateway));
    defer registry.deinit();
    const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    const store = &host.drafts.?;
    const revision = try store.update(0, "send exactly once", &.{}, &.{}, null, null);

    // Both submitters hold the same revision. Schedule the loser's admission
    // preflight after the winner has atomically consumed it and started a root.
    try registry.submitPreparedRevision(alloc, host, revision, "prompt", 1, null);
    try std.testing.expect(host.running.load(.acquire));
    try std.testing.expectError(error.SubmissionAlreadyConsumed, registry.submitPreparedRevision(alloc, host, revision, "prompt", 2, null));
    try std.testing.expectEqual(@as(usize, 1), host.backgrounds.roots.items.len);
    var snapshot = try store.snapshot(alloc);
    defer snapshot.deinit();
    try std.testing.expectEqual(revision + 1, snapshot.draft.revision);
    try std.testing.expectEqualStrings("", snapshot.draft.text);
}

test "registry session-scoped routes require the connection to be attached" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = @import("../agent/runtime/tests/support.zig").FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var registry = try Registry.init(alloc, acpRoutingConfig(home.home, &gateway));
    defer registry.deinit();
    const Capture = @import("connection_capture.zig").Capture;
    var capture = Capture.init(alloc);
    defer capture.deinit();
    var owner: host_mod.Connection = .{ .id = 201, .info = .{ .kind = .desktop, .reirin = true }, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    defer registry.disconnected(&owner);
    var stale: host_mod.Connection = .{ .id = 202, .info = .{ .kind = .desktop, .reirin = true }, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    defer registry.disconnected(&stale);
    var subscriber: host_mod.Connection = .{ .id = 203, .info = .{ .kind = .desktop, .reirin = true }, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    defer registry.disconnected(&subscriber);
    const session = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    const id = session.id();
    _ = try registry.attach(id, sessionConnection(&owner));
    _ = try registry.attach(id, sessionConnection(&stale));
    registry.detach(id, stale.id);
    var payload = try std.json.parseFromSlice(std.json.Value, alloc, "{\"prompt\":\"Allow?\"}", .{});
    defer payload.deinit();
    const interaction_id = try session.interactions.open(.{ .kind = .confirm, .title = .{ .literal = "Allow?" }, .payload = payload.value });
    const trace = try registry.blobs.importBytesForOwner(.{ .session_id = id, .entity_id = "trace", .lifetime = .until_park }, "text/plain", null, "private trace");
    var request_id: i64 = 1;
    for ([_]*host_mod.Connection{ &stale, &subscriber }) |foreign| {
        const respond_request = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = request_id, .method = "_reirin/interaction/respond", .params = .{ .session_id = id, .interaction_id = interaction_id, .value = .{ .confirmed = true } } }, .{});
        defer alloc.free(respond_request);
        registry.message(foreign, respond_request);
        const rejected = try acpRoutingResponse(&capture, request_id);
        defer rejected.deinit();
        const failure = rejected.value.object.get("error") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("session_not_found", failure.object.get("data").?.object.get("code").?.string);
        try std.testing.expectEqual(@as(usize, 1), session.interactions.pendingCount());
        request_id += 1;
        const get_request = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = request_id, .method = "_reirin/blob/get", .params = .{ .blob_id = trace.blob_id, .offset = 0, .length = 64 } }, .{});
        defer alloc.free(get_request);
        registry.message(foreign, get_request);
        const hidden = try acpRoutingResponse(&capture, request_id);
        defer hidden.deinit();
        try std.testing.expect(hidden.value.object.get("error") != null);
        request_id += 1;
    }
    const get_request = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = request_id, .method = "_reirin/blob/get", .params = .{ .blob_id = trace.blob_id, .offset = 0, .length = 64 } }, .{});
    defer alloc.free(get_request);
    registry.message(&owner, get_request);
    const visible = try acpRoutingResponse(&capture, request_id);
    defer visible.deinit();
    try std.testing.expectEqualStrings("cHJpdmF0ZSB0cmFjZQ==", (try acpRoutingResult(visible.value)).object.get("data_b64").?.string);
    request_id += 1;
    const respond_request = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = request_id, .method = "_reirin/interaction/respond", .params = .{ .session_id = id, .interaction_id = interaction_id, .value = .{ .confirmed = true } } }, .{});
    defer alloc.free(respond_request);
    registry.message(&owner, respond_request);
    const answered = try acpRoutingResponse(&capture, request_id);
    defer answered.deinit();
    _ = try acpRoutingResult(answered.value);
    try std.testing.expectEqual(@as(usize, 0), session.interactions.pendingCount());
}

test "session connection forwards prepared transport ownership without sending" {
    const Capture = @import("connection_capture.zig").Capture;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var capture = Capture.init(failing.allocator());
    defer capture.deinit();
    var connection: host_mod.Connection = .{ .id = 42, .info = .{ .locale = "ja" }, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    const session = sessionConnection(&connection);
    try std.testing.expectEqual(connection.id, session.id);
    try std.testing.expectEqual(i18n.Locale.ja, session.locale);
    var first = try session.prepare_fn(session.ctx, "first\r\n");
    defer first.deinit();
    var aborted = try session.prepare_fn(session.ctx, "aborted\n");
    defer aborted.deinit();
    var last = try session.prepare_fn(session.ctx, "last\n");
    defer last.deinit();
    try std.testing.expect(first == .frame);
    try std.testing.expect(first.frame.ctx == @as(*anyopaque, &capture));
    try std.testing.expect(capture.queue.tryNext() == null);
    try std.testing.expectEqual(@as(usize, 16), capture.queue.queuedBytes());
    failing.fail_index = failing.alloc_index;
    aborted.deinit();
    first.commit();
    last.commit();
    for ([_][]const u8{ "first", "last" }) |expected| {
        const frame = capture.queue.tryNext() orelse return error.MissingPreparedFrame;
        defer capture.queue.finish(frame);
        try std.testing.expectEqualStrings(expected, frame.bytes);
    }
    try std.testing.expect(capture.queue.tryNext() == null);
    try std.testing.expectEqual(@as(usize, 0), capture.queue.queuedBytes());
}

test "registry parks only after five idle minutes and never while retained" {
    try std.testing.expect(!shouldPark(.{}, null, park_after_ms));
    try std.testing.expect(!shouldPark(.{}, 100, 100 + park_after_ms - 1));
    try std.testing.expect(shouldPark(.{}, 100, 100 + park_after_ms));
    try std.testing.expect(!shouldPark(.{ .attached = 1 }, 100, 100 + park_after_ms));
    try std.testing.expect(!shouldPark(.{ .turns = 1 }, 100, 100 + park_after_ms));
    try std.testing.expect(!shouldPark(.{ .background = 1 }, 100, 100 + park_after_ms));
    try std.testing.expect(!shouldPark(.{ .interactions = 1 }, 100, 100 + park_after_ms));
    try std.testing.expect(!shouldPark(.{}, 100, 99));
}

test "registry preserves session_busy mapping for an external writer" {
    try std.testing.expectEqualStrings("session_busy", errorCode(error.SessionBusy));
    try std.testing.expectEqualStrings("session_busy", errorCode(error.LockBusy));
    try std.testing.expectEqualStrings("session_not_found", errorCode(error.SessionNotFound));
}

test "registry rejects unknown extension methods and names unreadable and internal failures" {
    const alloc = std.testing.allocator;
    var registry: Registry = .{ .alloc = alloc, .cfg = host_mod.defaultConfig(), .blobs = queries.BlobStore.init(alloc) };
    defer registry.deinit();
    const Capture = @import("connection_capture.zig").Capture;
    var capture = Capture.init(alloc);
    defer capture.deinit();
    for ([_]host_mod.ClientInfo{ .{ .kind = .acp }, .{ .kind = .desktop, .reirin = true } }, [_]u64{ 93, 94 }) |info, id| {
        var connection: host_mod.Connection = .{ .id = id, .info = info, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
        registry.message(&connection, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"_reirin/zzz\",\"params\":{}}");
        const response = try acpRoutingResponse(&capture, 3);
        defer response.deinit();
        const failure = response.value.object.get("error").?.object;
        try std.testing.expectEqual(@as(i64, jsonrpc.ErrorCode.method_not_found), failure.get("code").?.integer);
        try std.testing.expectEqualStrings("method_not_found", failure.get("data").?.object.get("code").?.string);
    }
    for ([_]anyerror{ error.InvalidSessionFormat, error.InvalidSessionMetadata, error.UnsupportedSessionSchema, error.InvalidConversationFrame }) |err| {
        try std.testing.expectEqualStrings("session_unreadable", errorCode(err));
    }
    var connection: host_mod.Connection = .{ .id = 95, .info = .{ .kind = .desktop, .reirin = true }, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    try registry.sendError(&connection, .{ .integer = 4 }, error.NoSpaceLeft, null);
    const internal = try acpRoutingResponse(&capture, 4);
    defer internal.deinit();
    const failure = internal.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("NoSpaceLeft", failure.get("data").?.object.get("detail").?.string);
}

test "registry blob backing follows a symlinked HOME to its canonical profile" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "home", io_mod.private_dir_permissions);
    tmp.dir.symLink(io_mod.getIo(), "home", "linked", .{ .is_directory = true }) catch |err| {
        if (err == error.AccessDenied or err == error.FileSystem) return @import("test_tier").skip(.platform_unsupported, "filesystem does not permit symlinks");
        return err;
    };
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const linked = try std.fs.path.join(alloc, &.{ root, "linked" });
    defer alloc.free(linked);
    var cfg = host_mod.defaultConfig();
    cfg.home_override = linked;
    var registry = try Registry.init(alloc, cfg);
    defer registry.deinit();
    const ref = try registry.blobs.importImage("image/png", null, "linked home bytes");
    var owner_update = try registry.blobs.prepareOwner(.{ .session_id = "session-a", .entity_id = "draft" }, &.{ref});
    defer owner_update.deinit();
    try owner_update.finish(null);
    var backing = try tmp.dir.openDir(io_mod.getIo(), "home/.reirin/daemon/blobs", .{});
    backing.close(io_mod.getIo());
}

test "connection configure validates atomically and owns reusable defaults" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var cfg = host_mod.defaultConfig();
    cfg.home_override = home;
    var registry = try Registry.init(alloc, cfg);
    defer registry.deinit();
    const Capture = @import("connection_capture.zig").Capture;
    var capture = Capture.init(alloc);
    defer capture.deinit();
    var connection = host_mod.Connection{ .id = 41, .info = .{}, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    for ([_][]const u8{
        "{}",
        "{\"environment\":[]}",
        "{\"environment\":{\"KEY\":false}}",
        "{\"environment\":{},\"model\":7}",
        "{\"environment\":{},\"model\":\"\"}",
        "{\"environment\":{},\"log_file\":\"relative.jsonl\"}",
        "{\"environment\":{},\"context_limits\":{\"unknown\":1}}",
        "{\"environment\":{},\"context_limits\":{\"skill_chunk_bytes\":-1}}",
        "{\"environment\":{},\"additional_workspace_dirs\":[\"relative\"]}",
        "{\"environment\":{},\"no_additional_dirs\":\"true\"}",
        "{\"environment\":{},\"locale\":\"bad\"}",
        "{\"environment\":{},\"launch\":false}",
        "{\"environment\":{},\"launch\":{\"effort\":\"not an effort\"}}",
        "{\"environment\":{},\"launch\":{\"fast\":\"true\"}}",
        "{\"environment\":{},\"model\":\"first\",\"launch\":{\"model\":\"different\"}}",
    }) |json| {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        registry.configureConnection(&connection, parsed.value) catch |err| {
            try std.testing.expect(err == error.InvalidParams or err == error.InvalidEnvironment);
            try std.testing.expectEqual(@as(usize, 0), registry.connection_configs.count());
            continue;
        };
        return error.AcceptedInvalidConnectionConfiguration;
    }
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"environment\":{\"PATH\":\"/client/bin\",\"EXAMPLE_LABEL\":\"connection-default\"},\"model\":\"provider/flag-model\",\"launch\":{\"model\":\"provider/flag-model\",\"fast\":false,\"language\":\"ja\",\"effort\":\"high\"},\"log_file\":\"/tmp/configure-test.jsonl\",\"context_limits\":{\"skill_chunk_bytes\":42,\"mcp_description_bytes\":\"off\"},\"additional_workspace_dirs\":[\"/tmp\"],\"no_additional_dirs\":true,\"locale\":\"ja\"}", .{});
        defer parsed.deinit();
        try registry.configureConnection(&connection, parsed.value);
        try std.testing.expectError(error.InvalidParams, registry.configureConnection(&connection, parsed.value));
    }
    try std.testing.expectEqualStrings("ja", connection.info.locale.?);
    const params = try std.json.parseFromSlice(std.json.Value, alloc, "{}", .{});
    defer params.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const first = try registry.openOptions(arena.allocator(), &connection, params.value, home);
    const second = try registry.openOptions(arena.allocator(), &connection, params.value, home);
    try std.testing.expectEqualStrings("provider/flag-model", first.model.?);
    try std.testing.expectEqualStrings("/client/bin", first.environment.?.get("PATH").?);
    try std.testing.expectEqualStrings("connection-default", second.environment.?.get("EXAMPLE_LABEL").?);
    try std.testing.expectEqualStrings("/tmp/configure-test.jsonl", first.log_file.?);
    try std.testing.expectEqual(@as(usize, 2), first.context_limit_overrides.?.len);
    try std.testing.expectEqualStrings("/tmp", first.additional_directories.?[0]);
    try std.testing.expect(first.saved_directories_suppressed.?);
    try std.testing.expectEqualStrings("provider/flag-model", first.launch.?.model.?);
    try std.testing.expectEqual(@as(?bool, false), first.launch.?.fast);
    const overrides = try std.json.parseFromSlice(std.json.Value, alloc, "{\"environment\":{},\"model\":\"per-create-model\"}", .{});
    defer overrides.deinit();
    const explicit = try registry.openOptions(arena.allocator(), &connection, overrides.value, home);
    try std.testing.expectEqual(@as(usize, 0), explicit.environment.?.count());
    try std.testing.expectEqualStrings("per-create-model", explicit.model.?);
    // Empty per-create environments do not erase the reusable connection map.
    const third = try registry.openOptions(arena.allocator(), &connection, params.value, home);
    try std.testing.expectEqualStrings("connection-default", third.environment.?.get("EXAMPLE_LABEL").?);
    connection.info.remote_origin = "remote";
    const remote = try registry.openOptions(arena.allocator(), &connection, params.value, home);
    if (io_mod.getenv("EXAMPLE_LABEL")) |expected| {
        try std.testing.expectEqualStrings(expected, remote.environment.?.get("EXAMPLE_LABEL").?);
    } else try std.testing.expect(remote.environment.?.get("EXAMPLE_LABEL") == null);
    registry.disconnected(&connection);
    try std.testing.expectEqual(@as(usize, 0), registry.connection_configs.count());
    try std.testing.expectEqualStrings("connection-default", first.environment.?.get("EXAMPLE_LABEL").?);
    try std.testing.expectEqualStrings("/tmp/configure-test.jsonl", first.log_file.?);
}

const DraftAdmissionCase = struct {
    const Fault = enum { none, before_rename, after_rename };
    const fifo = @import("../shared/outbound_fifo.zig");
    const Capture = struct {
        outbound: fifo.Queue,
        successes: usize = 0,
        errors: usize = 0,
        warnings: usize = 0,
        warning_text_matches: bool = true,

        fn prepare(raw: *anyopaque, line: []const u8) host_mod.SendError!@import("../shared/prepared_send.zig").PreparedSend {
            const self: *Capture = @ptrCast(@alignCast(raw));
            const frame = self.outbound.prepare(line) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Closed, error.Overflow => {
                    self.outbound.close(true);
                    return .disconnected;
                },
            };
            return .{ .frame = .{ .ctx = raw, .token = frame, .commit_fn = commitFrame, .discard_fn = discardFrame } };
        }

        fn sessionPrepare(raw: ?*anyopaque, line: []const u8) !@import("../shared/prepared_send.zig").PreparedSend {
            return prepare(raw.?, line);
        }

        fn commitFrame(raw: *anyopaque, token: *anyopaque) void {
            const self: *Capture = @ptrCast(@alignCast(raw));
            _ = self.outbound.commit(@ptrCast(@alignCast(token)));
        }

        fn discardFrame(raw: *anyopaque, token: *anyopaque) void {
            const self: *Capture = @ptrCast(@alignCast(raw));
            self.outbound.discard(@ptrCast(@alignCast(token)));
        }

        fn drain(self: *Capture) !void {
            while (self.outbound.tryNext()) |frame| {
                defer self.outbound.finish(frame);
                try self.record(frame.bytes);
            }
        }

        fn send(raw: *anyopaque, line: []const u8) host_mod.SendError!void {
            const self: *Capture = @ptrCast(@alignCast(raw));
            self.outbound.push(line) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Closed, error.Overflow => {
                    self.outbound.close(true);
                    return error.Disconnected;
                },
            };
        }

        fn record(self: *Capture, line: []const u8) !void {
            const parsed = std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{}) catch return error.WriteFailed;
            defer parsed.deinit();
            if (parsed.value != .object) return error.WriteFailed;
            if (parsed.value.object.get("id")) |id| {
                if (id == .integer and id.integer == 55) {
                    if (parsed.value.object.contains("result")) self.successes += 1;
                    if (parsed.value.object.contains("error")) self.errors += 1;
                }
            }
            const params = parsed.value.object.get("params") orelse return;
            if (params != .object) return;
            if (isWarning(params)) {
                self.warnings += 1;
                const expected = errorText(errorCode(error.DurableReplacePostRenameFailed)).render(std.testing.allocator, .en) catch return error.OutOfMemory;
                defer std.testing.allocator.free(expected);
                const text = params.object.get("text");
                self.warning_text_matches = self.warning_text_matches and text != null and text.? == .string and std.mem.eql(u8, expected, text.?.string);
            }
        }

        fn sessionSend(raw: ?*anyopaque, line: []const u8) !void {
            try send(raw.?, line);
        }

        fn close(raw: *anyopaque) void {
            const self: *Capture = @ptrCast(@alignCast(raw));
            self.outbound.close(false);
        }
    };

    fn isWarning(value: std.json.Value) bool {
        if (value != .object) return false;
        const event_type = value.object.get("type") orelse return false;
        const level = value.object.get("level") orelse return false;
        const code = value.object.get("code") orelse return false;
        return event_type == .string and std.mem.eql(u8, event_type.string, "notice") and
            level == .string and std.mem.eql(u8, level.string, "warning") and
            code == .string and std.mem.eql(u8, code.string, errorCode(error.DurableReplacePostRenameFailed));
    }

    fn syncFile(raw: ?*anyopaque, file: std.Io.File) !void {
        const fault: *Fault = @ptrCast(@alignCast(raw.?));
        if (fault.* == .before_rename) return error.InjectedSyncFailure;
        try io_mod.syncFile(file);
    }

    fn syncDir(raw: ?*anyopaque, dir: std.Io.Dir) !void {
        const fault: *Fault = @ptrCast(@alignCast(raw.?));
        if (fault.* == .after_rename) return error.InjectedSyncFailure;
        try io_mod.syncVerifiedDir(dir);
    }

    fn runRoot(_: *anyopaque, _: *@import("background.zig").Root) !@import("background.zig").Result {
        return .{ .outcome = .completed };
    }

    fn destroyRoot(_: *anyopaque) void {}

    /// Fails only the real request, after creating a fully initialized host.
    /// Every allocator retained by admission uses the same failing boundary.
    fn run(fail_index: ?usize, mode: []const u8, durable: bool, injected: Fault) !bool {
        const alloc = std.testing.allocator;
        var home: @import("../shared/test_env.zig").LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        var gateway = @import("../agent/runtime/tests/support.zig").FakeGateway.init(alloc, &.{});
        defer gateway.deinit();
        var cfg = host_mod.defaultConfig();
        cfg.auth_mode = .host_managed;
        cfg.default_model = "draft-admission";
        cfg.home_override = home.home;
        cfg.provider_set = .{
            .host_bundle = .{ .agent_stream = gateway.provider() },
            .host_settings_json = "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:1/v1\",\"auth\":{\"type\":\"none\"}}},\"model\":\"local/draft-admission\"}",
        };
        cfg.allow_native_tools = false;
        cfg.allow_acp_mcp = false;
        cfg.minimal_kernel = true;
        cfg.cooperative = true;
        var failing = std.testing.FailingAllocator.init(alloc, .{});
        const owned = failing.allocator();
        var requester: Capture = .{ .outbound = fifo.Queue.init(owned, fifo.default_max_bytes) };
        defer requester.outbound.deinit();
        var observer: Capture = .{ .outbound = fifo.Queue.init(owned, fifo.default_max_bytes) };
        defer observer.outbound.deinit();
        var registry = try Registry.init(owned, cfg);
        defer registry.deinit();
        defer failing.fail_index = std.math.maxInt(usize);
        const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
        if (!durable) {
            host.drafts.?.deinit();
            host.drafts = drafts.Store.initMemory(owned);
        }
        try host.pollCommands();
        // SessionHost reads every root context as its ACP prompt.
        var context: acp.ActivePrompt = .{
            .state = &host.runtime,
            .alloc = alloc,
            .msg = .{ .method = "session/prompt" },
            .mode = "normal",
            .permission_mode = .ask,
            .received_ms = 0,
            .capture = @import("../agent/runtime/turn_capture.zig").TurnCapture.init(alloc),
        };
        defer context.capture.deinit();
        const prompt_mode = std.mem.eql(u8, mode, "prompt");
        if (!prompt_mode) {
            const root = try host.backgrounds.prepare(.{ .request = "existing root", .base_state = host.state().? });
            host.backgrounds.start(root, &context, runRoot, destroyRoot) catch |err| {
                host.backgrounds.discard(root);
                return err;
            };
            host.running.store(true, .release);
        }
        try host.pollCommands();
        _ = try registry.attach(host.id(), .{ .id = 751, .ctx = &requester, .send_fn = Capture.sessionSend, .prepare_fn = Capture.sessionPrepare });
        _ = try registry.attach(host.id(), .{ .id = 752, .ctx = &observer, .send_fn = Capture.sessionSend, .prepare_fn = Capture.sessionPrepare });
        var connection: host_mod.Connection = .{ .id = 751, .info = .{ .kind = .desktop, .reirin = true }, .ctx = &requester, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
        const store = &host.drafts.?;
        const revision = try store.update(0, "retain exact draft\n$review", &.{}, &.{"review"}, null, null);
        const original = store.current.draft;
        const original_bytes = if (store.dir) |*dir| try dir.dir.readFileAlloc(io_mod.getIo(), "draft.json", alloc, .unlimited) else null;
        defer if (original_bytes) |bytes| alloc.free(bytes);
        const sequence = host.events.last_seq;
        const original_events = try std.json.Stringify.valueAlloc(alloc, host.events.replay(0), .{});
        defer alloc.free(original_events);
        const original_model = try std.json.Stringify.valueAlloc(alloc, host.transcript.blocks.items, .{});
        defer alloc.free(original_model);
        const model_count = host.transcript.blocks.items.len;
        const root_count = host.backgrounds.roots.items.len;
        const follow_up_count = host.backgrounds.follow_ups.items.len;
        const queued_draft_count = host.queued_drafts.items.len;
        const foreground = host.backgrounds.foreground();
        const rich_count = if (foreground) |root| root.rich_steering.items.len else 0;
        var fault = injected;
        store.durable_ops = .{ .ctx = &fault, .sync_file = syncFile, .sync_dir = syncDir };
        const request = try std.json.Stringify.valueAlloc(alloc, .{
            .jsonrpc = "2.0",
            .id = @as(i64, 55),
            .method = "_reirin/turn/submit",
            .params = .{ .session_id = host.id(), .draft_revision = revision, .mode = mode },
        }, .{});
        defer alloc.free(request);
        if (fail_index) |index| failing.fail_index = try std.math.add(usize, failing.alloc_index, index);
        registry.message(&connection, request);
        failing.fail_index = std.math.maxInt(usize);
        try requester.drain();
        try observer.drain();
        try std.testing.expectEqual(@as(usize, 0), requester.outbound.queuedBytes());
        try std.testing.expectEqual(@as(usize, 0), observer.outbound.queuedBytes());

        const consumed = store.current.draft.revision == revision + 1;
        if (consumed) {
            try std.testing.expect(injected != .before_rename);
            try std.testing.expectEqual(@as(usize, 1), requester.successes);
            try std.testing.expectEqual(@as(usize, 0), requester.errors);
            try std.testing.expectEqualStrings("", store.current.draft.text);
            try std.testing.expectEqual(@as(usize, 0), store.current.draft.skills.len);
            if (prompt_mode) {
                try std.testing.expectEqual(root_count + 1, host.backgrounds.roots.items.len);
                try std.testing.expect(host.backgrounds.foreground() != null);
            } else {
                try std.testing.expectEqual(root_count, host.backgrounds.roots.items.len);
                try std.testing.expectEqual(model_count + 1, host.transcript.blocks.items.len);
                const card = host.transcript.blocks.items[host.transcript.blocks.items.len - 1];
                try std.testing.expectEqualStrings(mode, card.queued.?);
                // A live foreground takes skill drafts as rich steering, follow-ups included.
                try std.testing.expectEqual(follow_up_count, host.backgrounds.follow_ups.items.len);
                try std.testing.expectEqual(queued_draft_count, host.queued_drafts.items.len);
                try std.testing.expectEqual(rich_count + 1, foreground.?.rich_steering.items.len);
                try std.testing.expectEqual(std.mem.eql(u8, mode, "follow_up"), foreground.?.rich_steering.items[rich_count].follow_up);
            }
            if (injected == .after_rename) {
                try std.testing.expect(store.indeterminate);
                try std.testing.expectEqual(@as(usize, 1), requester.warnings);
                try std.testing.expectEqual(@as(usize, 1), observer.warnings);
                try std.testing.expect(requester.warning_text_matches and observer.warning_text_matches);
                const persisted_bytes = try store.dir.?.dir.readFileAlloc(io_mod.getIo(), "draft.json", alloc, .unlimited);
                defer alloc.free(persisted_bytes);
                const persisted = try std.json.parseFromSlice(drafts.Draft, alloc, persisted_bytes, .{});
                defer persisted.deinit();
                try std.testing.expectEqual(revision + 1, persisted.value.revision);
                try std.testing.expectEqualStrings("", persisted.value.text);
                try std.testing.expectError(error.DurableReplacePostRenameFailed, store.snapshot(alloc));
                const replay = host.events.replay(sequence);
                try std.testing.expect(replay == .events);
                var warnings: usize = 0;
                for (replay.events) |entry| if (isWarning(entry.event)) {
                    warnings += 1;
                };
                try std.testing.expectEqual(@as(usize, 1), warnings);
            } else {
                try std.testing.expect(!store.indeterminate);
                try std.testing.expectEqual(@as(usize, 0), requester.warnings);
            }
        } else {
            try std.testing.expectEqual(@as(usize, 0), requester.successes);
            if (injected == .before_rename) try std.testing.expectEqual(@as(usize, 1), requester.errors);
            try std.testing.expectEqual(@as(usize, 0), requester.warnings);
            try std.testing.expectEqual(@as(usize, 0), observer.warnings);
            try std.testing.expectEqual(original.revision, store.current.draft.revision);
            try std.testing.expect(original.text.ptr == store.current.draft.text.ptr);
            try std.testing.expectEqualStrings("retain exact draft\n$review", store.current.draft.text);
            try std.testing.expectEqualStrings("review", store.current.draft.skills[0]);
            try std.testing.expectEqual(sequence, host.events.last_seq);
            const after_events = try std.json.Stringify.valueAlloc(alloc, host.events.replay(0), .{});
            defer alloc.free(after_events);
            try std.testing.expectEqualStrings(original_events, after_events);
            const after_model = try std.json.Stringify.valueAlloc(alloc, host.transcript.blocks.items, .{});
            defer alloc.free(after_model);
            try std.testing.expectEqualStrings(original_model, after_model);
            try std.testing.expectEqual(root_count, host.backgrounds.roots.items.len);
            try std.testing.expectEqual(follow_up_count, host.backgrounds.follow_ups.items.len);
            try std.testing.expectEqual(queued_draft_count, host.queued_drafts.items.len);
            if (foreground) |root| try std.testing.expectEqual(rich_count, root.rich_steering.items.len);
            try std.testing.expect(!store.indeterminate);
            if (original_bytes) |before| {
                const after = try store.dir.?.dir.readFileAlloc(io_mod.getIo(), "draft.json", alloc, .unlimited);
                defer alloc.free(after);
                try std.testing.expectEqualSlices(u8, before, after);
            }
        }
        try std.testing.expect(consumed or failing.has_induced_failure or injected == .before_rename);
        return failing.has_induced_failure;
    }
};

test "registry prompt steer and follow-up consume iff admitted at every allocation index" {
    try @import("test_tier").requireSlow();
    // Sweep allocations, not filesystem flush latency. The adjacent IO fault
    // tests separately exercise both sides of the durable publication boundary.
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    for ([_]bool{ false, true }) |durable| {
        for ([_][]const u8{ "prompt", "steer", "follow_up" }) |mode| {
            var index: usize = 0;
            while (try DraftAdmissionCase.run(index, mode, durable, .none)) : (index += 1) {}
        }
    }
}

test "registry pre-rename IO failure admits nothing and preserves the exact draft" {
    try @import("test_tier").requireSlow();
    for ([_][]const u8{ "prompt", "steer", "follow_up" }) |mode| _ = try DraftAdmissionCase.run(null, mode, true, .before_rename);
}

test "registry post-rename sync uncertainty returns success and one replayable warning" {
    try @import("test_tier").requireSlow();
    for ([_][]const u8{ "prompt", "steer", "follow_up" }) |mode| _ = try DraftAdmissionCase.run(null, mode, true, .after_rename);
}

test "profile settings writes broadcast profile_changed once on the daemon event channel" {
    const alloc = std.testing.allocator;
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var cfg = host_mod.defaultConfig();
    cfg.home_override = home;
    var registry = try Registry.init(alloc, cfg);
    defer registry.deinit();
    const Events = struct {
        lines: std.ArrayList([]u8) = .empty,
        fn send(raw: *anyopaque, line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.lines.append(std.testing.allocator, std.testing.allocator.dupe(u8, line) catch unreachable) catch unreachable;
        }
    };
    var events: Events = .{};
    defer {
        for (events.lines.items) |line| alloc.free(line);
        events.lines.deinit(alloc);
    }
    registry.setDaemonEvents(&events, Events.send);
    const Capture = @import("connection_capture.zig").Capture;
    var capture = Capture.init(alloc);
    defer capture.deinit();
    var connection: host_mod.Connection = .{ .id = 51, .info = .{ .kind = .desktop, .reirin = true, .locale = "en" }, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    defer registry.disconnected(&connection);
    const cases = [_]struct { id: []const u8, value: []const u8, events: usize }{
        .{ .id = "language", .value = "zh", .events = 1 },
        .{ .id = "language", .value = "zh", .events = 1 },
        .{ .id = "theme", .value = "light", .events = 2 },
        .{ .id = "animations", .value = "subtle", .events = 3 },
    };
    for (cases, 1..) |case, request_id| {
        const line = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = @as(i64, @intCast(request_id)), .method = "_reirin/settings/set", .params = .{ .scope = "profile", .workspace_root = home, .id = case.id, .value = case.value } }, .{});
        defer alloc.free(line);
        registry.message(&connection, line);
        const response = try acpRoutingResponse(&capture, @intCast(request_id));
        defer response.deinit();
        _ = try acpRoutingResult(response.value);
        try std.testing.expectEqual(case.events, events.lines.items.len);
    }
    try std.testing.expectEqualStrings("{\"type\":\"profile_changed\",\"language\":\"zh\",\"animations\":\"full\",\"theme_hint\":\"auto\"}", events.lines.items[0]);
    try std.testing.expectEqualStrings("{\"type\":\"profile_changed\",\"language\":\"zh\",\"animations\":\"full\",\"theme_hint\":\"light\"}", events.lines.items[1]);
    try std.testing.expectEqualStrings("{\"type\":\"profile_changed\",\"language\":\"zh\",\"animations\":\"subtle\",\"theme_hint\":\"light\"}", events.lines.items[2]);
}

const RegistryOpenGate = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    target_kind: Registry.OpenHookKind,
    target_id: ?[]const u8,
    entered: bool = false,
    released: bool = false,
    hits: std.atomic.Value(usize) = .init(0),

    fn hook(raw: *anyopaque, kind: Registry.OpenHookKind, id: ?[]const u8) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (kind != self.target_kind) return;
        if (self.target_id) |expected| {
            if (id == null or !std.mem.eql(u8, id.?, expected)) return;
        }
        const count = self.hits.fetchAdd(1, .acq_rel);
        if (count != 0) return;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.entered = true;
        self.cond.broadcast(io_mod.getIo());
        while (!self.released) self.cond.waitUncancelable(io_mod.getIo(), &self.mutex);
    }

    fn waitEntered(self: *@This()) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        while (!self.entered) self.cond.waitUncancelable(io_mod.getIo(), &self.mutex);
    }

    fn releaseAll(self: *@This()) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        self.released = true;
        self.cond.broadcast(io_mod.getIo());
        self.mutex.unlock(io_mod.getIo());
    }
};

fn seedPersistedSession(alloc: Allocator, home: []const u8, workspace: []const u8, id: []const u8) !void {
    var store = try session_store.Store.initFromHome(alloc, home, workspace);
    defer store.deinit(alloc);
    var history = [_]@import("../session/session.zig").HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("Seed turn") },
        .assistant = @constCast("Ready"),
    } }};
    var saved = try store.startWritableSession(alloc, .{
        .id = @constCast(id),
        .origin_workspace_root = @constCast(workspace),
        .workspace_root = @constCast(workspace),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .history = &history,
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .preferences = .{ .model = @constCast("local/acp-routing"), .effort = .auto, .fast_mode = false },
    });
    saved.deinit(alloc);
}

test "registry load and park do not hold registry mutex across session IO" {
    const alloc = std.testing.allocator;
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try seedPersistedSession(alloc, home.home, home.root, "session-a");
    try seedPersistedSession(alloc, home.home, home.root, "session-b");
    var gateway = @import("../agent/runtime/tests/support.zig").FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var cfg = acpRoutingConfig(home.home, &gateway);
    cfg.workspace_root_override = home.root;
    var registry = try Registry.init(alloc, cfg);
    defer registry.deinit();
    const Capture = @import("connection_capture.zig").Capture;
    var capture = Capture.init(alloc);
    defer capture.deinit();
    var connection: host_mod.Connection = .{ .id = 77, .info = .{ .kind = .desktop, .reirin = true, .locale = "en" }, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    defer registry.disconnected(&connection);

    const LoadWorker = struct {
        registry: *Registry,
        session_id: []const u8,
        workspace_root: []const u8,
        environment: *const std.process.Environ.Map,
        result: anyerror!*session_host.SessionHost = error.NotStarted,

        fn run(self: *@This()) void {
            self.result = self.registry.load(.{
                .session_id = self.session_id,
                .workspace_root = self.workspace_root,
                .environment = self.environment,
            });
        }
    };

    var load_gate: RegistryOpenGate = .{ .target_kind = .load, .target_id = "session-a" };
    registry.open_unlocked_hook = .{ .ctx = &load_gate, .run = RegistryOpenGate.hook };
    defer registry.open_unlocked_hook = null;

    var worker_a: LoadWorker = .{
        .registry = &registry,
        .session_id = "session-a",
        .workspace_root = home.root,
        .environment = &home.environ,
    };
    const thread_a = try std.Thread.spawn(.{}, LoadWorker.run, .{&worker_a});
    var thread_a_joined = false;
    defer if (!thread_a_joined) {
        load_gate.releaseAll();
        thread_a.join();
    };
    load_gate.waitEntered();

    // While session-a is inside unlocked SessionHost.load, keepAlive,
    // connectionEnvironment, and loading another distinct session must all proceed.
    _ = registry.keepAlive();
    var env_arena = std.heap.ArenaAllocator.init(alloc);
    defer env_arena.deinit();
    _ = try registry.connectionEnvironment(env_arena.allocator(), &connection);
    const session_b = try registry.load(.{
        .session_id = "session-b",
        .workspace_root = home.root,
        .environment = &home.environ,
    });

    load_gate.releaseAll();
    thread_a.join();
    thread_a_joined = true;

    const session_a = try worker_a.result;
    try std.testing.expect(session_a != session_b);
    try std.testing.expectEqualStrings("session-a", session_a.id());
    try std.testing.expectEqualStrings("session-b", session_b.id());

    // Verify parkIdle also releases registry.mutex while calling session.park().
    const now_ms: i64 = 10_000 + park_after_ms;
    session_a.idle_since_ms = now_ms - park_after_ms;
    session_b.idle_since_ms = std.math.maxInt(i64);
    var park_gate: RegistryOpenGate = .{ .target_kind = .park, .target_id = "session-a" };
    registry.open_unlocked_hook = .{ .ctx = &park_gate, .run = RegistryOpenGate.hook };

    const ParkWorker = struct {
        registry: *Registry,
        now_ms: i64,
        result: anyerror!void = error.NotStarted,

        fn run(self: *@This()) void {
            self.result = self.registry.parkIdle(self.now_ms);
        }
    };
    var park_worker: ParkWorker = .{ .registry = &registry, .now_ms = now_ms };
    const park_thread = try std.Thread.spawn(.{}, ParkWorker.run, .{&park_worker});
    var park_joined = false;
    defer if (!park_joined) {
        park_gate.releaseAll();
        park_thread.join();
    };
    park_gate.waitEntered();

    _ = registry.keepAlive();
    _ = try registry.connectionEnvironment(env_arena.allocator(), &connection);

    park_gate.releaseAll();
    park_thread.join();
    park_joined = true;
    try park_worker.result;
    try std.testing.expect(session_a.state() == null);
    try std.testing.expect(session_b.state() != null);
}

test "registry concurrent load on same session_id shares one SessionHost without double-loading" {
    const alloc = std.testing.allocator;
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try seedPersistedSession(alloc, home.home, home.root, "shared-session");
    var gateway = @import("../agent/runtime/tests/support.zig").FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var cfg = acpRoutingConfig(home.home, &gateway);
    cfg.workspace_root_override = home.root;
    var registry = try Registry.init(alloc, cfg);
    defer registry.deinit();

    const ConcurrentLoader = struct {
        registry: *Registry,
        session_id: []const u8,
        workspace_root: []const u8,
        environment: *const std.process.Environ.Map,
        done: std.atomic.Value(bool) = .init(false),
        result: anyerror!*session_host.SessionHost = error.NotStarted,

        fn run(self: *@This()) void {
            self.result = self.registry.load(.{
                .session_id = self.session_id,
                .workspace_root = self.workspace_root,
                .environment = self.environment,
            });
            self.done.store(true, .release);
        }
    };

    var load_gate: RegistryOpenGate = .{ .target_kind = .load, .target_id = "shared-session" };
    registry.open_unlocked_hook = .{ .ctx = &load_gate, .run = RegistryOpenGate.hook };
    defer registry.open_unlocked_hook = null;
    var wait_load: std.Io.Event = .unset;
    registry.admission_wait_event = &wait_load;
    defer registry.admission_wait_event = null;

    var first: ConcurrentLoader = .{ .registry = &registry, .session_id = "shared-session", .workspace_root = home.root, .environment = &home.environ };
    var second: ConcurrentLoader = .{ .registry = &registry, .session_id = "shared-session", .workspace_root = home.root, .environment = &home.environ };
    const t1 = try std.Thread.spawn(.{}, ConcurrentLoader.run, .{&first});
    var t1_joined = false;
    defer if (!t1_joined) {
        load_gate.releaseAll();
        t1.join();
    };
    load_gate.waitEntered();

    const t2 = try std.Thread.spawn(.{}, ConcurrentLoader.run, .{&second});
    var t2_joined = false;
    defer if (!t2_joined) {
        load_gate.releaseAll();
        t2.join();
    };
    try wait_load.waitTimeout(io_mod.getIo(), .{ .duration = .{
        .clock = .awake,
        .raw = .fromMilliseconds(5_000),
    } });
    // Acquiring the mutex after wait_load proves t2 released it into admission_cond.
    registry.mutex.lockUncancelable(io_mod.getIo());
    registry.mutex.unlock(io_mod.getIo());
    try std.testing.expect(!second.done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), load_gate.hits.load(.acquire));

    load_gate.releaseAll();
    t1.join();
    t1_joined = true;
    t2.join();
    t2_joined = true;

    const loaded_first = try first.result;
    const loaded_second = try second.result;
    try std.testing.expect(loaded_first == loaded_second);
    try std.testing.expectEqual(@as(usize, 1), load_gate.hits.load(.acquire));

    // Park and verify concurrent reopen also deduplicates onto the same SessionHost.
    registry.admission_wait_event = null;
    registry.open_unlocked_hook = null;
    loaded_first.idle_since_ms = 1000;
    try registry.parkIdle(1000 + park_after_ms);
    try std.testing.expect(loaded_first.state() == null);

    var reopen_gate: RegistryOpenGate = .{ .target_kind = .reopen, .target_id = "shared-session" };
    registry.open_unlocked_hook = .{ .ctx = &reopen_gate, .run = RegistryOpenGate.hook };
    var wait_reopen: std.Io.Event = .unset;
    registry.admission_wait_event = &wait_reopen;

    var third: ConcurrentLoader = .{ .registry = &registry, .session_id = "shared-session", .workspace_root = home.root, .environment = &home.environ };
    var fourth: ConcurrentLoader = .{ .registry = &registry, .session_id = "shared-session", .workspace_root = home.root, .environment = &home.environ };
    const t3 = try std.Thread.spawn(.{}, ConcurrentLoader.run, .{&third});
    var t3_joined = false;
    defer if (!t3_joined) {
        reopen_gate.releaseAll();
        t3.join();
    };
    reopen_gate.waitEntered();

    const t4 = try std.Thread.spawn(.{}, ConcurrentLoader.run, .{&fourth});
    var t4_joined = false;
    defer if (!t4_joined) {
        reopen_gate.releaseAll();
        t4.join();
    };
    try wait_reopen.waitTimeout(io_mod.getIo(), .{ .duration = .{
        .clock = .awake,
        .raw = .fromMilliseconds(5_000),
    } });
    registry.mutex.lockUncancelable(io_mod.getIo());
    registry.mutex.unlock(io_mod.getIo());
    try std.testing.expect(!fourth.done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), reopen_gate.hits.load(.acquire));

    reopen_gate.releaseAll();
    t3.join();
    t3_joined = true;
    t4.join();
    t4_joined = true;

    const reopened_third = try third.result;
    const reopened_fourth = try fourth.result;
    try std.testing.expect(reopened_third == loaded_first);
    try std.testing.expect(reopened_fourth == loaded_first);
    try std.testing.expectEqual(@as(usize, 1), reopen_gate.hits.load(.acquire));
    try std.testing.expect(loaded_first.state() != null);
}

test "Registry unloads cold state on park, evicts removed entries, and bounds parked LRU" {
    const alloc = std.testing.allocator;
    const test_env = @import("../shared/test_env.zig");
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();

    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);

    var gateway = @import("../agent/runtime/tests/support.zig").FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var cfg = acpRoutingConfig(home.home, &gateway);
    cfg.workspace_root_override = home.root;
    cfg.cooperative = true;

    var registry = try Registry.init(alloc, cfg);
    defer registry.deinit();
    registry.max_parked_sessions = 2;

    // 1. Create and remove a session: teardown clears cold state immediately,
    //    and eviction frees the entry from registry.sessions.
    const removable = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    const removable_id = try alloc.dupe(u8, removable.id());
    defer alloc.free(removable_id);
    try removable.notice(.{ .literal = "before remove" }, "info", "test");
    try std.testing.expect(removable.events.last_seq > 0);
    try std.testing.expect(removable.transcript.blocks.items.len > 0);
    try registry.removeSession(removable);
    try std.testing.expect(removable.state() == null);
    try std.testing.expectEqual(@as(usize, 0), removable.events.len);
    try std.testing.expectEqual(@as(usize, 0), removable.transcript.blocks.items.len);
    try std.testing.expect(removable.drafts == null);
    registry.evictInactiveSessions();
    try std.testing.expectEqual(@as(usize, 0), registry.sessions.count());
    try std.testing.expect(!registry.sessions.contains(removable_id));

    // 2. Park 3 sessions with max_parked_sessions = 2:
    //    - parking clears events (preserving last_seq, advancing snapshot_watermark)
    //      and clears transcript blocks
    //    - LRU eviction destroys only the oldest parked entry while retaining the newest 2
    //    - reopening either retained or evicted session succeeds cleanly.
    var ids: [3][]u8 = undefined;
    var parked_seqs: [3]u64 = undefined;
    var created: usize = 0;
    defer for (ids[0..created]) |id| alloc.free(id);

    for (0..3) |i| {
        const session = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
        ids[i] = try alloc.dupe(u8, session.id());
        created += 1;
        try session.notice(.{ .literal = "cold unload check" }, "info", "test");
        parked_seqs[i] = session.events.last_seq;
        try std.testing.expect(parked_seqs[i] > 0);
        try std.testing.expect(session.transcript.blocks.items.len > 0);
        session.idle_since_ms = 1000;
        try registry.parkIdle(1000 + park_after_ms + @as(i64, @intCast(i)));
    }

    // Oldest parked session (ids[0]) was evicted; newest two remain parked & unloaded.
    try std.testing.expectEqual(@as(usize, 2), registry.sessions.count());
    try std.testing.expect(!registry.sessions.contains(ids[0]));
    try std.testing.expect(registry.sessions.contains(ids[1]));
    try std.testing.expect(registry.sessions.contains(ids[2]));

    const second_entry = registry.sessions.get(ids[1]).?;
    try std.testing.expect(second_entry.session.state() == null);
    try std.testing.expectEqual(@as(usize, 0), second_entry.session.events.len);
    try std.testing.expect(second_entry.session.events.last_seq >= parked_seqs[1]);
    try std.testing.expectEqual(second_entry.session.events.last_seq, second_entry.session.events.snapshot_watermark);
    try std.testing.expect(second_entry.session.events.replayRaw(0) == .snapshot);
    try std.testing.expectEqual(@as(usize, 0), second_entry.session.transcript.blocks.items.len);

    // Reopening both an evicted session and a retained parked session works cleanly.
    const reloaded_evicted = try registry.load(.{ .session_id = ids[0], .workspace_root = home.root, .environment = &home.environ });
    try std.testing.expect(reloaded_evicted.state() != null);
    const reloaded_retained = try registry.load(.{ .session_id = ids[1], .workspace_root = home.root, .environment = &home.environ });
    try std.testing.expect(reloaded_retained == second_entry.session);
    try std.testing.expect(reloaded_retained.state() != null);
}

test "Registry bounds hot detached sessions immediately by oldest idle timestamp" {
    const alloc = std.testing.allocator;
    const test_env = @import("../shared/test_env.zig");
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();

    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);

    var gateway = @import("../agent/runtime/tests/support.zig").FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var cfg = acpRoutingConfig(home.home, &gateway);
    cfg.workspace_root_override = home.root;
    cfg.cooperative = true;

    var registry = try Registry.init(alloc, cfg);
    defer registry.deinit();
    try std.testing.expectEqual(@as(usize, 2), registry.max_hot_detached_sessions);

    var sessions: [4]*session_host.SessionHost = undefined;
    for (0..4) |i| {
        sessions[i] = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
        sessions[i].idle_since_ms = 1_000 + @as(i64, @intCast(i * 100));
    }

    // Before park_after_ms elapses, oldest two detached sessions are parked so at most 2 remain hot.
    try registry.parkIdle(2_000);
    try std.testing.expect(sessions[0].state() == null);
    try std.testing.expect(sessions[1].state() == null);
    try std.testing.expect(sessions[2].state() != null);
    try std.testing.expect(sessions[3].state() != null);
}
