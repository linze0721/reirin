//! Session-owned command continuations. Callers serialize State access; the
//! authentication worker communicates only through its atomics.
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const i18n = @import("../i18n/i18n.zig");
const jsonrpc = @import("../shared/jsonrpc.zig");
const mcp_runtime = @import("../mcp/mcp_runtime.zig");
const mcp_auth = @import("../mcp/mcp_auth.zig");
const mcp_health = @import("../mcp/health.zig");
const url_opener = @import("../hosts/url_opener.zig");
const interactions = @import("interactions.zig");
const localized = @import("../i18n/localized_text.zig");
const Allocator = std.mem.Allocator;

pub const Pending = struct {
    interaction: interactions.PendingInteraction = .{},
    command: []u8,
    locale: i18n.Locale,

    pub fn deinit(self: *Pending, alloc: Allocator) void {
        self.interaction.cancel();
        alloc.free(self.command);
        self.* = undefined;
    }
};

pub const Authentication = struct {
    alloc: Allocator,
    host: *@import("session_host.zig").SessionHost,
    runtime: *mcp_runtime.McpRuntime,
    server_name: []u8,
    locale: i18n.Locale,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    started: bool = false,
    thread: ?std.Thread = null,
    result: ?(anyerror!mcp_auth.AuthenticationResult) = null,
    reconnect_error: ?anyerror = null,
    /// Set for authentication started by the `/mcp` menu: completion goes to
    /// that menu request instead of a transcript notice.
    menu: ?MenuTicket = null,

    pub fn start(host: *@import("session_host.zig").SessionHost, runtime: *mcp_runtime.McpRuntime, locale: i18n.Locale, name: []const u8) !*Authentication {
        const alloc = host.alloc;
        if (!runtime.acquireUse()) return error.McpRuntimeUnavailable;
        errdefer runtime.releaseUse();
        const self = try alloc.create(Authentication);
        errdefer alloc.destroy(self);
        self.* = .{ .alloc = alloc, .host = host, .runtime = runtime, .server_name = try alloc.dupe(u8, name), .locale = locale };
        errdefer alloc.free(self.server_name);
        if (comptime !@import("builtin").single_threaded) {
            if (!host.runtime.cfg.cooperative) {
                self.started = true;
                self.thread = try io_mod.spawnThread(.{}, run, .{self});
            }
        }
        return self;
    }

    pub fn run(self: *Authentication) void {
        var binding = self.host.environment.bind();
        defer binding.deinit();
        self.result = self.runtime.authenticateServerControlledLocalized(self.locale, self.server_name, null, openUrl, &self.cancel);
        if (self.result.?) |result| {
            if (result == .authenticated) self.runtime.reconnectAuthenticatedServer(self.server_name, &self.cancel) catch |err| {
                self.reconnect_error = err;
            };
        } else |_| {}
        self.done.store(true, .release);
        self.host.requestMaintenance();
    }

    /// `/mcp auth <name> --open` is the user's consent to open the browser, as
    /// in main; the loopback callback still verifies state and PKCE.
    fn openUrl(_: ?*anyopaque, alloc: Allocator, url: []const u8) !bool {
        return url_opener.native_opener.open(alloc, url);
    }

    pub fn deinit(self: *Authentication) void {
        self.cancel.store(true, .release);
        if (comptime !@import("builtin").single_threaded) {
            if (self.thread) |thread| thread.join();
        }
        if (self.result) |result| if (result) |value| {
            var owned = value;
            owned.deinit();
        } else |_| {};
        if (self.menu) |*ticket| ticket.deinit(self.alloc);
        self.runtime.releaseUse();
        self.alloc.free(self.server_name);
        self.alloc.destroy(self);
    }
};

/// A finished reload, as main reported it.
pub const ReloadOutcome = union(enum) {
    published: Published,
    /// A required server failed; the current runtime stays active.
    retained: localized.LocalizedText,

    pub const Published = struct {
        decision: mcp_health.StartupDecision,
        configured: usize,
        /// Configured names of servers that are neither ready nor optional-disabled.
        unavailable: [][]u8,
        /// Startup only: the servers that need attention.
        startup_notice: ?localized.LocalizedText = null,
    };

    /// Caller owns the result; `startup` also captures the startup notice.
    pub fn publish(alloc: Allocator, snapshot: mcp_health.Snapshot, startup: bool) !ReloadOutcome {
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |name| alloc.free(name);
            names.deinit(alloc);
        }
        for (snapshot.servers) |server| {
            if (server.connection == .ready or (server.connection == .disabled and !server.required)) continue;
            const name = try alloc.dupe(u8, server.configured_name);
            names.append(alloc, name) catch |err| {
                alloc.free(name);
                return err;
            };
        }
        const startup_notice = if (startup) try mcp_health.startupNoticeText(alloc, snapshot) else null;
        errdefer if (startup_notice) |text| text.deinit(alloc);
        const unavailable = try names.toOwnedSlice(alloc);
        return .{ .published = .{ .decision = mcp_health.startupDecision(snapshot.servers), .configured = snapshot.servers.len, .unavailable = unavailable, .startup_notice = startup_notice } };
    }

    pub fn deinit(self: ReloadOutcome, alloc: Allocator) void {
        switch (self) {
            .published => |published| {
                for (published.unavailable) |name| alloc.free(name);
                alloc.free(published.unavailable);
                if (published.startup_notice) |text| text.deinit(alloc);
            },
            .retained => |text| text.deinit(alloc),
        }
    }
};

/// Owns the immutable workspace input and every completion byte until poll
/// publishes it. The caller cancels and joins outside the dispatch lock.
pub const Reload = struct {
    alloc: Allocator,
    host: *@import("session_host.zig").SessionHost,
    workspace_root: []u8,
    authority_reduced: bool,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    started: bool = false,
    thread: ?std.Thread = null,
    result: ?ReloadOutcome = null,
    failure: ?anyerror = null,
    /// Set for reloads started by the `/mcp` menu: completion goes to that
    /// menu request instead of a transcript notice.
    menu: ?MenuTicket = null,
    /// Session startup's connect, as main's launch: it reports only servers
    /// that failed or need auth, never a "reloaded" line.
    startup: bool = false,

    pub fn prepare(host: *@import("session_host.zig").SessionHost, authority_reduced: bool) !*Reload {
        const active = host.state() orelse return error.SessionNotFound;
        const self = try host.alloc.create(Reload);
        errdefer host.alloc.destroy(self);
        self.* = .{ .alloc = host.alloc, .host = host, .workspace_root = try host.alloc.dupe(u8, active.workspace_root), .authority_reduced = authority_reduced };
        return self;
    }

    pub fn start(self: *Reload) !void {
        if (comptime @import("builtin").single_threaded) return;
        if (self.host.runtime.cfg.cooperative) return;
        return self.startWithSpawner(spawn);
    }

    pub fn startWithSpawner(self: *Reload, spawner: *const fn (*Reload) anyerror!std.Thread) !void {
        self.started = true;
        errdefer self.started = false;
        self.thread = try spawner(self);
    }

    fn spawn(self: *Reload) !std.Thread {
        return io_mod.spawnThread(.{}, run, .{self});
    }

    pub fn run(self: *Reload) void {
        var binding = self.host.environment.bind();
        defer binding.deinit();
        self.result = @import("command_extensions.zig").runReload(self) catch |err| result: {
            self.failure = err;
            break :result null;
        };
        self.done.store(true, .release);
        self.host.requestMaintenance();
    }

    pub fn deinit(self: *Reload) void {
        self.cancel.store(true, .release);
        if (comptime !@import("builtin").single_threaded) {
            if (self.thread) |thread| thread.join();
        }
        if (self.result) |result| result.deinit(self.alloc);
        if (self.menu) |*ticket| ticket.deinit(self.alloc);
        self.alloc.free(self.workspace_root);
        self.alloc.destroy(self);
    }
};

pub const ProjectTrust = struct {
    server_name: []u8,
    interaction: interactions.PendingInteraction = .{},

    pub fn deinit(self: *ProjectTrust, alloc: Allocator) void {
        self.interaction.cancel();
        alloc.free(self.server_name);
    }
};

pub const ResourceTemplate = struct {
    host: *@import("session_host.zig").SessionHost,
    server_name: []u8,
    uri_template: []u8,
    variables: [][]u8,
    interaction: interactions.PendingInteraction = .{},
    preview: ?@import("../mcp/feature_result.zig").Preview = null,
    phase: enum { arguments, reading, preview } = .arguments,
    resolved_uri: ?[]u8 = null,
    runtime: ?*mcp_runtime.McpRuntime = null,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    started: bool = false,
    thread: ?std.Thread = null,
    failure: ?anyerror = null,

    pub fn startRead(self: *ResourceTemplate) !void {
        const active = self.host.state() orelse return error.SessionNotFound;
        const runtime = active.mcp orelse return error.McpRuntimeUnavailable;
        if (!runtime.acquireUse()) return error.McpRuntimeUnavailable;
        self.runtime = runtime;
        errdefer {
            runtime.releaseUse();
            self.runtime = null;
        }
        self.started = true;
        errdefer self.started = false;
        if (comptime !@import("builtin").single_threaded) {
            if (!self.host.runtime.cfg.cooperative) {
                self.thread = try io_mod.spawnThread(.{}, run, .{self});
                return;
            }
        }
        self.run();
    }

    fn run(self: *ResourceTemplate) void {
        var binding = self.host.environment.bind();
        defer binding.deinit();
        self.perform() catch |err| {
            self.failure = err;
        };
        self.done.store(true, .release);
        self.host.requestMaintenance();
    }

    fn perform(self: *ResourceTemplate) !void {
        if (self.cancel.load(.acquire)) return error.Cancelled;
        const alloc = self.host.alloc;
        const result_mod = @import("../mcp/feature_result.zig");
        var result = try self.runtime.?.readResource(alloc, self.server_name, self.resolved_uri.?, .{ .cancel_flag = &self.cancel });
        defer result.deinit(alloc);
        if (self.cancel.load(.acquire)) return error.Cancelled;
        const raw = try result_mod.renderResourceReadForModel(alloc, result);
        defer alloc.free(raw);
        self.preview = try result_mod.Preview.init(alloc, "", raw);
    }

    pub fn joinRead(self: *ResourceTemplate) void {
        if (comptime !@import("builtin").single_threaded) {
            if (self.thread) |thread| {
                thread.join();
                self.thread = null;
            }
        }
        if (self.runtime) |runtime| {
            runtime.releaseUse();
            self.runtime = null;
        }
    }

    pub fn deinit(self: *ResourceTemplate, alloc: Allocator) void {
        self.cancel.store(true, .release);
        self.joinRead();
        self.interaction.cancel();
        if (self.preview) |*preview| preview.deinit(alloc);
        @import("../mcp/resource_template.zig").freeVariables(alloc, self.variables);
        alloc.free(self.server_name);
        alloc.free(self.uri_template);
        if (self.resolved_uri) |uri| alloc.free(uri);
    }
};

/// The `/mcp` menu request waiting for a configuration reload; the reload's
/// completion is its reply. Owns a string request id.
pub const MenuTicket = struct {
    connection_id: u64,
    request_id: jsonrpc.RequestId,
    locale: i18n.Locale,

    pub fn init(alloc: Allocator, connection_id: u64, request_id: jsonrpc.RequestId, locale: i18n.Locale) !MenuTicket {
        return .{ .connection_id = connection_id, .locale = locale, .request_id = switch (request_id) {
            .string => |text| .{ .string = try alloc.dupe(u8, text) },
            else => request_id,
        } };
    }

    pub fn deinit(self: *MenuTicket, alloc: Allocator) void {
        if (self.request_id == .string) alloc.free(self.request_id.string);
        self.* = undefined;
    }
};

/// Collects notices published while a menu action executes, so the action's
/// feedback stays in the menu rather than the transcript.
pub const Capture = struct {
    alloc: Allocator,
    locale: i18n.Locale,
    text: std.ArrayList(u8) = .empty,

    pub fn append(self: *Capture, value: localized.LocalizedText) !void {
        const rendered = try value.render(self.alloc, self.locale);
        defer self.alloc.free(rendered);
        if (self.text.items.len > 0) try self.text.append(self.alloc, '\n');
        try self.text.appendSlice(self.alloc, rendered);
    }

    pub fn deinit(self: *Capture) void {
        self.text.deinit(self.alloc);
    }
};

pub const State = struct {
    operation_mutex: std.Io.Mutex = .init,
    reload: ?*Reload = null,
    auto_trust: bool = false,
    /// Escape on the startup trust prompt; lasts until the last client leaves.
    trust_suppressed: bool = false,
    project_trust: ?ProjectTrust = null,
    resource_template: ?ResourceTemplate = null,
    pending: ?Pending = null,
    authentication: ?*Authentication = null,
    /// Set only while a menu action executes under operation_mutex.
    capture: ?*Capture = null,

    pub fn busy(self: *const State) bool {
        return self.pending != null or self.authentication != null or self.reload != null or self.project_trust != null or self.resource_template != null;
    }

    pub fn deinit(self: *State, alloc: Allocator) void {
        if (self.pending) |*pending| pending.deinit(alloc);
        if (self.project_trust) |*pending| pending.deinit(alloc);
        if (self.resource_template) |*pending| pending.deinit(alloc);
        if (self.authentication) |task| task.deinit();
        if (self.reload) |task| task.deinit();
        self.* = .{};
    }
};
