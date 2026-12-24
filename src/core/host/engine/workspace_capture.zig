//! Workspace bytes belong to the admitted root, not the selected historical head.
//! The service joins its after-turn scan before a new root can mutate files or
//! before the canonical writer, background streams, or environment are released.
const std = @import("std");
const io_mod = @import("../../shared/io.zig");
const types = @import("../../shared/types.zig");
const permissions = @import("../../permissions/permissions.zig");
const saved_permissions = @import("../../permissions/session_permission_state.zig");
const coordination = @import("../../workspace/workspace_coordination.zig");
const checkpoints = @import("../../workspace/workspace_checkpoints.zig");
const policy_mod = @import("../../workspace/checkpoint_policy.zig");
const provenance_mod = @import("../../session/session_checkpoint_provenance.zig");
const session_store = @import("../../session/session_store.zig");
const tree_mod = @import("../../session/session_tree.zig");
const background_store = @import("../../session/background_turn_store.zig");
const server = @import("runtime.zig");
const session_host = @import("../session_host.zig");
const background = @import("../background.zig");
const localized_text = @import("../../i18n/localized_text.zig");
const telemetry = @import("../../telemetry/telemetry.zig");
const Allocator = std.mem.Allocator;

pub const Turn = struct {
    provenance: provenance_mod.State = .{},
    after_id: ?u64 = null,
    committed: bool = false,
    failure: ?anyerror = null,

    pub fn deinit(self: *Turn, alloc: Allocator) void {
        self.provenance.deinit(alloc);
        self.* = .{};
    }
};

pub const Service = struct {
    mutex: std.Io.Mutex = .init,
    thread: ?std.Thread = null,
    cache_mutex: std.Io.Mutex = .init,
    cache: checkpoints.ScanCache = .{},

    /// Scans are durable finalization, not root work: root cancellation never
    /// abandons their borrowed writer. Always join, including failed setup.
    pub fn wait(self: *Service) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.waitLocked();
    }

    pub fn deinit(self: *Service, alloc: Allocator) void {
        self.wait();
        self.cache_mutex.lockUncancelable(io_mod.getIo());
        defer self.cache_mutex.unlock(io_mod.getIo());
        self.cache.deinit(alloc);
    }

    fn takeCache(self: *Service) checkpoints.ScanCache {
        self.cache_mutex.lockUncancelable(io_mod.getIo());
        defer self.cache_mutex.unlock(io_mod.getIo());
        const taken = self.cache;
        self.cache = .{};
        return taken;
    }

    fn putCache(self: *Service, alloc: Allocator, cache: checkpoints.ScanCache) void {
        self.cache_mutex.lockUncancelable(io_mod.getIo());
        defer self.cache_mutex.unlock(io_mod.getIo());
        self.cache.deinit(alloc);
        self.cache = cache;
    }

    fn waitLocked(self: *Service) void {
        if (comptime @import("builtin").single_threaded) return;
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }
};

/// All native prompts, including unsaved prompts, share restore admission.
pub fn acquireWriter(state: *server.ServerState, session: *session_host.State) !coordination.Lease {
    const canonical = if (state.active_session) |*active| active else session;
    const home = if (canonical.store) |store| store.home_dir else state.cfg.home_override orelse io_mod.getenv("HOME") orelse return error.HomeNotSet;
    var workspace = try coordination.Workspace.open(state.alloc, home, session.workspace_root);
    defer workspace.deinit(state.alloc);
    return workspace.acquire_writer();
}

const Authority = struct {
    engine: permissions.PermissionEngine,
    saved: saved_permissions.State,

    fn init(alloc: Allocator, session: *session_host.State) !Authority {
        var engine: permissions.PermissionEngine = .{ .mode = session.permission_mode };
        engine.rules = try types.dupePermissionRuleSet(alloc, session.permission_rules);
        errdefer engine.rules.deinit(alloc);
        engine.grants = .fromOwnedSlice(try types.dupePermissionGrantSlice(alloc, session.session_grants));
        errdefer types.freePermissionGrantSlice(alloc, engine.grants.items);
        return .{ .engine = engine, .saved = try session.session_rt.snapshotPermissionState(alloc) };
    }

    fn deinit(self: *Authority, alloc: Allocator) void {
        self.engine.deinit(alloc);
        self.saved.deinit(alloc);
    }

    fn policy(self: *const Authority, workspace_root: []const u8) policy_mod.Policy {
        return .{ .engine = &self.engine, .session = &self.saved, .workspace_root = workspace_root };
    }
};

/// Callers publish capture failure only after admission is committed. Failure
/// never authorizes bypassing writer admission, and recovery has no new capture.
pub fn before(state: *server.ServerState, session: *session_host.State, turn: *Turn, enabled: bool, recovery: bool) !void {
    state.workspace_capture.wait();
    turn.deinit(state.alloc);
    if (!enabled or recovery) return;
    const canonical = if (state.active_session) |*active| active else return;
    const store = canonical.store orelse return;
    try captureBefore(state, session, canonical, turn, store);
}

fn captureBefore(state: *server.ServerState, session: *session_host.State, canonical: *session_host.State, turn: *Turn, store: session_store.Store) !void {
    {
        canonical.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer canonical.session_write_mutex.unlock(io_mod.getIo());
        const writable = if (canonical.writable) |*value| value else return;
        try writable.requireWritable();
        var snapshot = try store.treeSnapshot(state.alloc, writable.active_id);
        defer snapshot.deinit();
        try turn.provenance.begin(state.alloc, writable.active_id, snapshot.selected, snapshot.entries.len);
    }
    var authority = try Authority.init(state.alloc, session);
    defer authority.deinit(state.alloc);
    var reference = try capture(state, store.home_dir, session.workspace_root, &authority);
    defer reference.deinit(state.alloc);
    try turn.provenance.set_before_reference(state.alloc, reference.id);
}

/// Called immediately after the root's durable history append, with the
/// canonical write mutex held. Snapshot metadata failure cannot undo history.
pub fn committed(alloc: Allocator, turn: *Turn, writable: ?*session_store.LoadedWritableSession, stream: ?*background_store.Stream) void {
    if (turn.provenance.session_id == null) return;
    bindCommitted(alloc, turn, writable, stream) catch |err| {
        turn.failure = err;
        return;
    };
    turn.failure = null;
}

fn bindCommitted(alloc: Allocator, turn: *Turn, writable: ?*session_store.LoadedWritableSession, stream: ?*background_store.Stream) !void {
    if (stream) |sink| {
        try sink.associateWorkspaceCheckpoints(turn.provenance.before_reference, null);
    } else {
        const writer = writable orelse return error.SessionPersistenceUnavailable;
        var tree = try tree_mod.Tree.load(alloc, &writer.log.dir);
        defer tree.deinit();
        var snapshot = try tree.snapshot(alloc);
        defer snapshot.deinit();
        if (turn.committed) {
            // The caller still holds the canonical write mutex immediately
            // after this same root's append. Rich handoff can append another
            // user/terminal pair; before bytes remain bound to its first user.
            if (!std.mem.eql(u8, writer.active_id, turn.provenance.session_id.?)) return error.CheckpointCaptureSessionChanged;
            if (snapshot.selected <= turn.provenance.last_id or snapshot.selected > snapshot.entries.len) return error.CheckpointCaptureProvenanceUnavailable;
            const terminal = snapshot.entries[@intCast(snapshot.selected - 1)];
            if (terminal.kind != .turn_completed and terminal.kind != .interrupted) return error.CheckpointCaptureProvenanceUnavailable;
            turn.after_id = terminal.id;
        } else {
            const binding = (try turn.provenance.resolve(writer.active_id, snapshot.entries, snapshot.selected)) orelse return error.CheckpointCaptureProvenanceUnavailable;
            if (turn.provenance.before_reference) |reference| try writer.associateTreeBeforeCheckpoint(alloc, binding.user_id, reference);
            turn.after_id = binding.after_id;
        }
    }
    turn.committed = true;
}

/// Called only after execution and end hooks, and after releasing the root's
/// shared workspace lease. The worker owns its policy and paths, not the Root.
pub fn after(state: *server.ServerState, session: *session_host.State, turn: *Turn, root: ?*background.Root) void {
    defer turn.deinit(state.alloc);
    if (turn.failure) |err| {
        reportFailure(state, "after_turn", err);
        return;
    }
    if (!turn.committed) return;
    const canonical = if (state.active_session) |*active| active else return;
    const store = canonical.store orelse return;
    const service = &state.workspace_capture;
    service.mutex.lockUncancelable(io_mod.getIo());
    defer service.mutex.unlock(io_mod.getIo());
    service.waitLocked();
    const job = Job.create(state, session, canonical, turn, root, store.home_dir) catch |err| {
        reportFailure(state, "after_turn", err);
        return;
    };
    if (comptime @import("builtin").single_threaded) {
        job.run();
        return;
    }
    service.thread = io_mod.spawnThread(.{}, Job.run, .{job}) catch |err| {
        job.destroy();
        reportFailure(state, "after_turn", err);
        return;
    };
}

const Job = struct {
    state: *server.ServerState,
    canonical: *session_host.State,
    authority: Authority,
    home: []u8,
    workspace: []u8,
    session_id: []u8,
    after_id: ?u64,
    stream: ?*background_store.Stream,

    fn create(state: *server.ServerState, session: *session_host.State, canonical: *session_host.State, turn: *Turn, root: ?*background.Root, home: []const u8) !*Job {
        if (root) |value| value.sink_mutex.lockUncancelable(io_mod.getIo());
        defer if (root) |value| value.sink_mutex.unlock(io_mod.getIo());
        const alloc = state.alloc;
        const job = try alloc.create(Job);
        errdefer alloc.destroy(job);
        var authority = try Authority.init(alloc, session);
        errdefer authority.deinit(alloc);
        const owned_home = try alloc.dupe(u8, home);
        errdefer alloc.free(owned_home);
        const workspace = try alloc.dupe(u8, session.workspace_root);
        errdefer alloc.free(workspace);
        const session_id = try alloc.dupe(u8, canonical.session_id);
        errdefer alloc.free(session_id);
        if (root) |value| if (value.stream) |stream| try stream.associateWorkspaceCheckpoints(turn.provenance.before_reference, null);
        job.* = .{ .state = state, .canonical = canonical, .authority = authority, .home = owned_home, .workspace = workspace, .session_id = session_id, .after_id = turn.after_id, .stream = if (root) |value| value.stream else null };
        return job;
    }

    fn destroy(self: *Job) void {
        const alloc = self.state.alloc;
        self.authority.deinit(alloc);
        alloc.free(self.home);
        alloc.free(self.workspace);
        alloc.free(self.session_id);
        alloc.destroy(self);
    }

    fn run(self: *Job) void {
        defer self.destroy();
        self.captureAndAssociate() catch |err| reportFailure(self.state, "after_turn", err);
    }

    fn captureAndAssociate(self: *Job) !void {
        var reference = try capture(self.state, self.home, self.workspace, &self.authority);
        defer reference.deinit(self.state.alloc);
        self.canonical.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer self.canonical.session_write_mutex.unlock(io_mod.getIo());
        if (!std.mem.eql(u8, self.canonical.session_id, self.session_id)) return error.CheckpointCaptureSessionChanged;
        if (self.stream) |stream| {
            try stream.associateWorkspaceCheckpoints(null, reference.id);
        } else {
            const writable = if (self.canonical.writable) |*value| value else return error.SessionPersistenceUnavailable;
            try writable.associateTreeCheckpoint(self.state.alloc, self.after_id orelse return error.CheckpointCaptureProvenanceUnavailable, reference.id);
        }
    }
};

fn capture(state: *server.ServerState, home: []const u8, workspace: []const u8, authority: *const Authority) !checkpoints.CheckpointRef {
    const executions = try state.managedExecutions().list(state.alloc);
    defer {
        for (executions) |*execution| execution.deinit(state.alloc);
        state.alloc.free(executions);
    }
    for (executions) |execution| if (execution.state == .running) return error.ActiveWriters;
    const ChildProbe = struct {
        fn read(alloc: Allocator, child: ?*@import("../../subagent/tool_host.zig").Runtime) !bool {
            const host = child orelse return false;
            const children = try host.activeChildren(alloc);
            defer {
                for (children) |*entry| entry.deinit(alloc);
                alloc.free(children);
            }
            return children.len != 0;
        }
    };
    const active_children = if (state.command_host) |host|
        try host.withSubagentHost(state.alloc, ChildProbe.read)
    else
        try ChildProbe.read(state.alloc, state.dispatch_subagent_host);
    if (active_children) return error.ActiveWriters;
    var storage = try coordination.Workspace.open(state.alloc, home, workspace);
    defer storage.deinit(state.alloc);
    var lease = try storage.acquire_checkpoint();
    defer lease.release();
    try storage.require_no_pending_recovery();
    var cache = state.workspace_capture.takeCache();
    defer state.workspace_capture.putCache(state.alloc, cache);
    return checkpoints.capture_cached(state.alloc, workspace, storage.storage_root, authority.policy(workspace), &cache, null);
}

pub fn reportFailure(state: *server.ServerState, boundary: []const u8, err: anyerror) void {
    const label = localized_text.text(.app_sessions, boundary);
    const body = localized_text.format(.app_sessions, "snapshot_unavailable", &.{ .{ .text = label }, .{ .string = @errorName(err) } });
    if (state.command_host) |host| {
        host.notice(body, "warning", "workspace_snapshot_unavailable") catch |notice_err| {
            telemetry.log(.warn, "session", .{}, "workspace snapshot notice failed err={s}", .{@errorName(notice_err)});
        };
    } else {
        telemetry.log(.warn, "session", .{}, "workspace checkpoint unavailable boundary={s} err={s}", .{ boundary, @errorName(err) });
    }
}
