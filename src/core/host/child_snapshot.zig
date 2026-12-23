//! Parent-authorized child inspection. Readers never acquire session.lock or
//! attach to a child, and pending interactions never cross this boundary.
const std = @import("std");
const session_host = @import("session_host.zig");
const transcript = @import("transcript.zig");
const encode = @import("encode.zig");
const i18n = @import("../i18n/i18n.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");
const child_state = @import("../subagent/child_state.zig");
const tool_host = @import("../subagent/tool_host.zig");
const execution = @import("../subagent/execution.zig");
const domain = @import("../subagent/domain.zig");
const root_events = @import("../agent/root_turn_events.zig");
const permissions = @import("../permissions/permissions.zig");
const worker = @import("../agent/worker_runtime.zig");
const session_store = @import("../session/session_store.zig");
const display = @import("../session/session_display_metadata.zig");
const settings = @import("settings.zig");
const conversation_history = @import("conversation_history.zig");
const image_attachments = @import("../images/image_attachments.zig");
const Allocator = std.mem.Allocator;
const observer_capacity = 1024 * 1024;

/// Streams a localized SessionSnapshot and returns its cutoff. The registry
/// must first require an explicit parent attachment for this connection.
pub fn read(parent: *session_host.SessionHost, alloc: Allocator, locale: i18n.Locale, child_id: []const u8, writer: *std.Io.Writer) !u64 {
    domain.validateId(child_id) catch return error.InvalidParams;
    parent.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer parent.dispatch_mutex.unlock(io_mod.getIo());
    const active = parent.state() orelse return error.InvalidParams;
    const live_host = parent.runtime.dispatch_subagent_host;
    const sessions = if (live_host) |host| host.sessions else if (active.store) |*store| store else return error.InvalidParams;
    const authority: child_state.Store = if (live_host) |host| host.managed.state_store else .{ .sessions = sessions, .parent_id = parent.id() };
    var registry = authority.load(alloc) catch |err| switch (err) {
        error.SessionNotFound, error.FileNotFound => return error.InvalidParams,
        else => return err,
    };
    defer registry.deinit(alloc);
    const child = registry.findById(child_id) orelse return error.InvalidParams;
    if (!try authority.ownsChildSession(alloc, child_id)) return error.InvalidParams;
    if (live_host) |host| if (try host.readChildObservation(alloc, locale, child_id, writer)) |seq| return seq;
    const running = child.active != null and (child.phase == .queued or child.phase == .running or child.phase == .awaiting_approval);
    const mode = if (child.active) |work| work.permission_mode else active.permission_mode;
    return persisted(parent, alloc, locale, sessions, child_id, running, mode, if (live_host) |host| host.child_detail_revision.load(.acquire) else 0, try acknowledged(parent, alloc, sessions.workspace_root), writer);
}

/// The registry has already pinned an attached parent. Only its persisted child
/// registry and matching immutable owner marker authorize a child's image bytes.
pub fn imageBytes(parent: *session_host.SessionHost, alloc: Allocator, blob_id: []const u8) !?[]u8 {
    parent.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer parent.dispatch_mutex.unlock(io_mod.getIo());
    const active = parent.state() orelse return null;
    const live_host = parent.runtime.dispatch_subagent_host;
    const sessions = if (live_host) |host| host.sessions else if (active.store) |*store| store else return null;
    const authority: child_state.Store = if (live_host) |host| host.managed.state_store else .{ .sessions = sessions, .parent_id = parent.id() };
    var registry = authority.load(alloc) catch |err| switch (err) {
        error.SessionNotFound, error.FileNotFound => return null,
        else => return err,
    };
    defer registry.deinit(alloc);
    for (registry.children) |child| {
        if (!try authority.ownsChildSession(alloc, child.id)) continue;
        if (live_host) |host| {
            const observed = try host.readChildBlobObservation(alloc, child.id, blob_id);
            if (observed.observed) {
                if (observed.bytes) |bytes| return bytes;
                continue;
            }
        }
        if (try persistedImageBytes(alloc, sessions, child.id, blob_id)) |bytes| return bytes;
    }
    return null;
}

const ImageLookup = struct {
    alloc: Allocator,
    blob_id: []const u8,
    bytes: ?[]u8 = null,

    pub fn append(self: *ImageLookup, turn: types.HistoryTurn) !void {
        const images = switch (turn) {
            .assistant => |value| value.user.images,
            .interrupted => |value| value.user.images,
            .compacted_summary => return,
        };
        try self.readImages(images);
    }

    fn readImages(self: *ImageLookup, images: []const types.ImageAttachment) !void {
        if (self.bytes != null) return;
        for (images) |image| {
            // Child image authority is a verified persisted snapshot, not its
            // original attachment path or a copy retained in the observer FIFO.
            if (image.snapshot_path == null) continue;
            const digest = image.snapshot_sha256 orelse continue;
            if (self.blob_id.len != "image-".len + digest.len or
                !std.mem.startsWith(u8, self.blob_id, "image-") or
                !std.mem.eql(u8, self.blob_id["image-".len..], digest)) continue;
            var source = image;
            source.inline_data = null;
            const verified = try image_attachments.loadVerifiedSnapshot(self.alloc, source, .{});
            self.bytes = verified.bytes;
            return;
        }
    }
};

fn persistedImageBytes(alloc: Allocator, sessions: *session_store.Store, child_id: []const u8, blob_id: []const u8) !?[]u8 {
    var lookup: ImageLookup = .{ .alloc = alloc, .blob_id = blob_id };
    errdefer if (lookup.bytes) |bytes| alloc.free(bytes);
    try conversation_history.visitReadOnly(alloc, sessions, child_id, &lookup);
    if (lookup.bytes == null) {
        // A current admitted child prompt can still be a recovery checkpoint,
        // not an archive turn. Only the core reader resolves its private
        // snapshot locators; no input path is decoded by this adapter.
        var detail = try persistedDetail(alloc, sessions, child_id);
        defer detail.deinit(alloc);
        if (detail.state.recovery_checkpoint) |*checkpoint| {
            try session_store.resolveSessionSnapshotLocators(alloc, &.{}, checkpoint, sessions.sessions_dir, child_id);
            try lookup.readImages(checkpoint.user.images);
        }
    }
    return lookup.bytes;
}

const Config = struct {
    model: []const u8,
    provider: []const u8,
    effort: []const u8,
    fast_mode: bool,
    permission_mode: []const u8,
    full_access_acknowledged: bool,
    workspaces: []const []const u8,
};

fn acknowledged(parent: *session_host.SessionHost, alloc: Allocator, workspace_root: []const u8) !bool {
    return (settings.Service{
        .alloc = alloc,
        .workspace_root = workspace_root,
        .home_dir = parent.runtime.cfg.home_override orelse parent.environment.map().get("HOME") orelse parent.environment.map().get("USERPROFILE"),
        .environment = parent.environment.map(),
        .browser_terminal = parent.runtime.cfg.browser_terminal,
    }).fullAccessAcknowledged();
}

fn titleFor(alloc: Allocator, detail: *const session_store.ReadOnlyDetail, locale: i18n.Locale) ![]u8 {
    if (detail.summary.display_metadata_present) if (detail.summary.title) |title| return alloc.dupe(u8, title);
    var derived = try display.deriveFromHistory(alloc, detail.state.history);
    defer derived.deinit(alloc);
    return alloc.dupe(u8, display.displayTitle(locale, derived.presentationTitle()));
}

fn render(alloc: Allocator, locale: i18n.Locale, detail: *const session_store.ReadOnlyDetail, model: *const transcript.TranscriptModel, config: Config, running: bool, seq: u64, writer: *std.Io.Writer) !u64 {
    const title = try titleFor(alloc, detail, locale);
    defer alloc.free(title);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const value = try @import("snapshot_value.zig").borrow(arena.allocator(), .{
        .session = .{
            .session_id = detail.state.id,
            .title = title,
            .workspace_root = detail.state.workspace_root,
            .created_at_ms = detail.state.created_at_ms,
            .updated_at_ms = detail.state.updated_at_ms,
            .running = running,
            .background_turns = @as(u64, 0),
            .attention = @as(u64, 0),
            .model = config.model,
            .attached_clients = @as(u64, 0),
            .history_len = detail.state.history.len,
        },
        .seq = seq,
        .blocks = model.blocks.items,
        .draft = .{ .revision = @as(u64, 0), .text = "", .attachments = @as([]const transcript.BlobRef, &.{}), .skills = @as([]const []const u8, &.{}) },
        .interactions = @as([]const std.json.Value, &.{}),
        .status = model.status,
        .progress = model.progress,
        .activity = model.activity,
        .children = model.children,
        .background = model.background,
        .usage = model.usage,
        .config = config,
    }, .{ .emit_null_optional_fields = false });
    try encode.writeSnapshot(alloc, writer, value, locale);
    return seq;
}

fn persistedDetail(alloc: Allocator, sessions: *session_store.Store, child_id: []const u8) !session_store.ReadOnlyDetail {
    var candidate = try sessions.readOnlyCandidate(alloc, child_id, null);
    errdefer candidate.deinit(alloc);
    // Native metadata/context is bounded independently of the visible archive.
    // Keep discovery's canonical first-prompt title without retaining its turns.
    var root = sessions.canonical_root;
    const state = try root.loadReadOnly(alloc, child_id, .{});
    return .{ .summary = candidate.summary, .state = state };
}

fn persisted(parent: *session_host.SessionHost, alloc: Allocator, locale: i18n.Locale, sessions: *session_store.Store, child_id: []const u8, running: bool, mode: types.PermissionMode, seq: u64, ack: bool, writer: *std.Io.Writer) !u64 {
    var detail = persistedDetail(alloc, sessions, child_id) catch |err| switch (err) {
        error.SessionNotFound, error.InvalidSessionId => return error.InvalidParams,
        else => return err,
    };
    defer detail.deinit(alloc);
    var capability = try sessions.openListedChildCapabilityReadOnly(alloc, child_id);
    defer capability.deinit();
    var detail_binding = @import("block_detail.zig").Binding.init(parent.blobs orelse return error.DetailSourceUnavailable, parent.id(), child_id);
    var model = transcript.TranscriptModel.init(alloc);
    defer model.deinit();
    model.setDetailRetainer(detail_binding.retainer());
    model.capability = &capability;
    model.workspace_root = detail.state.workspace_root;
    try conversation_history.projectReadOnly(alloc, sessions, child_id, &model);
    const paths = [_][]const u8{detail.state.workspace_root};
    return render(alloc, locale, &detail, &model, .{
        .model = detail.state.preferences.model,
        .provider = detail.state.preferences.provider.label(),
        .effort = detail.state.preferences.effort.label(),
        .fast_mode = detail.state.preferences.fast_mode,
        .permission_mode = permissions.permissionModeLabel(mode),
        .full_access_acknowledged = ack,
        .workspaces = &paths,
    }, running, seq, writer);
}

/// Owned by the hosted runner's stack. The generic tool-host reader is removed
/// before deinit, and the parent joins every child before parking or teardown.
/// Workers only append to the bounded common producer; readers alone project.
pub const Live = struct {
    alloc: Allocator,
    parent: *session_host.SessionHost,
    host: *tool_host.Runtime,
    // This archive is frozen before execution. Re-reading the latest archive
    // would duplicate commits also retained by the running child's event buffer.
    detail: session_store.ReadOnlyDetail,
    buffer: root_events.ObserverBuffer,
    config: Config,
    mode: types.PermissionMode,
    // Config labels borrow these inline names; the admission is a by-value
    // argument, so Live keeps its own copies and fills labels per snapshot.
    provider: @FieldType(domain.AdmissionSnapshot, "provider"),
    effort: types.ReasoningEffort,
    paths: [1][]const u8,

    pub fn init(alloc: Allocator, parent: *session_host.SessionHost, host: *tool_host.Runtime, turn: *execution.TurnContext, admission: domain.AdmissionSnapshot) !Live {
        if (!std.mem.eql(u8, parent.id(), host.root_id)) return error.InvalidParams;
        var detail = try host.sessions.loadReadOnlyDetail(alloc, turn.child_id.?, .{});
        errdefer detail.deinit(alloc);
        const ack = try acknowledged(parent, alloc, detail.state.workspace_root);
        return .{
            .alloc = alloc,
            .parent = parent,
            .host = host,
            .detail = detail,
            .buffer = try root_events.ObserverBuffer.init(alloc, observer_capacity),
            .mode = admission.permission_mode,
            .provider = admission.provider,
            .effort = admission.effort,
            .config = .{
                .model = admission.model,
                .provider = "",
                .effort = "",
                .fast_mode = detail.state.preferences.fast_mode,
                .permission_mode = permissions.permissionModeLabel(admission.permission_mode),
                .full_access_acknowledged = ack,
                .workspaces = &.{},
            },
            .paths = .{detail.state.workspace_root},
        };
    }

    pub fn deinit(self: *Live) void {
        self.buffer.deinit(self.alloc);
        self.detail.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn observe(raw: *anyopaque, event: worker.WorkerEvent) void {
        const self: *Live = @ptrCast(@alignCast(raw));
        self.buffer.observe(event);
        self.host.childDetailChanged();
    }

    pub fn imageBytes(raw: *anyopaque, alloc: Allocator, blob_id: []const u8) !?[]u8 {
        const self: *Live = @ptrCast(@alignCast(raw));
        return persistedImageBytes(alloc, self.host.sessions, self.detail.state.id, blob_id);
    }

    pub fn snapshot(raw: *anyopaque, alloc: Allocator, locale: i18n.Locale, writer: *std.Io.Writer) !u64 {
        const self: *Live = @ptrCast(@alignCast(raw));
        const seq = self.host.child_detail_revision.load(.acquire);
        if (self.buffer.stale.load(.acquire)) return persisted(self.parent, alloc, locale, self.host.sessions, self.detail.state.id, true, self.mode, seq, try acknowledged(self.parent, alloc, self.detail.state.workspace_root), writer);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var events: std.ArrayList(worker.WorkerEvent) = .empty;
        self.buffer.mutex.lockUncancelable(io_mod.getIo());
        {
            defer self.buffer.mutex.unlock(io_mod.getIo());
            if (self.buffer.stale.load(.acquire)) return persisted(self.parent, alloc, locale, self.host.sessions, self.detail.state.id, true, self.mode, seq, try acknowledged(self.parent, alloc, self.detail.state.workspace_root), writer);
            for (self.buffer.detail_events.items) |entry| try events.append(arena.allocator(), try worker.dupeWorkerEvent(arena.allocator(), entry.event));
        }
        var capability = try self.host.sessions.openListedChildCapabilityReadOnly(alloc, self.detail.state.id);
        defer capability.deinit();
        var detail_binding = @import("block_detail.zig").Binding.init(self.parent.blobs orelse return error.DetailSourceUnavailable, self.parent.id(), self.detail.state.id);
        var model = transcript.TranscriptModel.init(alloc);
        defer model.deinit();
        model.setDetailRetainer(detail_binding.retainer());
        model.capability = &capability;
        model.workspace_root = self.detail.state.workspace_root;
        try model.fromHistory(self.detail.state.history);
        for (events.items) |event| {
            try model.apply(event);
            model.clearEvents();
        }
        var config = self.config;
        config.provider = self.provider.label();
        config.effort = self.effort.label();
        config.workspaces = &self.paths;
        config.full_access_acknowledged = try acknowledged(self.parent, alloc, self.detail.state.workspace_root);
        return render(alloc, locale, &self.detail, &model, config, true, seq, writer);
    }
};
