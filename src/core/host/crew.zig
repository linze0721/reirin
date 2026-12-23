//! Session-host crew orchestration. Sampling runs outside host.mutex; only the
//! final event append acquires it, so worker and broker callbacks never recurse.
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const collector = @import("../crew/collector.zig");
const host_target = @import("../hosts/target.zig");
const i18n = @import("../i18n/i18n.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const graph = @import("../progress/progress_graph.zig");
const live = @import("../crew/live.zig");
const snapshots = @import("../crew/snapshot.zig");

pub fn initialize(host: anytype) !void {
    const active = host.state() orelse return error.SessionNotFound;
    host.crew.flush();
    host.crew.deinit();
    const home = if (comptime host_target.is_wasm) null else if (active.store) |store| store.home_dir else host.runtime.cfg.home_override orelse io_mod.getenv("HOME");
    host.crew = try collector.Collector.init(host.alloc, .{ .home_dir = home, .workspace_root = active.workspace_root });
    host.crew.ensureLoaded();
    host.crew_roster = .{};
    host.crew_stream = .{};
    host.crew_worker_error = false;
    if (host.crew_last_state) |bytes| host.alloc.free(bytes);
    host.crew_last_state = null;
}

/// Caller holds host.mutex. This consumes typed worker facts, not projections.
pub fn applyEvent(host: anytype, event: worker_runtime.WorkerEvent) void {
    switch (event) {
        .tool_lifecycle => |lifecycle| switch (lifecycle) {
            .authoritative_started => |started| host.crew.toolStarted(started.id.turn_id, started.id.call_id, started.tool_name, started.activity_kind, started.arguments_json),
            .terminal => |terminal| host.crew.toolFinished(terminal.id.turn_id, terminal.id.call_id, terminal.outcome.kind, terminal.command_exit_code),
            .turn_finished => |finished| {
                host.crew.finishTurn(finished.turn_id, finished.outcome);
                host.crew_stream.active = false;
            },
            .provisional, .progress => {},
        },
        .turn_phase_update => |update| if (update.turn_id == host.turn_id) {
            host.crew_stream.phase = update.phase;
        },
        .turn_token_update => |tokens| host.crew_stream.token_progress = tokens,
        .error_text => host.crew_worker_error = true,
        else => {},
    }
}

/// Owns only collector preparation, never the root adapter or prompt. The host
/// must outlive it; deinit is safe after either commit or abort.
pub fn PreparedBegin(comptime Host: type) type {
    return struct {
        host: ?*Host = null,
        turn: collector.PreparedTurn = .{},

        pub fn deinit(self: *@This()) void {
            self.turn.deinit();
            self.host = null;
        }

        /// Caller holds host.mutex and has committed durable root admission.
        pub fn commit(self: *@This()) void {
            const host = self.host orelse return;
            self.host = null;
            self.turn.commit();
            host.crew_stream = .{ .active = true };
            host.crew_worker_error = false;
        }
    };
}

/// Allocates carried checklist ownership without changing the current mission.
pub fn prepareBegin(host: anytype, root: anytype) !PreparedBegin(@TypeOf(host.*)) {
    var carried: [128][]const u8 = undefined;
    const keys = live.carriedKeys(root.state.session_rt.agent.history.items, &carried);
    return .{ .host = host, .turn = try host.crew.prepareBeginTurn(.{
        .session_id = root.state.session_id,
        .turn_id = root.owner.id,
        .recovery = root.checkpoint != null,
        .carried_done_keys = keys,
    }) };
}

/// The handoff path invokes this only after the actual edit was committed.
pub fn committedFile(host: anytype, root_id: u64, path: []const u8) void {
    if (host.backgrounds.coordinator.foregroundId() != root_id) return;
    const workspace = host.state().?.workspace_root;
    const relative = if (std.fs.path.isAbsolute(path)) blk: {
        if (!std.mem.startsWith(u8, path, workspace)) return;
        if (path.len <= workspace.len) return;
        if (workspace.len != 0 and !std.fs.path.isSep(workspace[workspace.len - 1]) and !std.fs.path.isSep(path[workspace.len])) return;
        var start = workspace.len;
        while (start < path.len and std.fs.path.isSep(path[start])) start += 1;
        break :blk path[start..];
    } else path;
    host.crew.fileCommitted(root_id, relative);
    host.requestMaintenance();
}

/// Caller owns the encoded JSON. The query always samples current sources.
pub fn get(host: anytype, alloc: std.mem.Allocator, locale: i18n.Locale, options: snapshots.PageOptions) ![]u8 {
    host.crew_mutex.lockUncancelable(io_mod.getIo());
    defer host.crew_mutex.unlock(io_mod.getIo());
    return getLocked(host, alloc, locale, options);
}

/// Caller holds host.crew_mutex, so no crew event publishes until it unlocks.
pub fn getLocked(host: anytype, alloc: std.mem.Allocator, locale: i18n.Locale, options: snapshots.PageOptions) ![]u8 {
    var snapshot = try sampleLocked(host, alloc, options);
    defer snapshot.deinit(alloc);
    return snapshot.output(host.state().?.workspace_root, locale).renderJson(alloc);
}

/// Caller owns the copied picture and cemetery page; deinit with `alloc`.
/// Rendering both formats from this value never re-samples changing sources.
pub fn sample(host: anytype, alloc: std.mem.Allocator, options: snapshots.PageOptions) !snapshots.Snapshot {
    host.crew_mutex.lockUncancelable(io_mod.getIo());
    defer host.crew_mutex.unlock(io_mod.getIo());
    return sampleLocked(host, alloc, options);
}

/// Dedupe the assembled domain state, not collector.generation: child metrics,
/// side-service invocations, prompts and cemetery publication change separately.
/// Clock-only elapsed changes are sampled fresh but do not flood the event log.
pub fn publish(host: anytype, force: bool) !void {
    host.crew_mutex.lockUncancelable(io_mod.getIo());
    defer host.crew_mutex.unlock(io_mod.getIo());
    var arena = std.heap.ArenaAllocator.init(host.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();
    var snapshot = try sampleLocked(host, alloc, .{});
    defer snapshot.deinit(alloc);
    const workspace = host.state().?.workspace_root;
    const sampled_at_ms = snapshot.picture.now_wall_ms;
    snapshot.picture.now_wall_ms = 0;
    const state = try snapshot.output(workspace, .en).renderJson(alloc);
    if (!force) if (host.crew_last_state) |previous| if (std.mem.eql(u8, previous, state)) return;
    const owned_state = try host.alloc.dupe(u8, state);
    errdefer host.alloc.free(owned_state);
    snapshot.picture.now_wall_ms = sampled_at_ms;
    const encoded = try snapshot.output(workspace, .en).renderJson(alloc);
    var event: std.Io.Writer.Allocating = .init(alloc);
    defer event.deinit();
    try event.writer.writeAll("{\"type\":\"crew\",\"crew\":");
    try event.writer.writeAll(encoded);
    try event.writer.writeByte('}');
    try host.publishJson(event.written());
    if (host.crew_last_state) |previous| host.alloc.free(previous);
    host.crew_last_state = owned_state;
}

fn sampleLocked(host: anytype, alloc: std.mem.Allocator, options: snapshots.PageOptions) !snapshots.Snapshot {
    const active = host.state() orelse return error.SessionNotFound;
    var progress: graph.Snapshot = .{};
    if (host.backgrounds.foreground()) |root| progress = try host.runtime.side_services.readProgress(alloc, root);
    defer progress.deinit(alloc);
    try host.adoptProgress(&progress);
    host.crew.observePlan(&progress);
    var facts: @import("../crew/collector.zig").Snapshot = .{};
    host.crew.snapshot(&facts);
    const sides = host.runtime.side_services.crewInputs(progress.plan_status);
    const pending_json = try host.interactions.pendingJson(alloc);
    defer alloc.free(pending_json);
    const pending = try std.json.parseFromSlice(std.json.Value, alloc, pending_json, .{});
    defer pending.deinit();
    var main_awaiting = false;
    var awaiting_user = false;
    var awaiting_child: []const u8 = "";
    for (pending.value.array.items) |entry| {
        const kind = entry.object.get("kind").?.string;
        if (!std.mem.eql(u8, kind, "permission") and !std.mem.eql(u8, kind, "question")) continue;
        const origin = entry.object.get("origin").?.object;
        const origin_kind = origin.get("kind").?.string;
        if (std.mem.eql(u8, origin_kind, "background")) continue;
        awaiting_user = true;
        if (std.mem.eql(u8, origin_kind, "child")) {
            if (origin.get("label")) |label| awaiting_child = label.string;
        } else main_awaiting = true;
    }
    host.mutex.lockUncancelable(io_mod.getIo());
    const stream = host.crew_stream;
    const worker_error = host.crew_worker_error;
    host.mutex.unlock(io_mod.getIo());
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const sampled = try host.withSubagentHost(.{
        .scratch = scratch.allocator(),
        .roster = &host.crew_roster,
        .sources = live.Sources{
            .facts = &facts,
            .main = .{ .stream_active = stream.active, .phase = stream.phase, .awaiting = main_awaiting, .worker_error = worker_error, .tokens = stream.token_progress.output_tokens },
            .planner = sides.planner,
            .progress = &progress,
            .awaiting_user = awaiting_user,
            .awaiting_child = awaiting_child,
            .now_awake_ms = io_mod.awakeMillis(),
            .now_wall_ms = io_mod.milliTimestamp(),
        },
    }, struct {
        fn read(context: anytype, child: ?*@import("../subagent/tool_host.zig").Runtime) !struct { picture: @import("../crew/model.zig").Picture, source_error: ?anyerror } {
            var sources = context.sources;
            sources.host = child;
            return .{ .picture = try live.gather(context.scratch, context.roster, sources), .source_error = if (child) |host_runtime| host_runtime.managed.memorialPublicationError() else null };
        }
    }.read);
    const picture = sampled.picture;
    host.crew_roster = picture.roster;
    const source_error = sampled.source_error;
    const home = if (active.store) |store| store.home_dir else host.runtime.cfg.home_override orelse io_mod.getenv("HOME");
    return snapshots.withPicture(alloc, home, active.workspace_root, picture, options, source_error);
}
