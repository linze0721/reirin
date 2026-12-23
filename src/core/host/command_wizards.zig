//! Session-owned asynchronous command wizards. The same state machines drive
//! native footer prompts and hosted broker requests; no terminal state is owned
//! here. Request arenas never own a worker, draft, or unanswered interaction.
const std = @import("std");
const host_mod = @import("session_host.zig");
const commands = @import("commands.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const interactions = @import("interactions.zig");
const i18n = @import("../i18n/i18n.zig");
const types = @import("../shared/types.zig");
const provider_runtime = @import("../app/provider_runtime.zig");
const provider_addition = @import("../app/provider_addition_runtime.zig");
const provider_set = @import("../providers/provider_set.zig");
const session_runtime = @import("../session/session.zig");
const context_contract = @import("../workspace/context_contract.zig");
const io_mod = @import("../shared/io.zig");
const startup_runtime = @import("startup.zig");
const engine = @import("engine/runtime.zig");
const Allocator = std.mem.Allocator;
const SessionHost = host_mod.SessionHost;

pub const State = struct {
    alloc: Allocator,
    host: *SessionHost,
    locale: i18n.Locale = .en,
    provider_selection: provider_runtime.Runtime,
    startup_admission: startup_runtime.Admission = .{},
    pending_auth_revision: ?u64 = null,
    session: *session_runtime.SessionRuntime,
    workspace_root: []const u8,
    context_enabled: bool,
    context_snapshot: *context_contract.GatheredContextSnapshot,
    root_turns: struct {
        host: *SessionHost,
        pub fn foregroundId(self: @This()) ?u64 {
            return if (self.host.running.load(.acquire)) self.host.turn_id else null;
        }
    },

    pub fn init(host: *SessionHost) !*State {
        const active_session = host.state() orelse return error.SessionNotFound;
        const self = try host.alloc.create(State);
        errdefer host.alloc.destroy(self);
        self.* = .{
            .alloc = host.alloc,
            .host = host,
            .provider_selection = provider_runtime.Runtime.init(host.alloc),
            .session = &active_session.session_rt,
            .workspace_root = active_session.workspace_root,
            .context_enabled = host.runtime.context_enabled,
            .context_snapshot = &host.runtime.context_snapshot,
            .root_turns = .{ .host = host },
        };
        errdefer self.provider_selection.deinit();
        // Startup already validated the profile; re-reading it here would turn
        // an unsafe profile path into a hard failure on every submission.
        self.provider_selection.definitions = try host.runtime.configured_providers.dupe(host.alloc);
        return self;
    }

    pub fn deinit(self: *State) void {
        self.startup_admission.deinit(self.alloc);
        self.provider_selection.deinit();
        self.alloc.destroy(self);
    }

    pub fn interactionBroker(self: *State) ?*interactions.Broker {
        return &self.host.interactions;
    }

    pub fn providerSet(self: *State) provider_set.Set {
        const registry = self.provider_selection.registrySnapshot();
        return .{ .definitions = registry.definitions };
    }

    pub fn rootSessionId(self: *State) ?[]const u8 {
        return self.host.id();
    }

    pub fn rootPermissionAuthority(self: *State, alloc: Allocator) !struct { rules: types.PermissionRuleSet } {
        const active_session = self.host.state() orelse return error.SessionNotFound;
        self.host.runtime.subagent_authority_mutex.lockUncancelable(@import("../shared/io.zig").getIo());
        defer self.host.runtime.subagent_authority_mutex.unlock(@import("../shared/io.zig").getIo());
        return .{ .rules = try types.dupePermissionRuleSet(alloc, active_session.permission_rules) };
    }

    pub fn writeDomainNotice(self: *State, notice: types.SemanticNotice, _: bool) !void {
        const level: []const u8 = switch (notice.tone) {
            .@"error" => "error",
            .warning => "warning",
            else => "info",
        };
        if (notice.body == .catalog and notice.body.catalog.catalog == .app_auth and
            std.mem.eql(u8, notice.body.catalog.id, "missing_configured_credential"))
        {
            if (@import("admission.zig").reusesMissingCredentialNotice(self.host)) return;
            return self.host.noticeWithVisibility(notice.body, level, notice.topic, notice.visibility);
        }
        try self.host.appNotice(notice.body, level, notice.topic, notice.visibility);
    }
};

fn get(host: *SessionHost) !*State {
    if (host.command_wizards) |state| return state;
    const state = try State.init(host);
    host.command_wizards = state;
    return state;
}

/// Serializes command mutation with root admission and the asynchronous collector.
pub fn execute(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, kind: command_specs.SlashKind, args: []const u8) !commands.Outcome {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    var binding = host.environment.bind();
    defer binding.deinit();
    _ = alloc;
    const state = try get(host);
    if (@import("admission.zig").active(host)) return error.SessionBusy;
    state.locale = locale;
    try pollLocked(host);
    // The root and modal services share credentials and policy. A wizard never
    // races an executing root or takes over another command's pending draft.
    if (host.running.load(.acquire)) return error.SessionBusy;
    switch (kind) {
        .provider => {
            if (!std.mem.eql(u8, args, "add")) return error.InvalidParams;
            try provider_addition.Runtime(State).start(state);
            if (state.provider_selection.addition_interaction.id) |id| return .{ .interaction = id };
        },
        else => return error.InvalidParams,
    }
    // A stored-account load, retro discovery, or retro run is a real background
    // job; its collector publishes the next interaction when it is ready.
    return .none;
}

/// Invoke periodically and after responding/cancelling a broker request.
pub fn poll(host: *SessionHost) !void {
    const continuation = blk: {
        host.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer host.dispatch_mutex.unlock(io_mod.getIo());
        var binding = host.environment.bind();
        defer binding.deinit();
        try pollLocked(host);
        const state = host.command_wizards orelse return;
        if (state.startup_admission.active()) return;
        if (state.startup_admission.cancelled) {
            state.pending_auth_revision = null;
            return;
        }
        const revision = state.pending_auth_revision orelse return;
        state.pending_auth_revision = null;
        break :blk revision;
    };
    host.resumeSubmission(continuation, "prompt") catch |err| {
        try host.publish(.{ .type = "notice", .level = "warning", .text = @errorName(err) });
    };
}

fn pollLocked(host: *SessionHost) !void {
    try startup_runtime.pollJobs(host);
    const state = host.command_wizards orelse return;
    try provider_addition.Runtime(State).collect(state);
    try state.startup_admission.collect(state);
}

pub fn active(host: *SessionHost) bool {
    const state = host.command_wizards orelse return false;
    return provider_addition.isActive(state) or state.startup_admission.active() or state.pending_auth_revision != null;
}

/// Called only after the host has its stable broker, draft and writable session.
pub fn startup(host: *SessionHost) !void {
    if (comptime @import("../hosts/target.zig").is_wasm) return;
    if (host.runtime.cfg.minimal_kernel or host.runtime.cfg.cooperative) return;
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    var binding = host.environment.bind();
    defer binding.deinit();
    try startupLocked(host);
}

/// Reopen already holds dispatch_mutex and its captured environment binding.
/// Startup leaves the composer accessible; prepareSubmission gates model access.
pub fn startupLocked(host: *SessionHost) !void {
    if (comptime @import("../hosts/target.zig").is_wasm) return;
    if (host.runtime.cfg.minimal_kernel or host.runtime.cfg.cooperative) return;
    try startup_runtime.startJobs(host);
    const current = host.state() orelse return error.SessionNotFound;
    if (host.runtime.cfg.auth_mode != .host_managed and current.provider.isSelected() and current.credential_source == null) {
        try host.notice(@import("../i18n/localized_text.zig").text(.app_auth, "missing_configured_credential"), "warning", "auth");
    }
}

/// Runs before correction/intent admission without consuming the draft.
/// Caller holds dispatch_mutex from draft validation through the busy check.
pub fn prepareSubmissionLocked(host: *SessionHost, revision: u64, mode: []const u8) !bool {
    const background = std.mem.eql(u8, mode, "background");
    if (!engine.supportsNativeAdmission(&host.runtime) or (!std.mem.eql(u8, mode, "prompt") and !background)) return true;
    var binding = host.environment.bind();
    defer binding.deinit();
    if (!background and host.running.load(.acquire)) return error.SessionBusy;
    const state = try get(host);
    if (state.startup_admission.active()) {
        state.pending_auth_revision = revision;
        return false;
    }
    if (provider_addition.isActive(state)) return error.InteractionPending;
    if (try state.startup_admission.ensure(state)) {
        state.pending_auth_revision = null;
        return true;
    }
    state.pending_auth_revision = if (state.startup_admission.active()) revision else null;
    return false;
}

/// Recovery owns an existing checkpoint, not a shared draft revision.
/// Caller holds dispatch_mutex and keeps the captured environment bound.
pub fn prepareRecoveryLocked(host: *SessionHost) !bool {
    if (!engine.supportsNativeAdmission(&host.runtime)) return true;
    try pollLocked(host);
    const state = try get(host);
    if (state.startup_admission.active() or state.startup_admission.cancelled) return false;
    if (provider_addition.isActive(state)) return false;
    return state.startup_admission.ensure(state);
}

pub fn cancelSubmission(host: *SessionHost) void {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    cancelSubmissionLocked(host);
}

/// Caller holds dispatch_mutex.
pub fn cancelSubmissionLocked(host: *SessionHost) void {
    const state = host.command_wizards orelse return;
    state.pending_auth_revision = null;
    state.startup_admission.pending.cancel();
    state.startup_admission.step = .idle;
    state.startup_admission.cancelled = true;
}

/// Caller holds dispatch_mutex, exactly as other model/provider mutations do.
pub fn switchProviderLocked(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, provider_id: []const u8, model: ?[]const u8) !commands.Outcome {
    var binding = host.environment.bind();
    defer binding.deinit();
    if (host.running.load(.acquire)) return error.SessionBusy;
    const state = try get(host);
    if (active(host)) return error.InteractionPending;
    const current = host.state() orelse return error.SessionNotFound;
    const localized = @import("../i18n/localized_text.zig");
    if (model == null and std.mem.eql(u8, current.provider.label(), provider_id) and (engine.selectCredentialForProvider(&host.runtime, current.provider) catch false)) {
        const text = localized.format(.app_auth, "already_using", &.{.{ .string = provider_id }});
        return .{ .text = try text.render(alloc, locale) };
    }
    state.locale = locale;
    try state.startup_admission.beginSwitch(state, provider_id, model);
    if (state.startup_admission.pending.id) |id| return .{ .interaction = id };
    if (state.startup_admission.active()) return .none;
    const text = localized.format(.app_auth, "switched", &.{ .{ .string = current.provider.label() }, .{ .string = current.model } });
    return .{ .text = try text.render(alloc, locale) };
}
