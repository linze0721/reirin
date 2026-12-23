const std = @import("std");
const host = @import("tool_host.zig");
const child_state = @import("child_state.zig");
const model_contract = @import("model_contract.zig");
const snapshot_store = @import("snapshot_store.zig");
const resource_store = @import("resource_store.zig");
const comment_store = @import("comment_store.zig");
const io_mod = @import("../shared/io.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const memorial = @import("../crew/memorial.zig");
const Allocator = std.mem.Allocator;

fn encoded(alloc: Allocator, result: model_contract.Result) !host.ManagedExecutionResult {
    return .{ .success = result.ok, .body = try model_contract.encodeResultAlloc(alloc, result) };
}

fn findChild(registry: *child_state.Registry, target: []const u8) ?*child_state.Child {
    return registry.findPersistent(target) orelse registry.findById(target);
}

fn requireSettled(runtime: *host.Runtime, alloc: Allocator, child: child_state.Child, running: []const []u8) !void {
    if (child.active != null) return error.ChildBusy;
    for (running) |id| if (std.mem.eql(u8, id, child.id)) return error.ChildBusy;
    if (!try runtime.managed.state_store.ownsChildSession(alloc, child.id)) return error.ChildUnavailable;
}

/// Control requests never create a worker, retain yielded work, or resolve a
/// model. Admission -> owner observation -> registry is the only lock order.
pub fn execute(runtime: *host.Runtime, alloc: Allocator, request: model_contract.Request, options: host.ExecuteOptions) !host.ManagedExecutionResult {
    const root_caller = std.mem.eql(u8, options.caller_id, runtime.root_id);
    if ((!root_caller and !model_contract.isChildControlAction(request.action())) or (root_caller and request.action() == .memorial)) return error.CallerUnavailable;
    runtime.admission_mutex.lockUncancelable(io_mod.getIo());
    defer runtime.admission_mutex.unlock(io_mod.getIo());
    if (options.cancel_flag) |cancel| if (cancel.load(.seq_cst)) return error.Cancelled;
    if (!root_caller) {
        const work_id = options.caller_work_id orelse return error.CallerUnavailable;
        if (!runtime.managed.authorizesCaller(options.root_turn_id, options.caller_id, work_id)) return error.CallerUnavailable;
    }
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const scratch = arena.allocator();
    const data_alloc = runtime.alloc;
    // Observe slots before locking the registry: completion uses owner->registry.
    const running = try runtime.managed.runningChildIds(scratch);
    var lock = try runtime.managed.state_store.acquireLock(scratch);
    defer lock.release();
    var registry = try runtime.managed.state_store.load(scratch);
    defer registry.deinit(scratch);
    if (!root_caller) {
        const caller = registry.findById(options.caller_id) orelse return error.CallerUnavailable;
        const active = caller.active orelse return error.CallerUnavailable;
        if (active.root_turn_id != options.root_turn_id or !std.mem.eql(u8, active.id, options.caller_work_id.?)) return error.CallerUnavailable;
        if (!try runtime.managed.state_store.ownsChildSession(scratch, caller.id)) return error.CallerUnavailable;
    }
    try runtime.managed.reconcileMemorials(scratch, registry);
    const snapshots = snapshot_store.Store{ .sessions = runtime.sessions, .parent_id = runtime.root_id };
    const resources = resource_store.Store{ .sessions = runtime.sessions };
    const comments = comment_store.Store{ .sessions = runtime.sessions, .parent_id = runtime.root_id };
    switch (request) {
        .snapshot => |input| {
            const child = findChild(&registry, input.agent) orelse return error.ChildUnavailable;
            try requireSettled(runtime, scratch, child.*, running);
            const saved = try snapshots.capture(data_alloc, child.id, child.agentName(), child.instructions(), input.label);
            defer snapshot_store.freeSummary(data_alloc, saved);
            return encoded(alloc, .{ .ok = true, .child_id = child.id, .snapshot_id = saved.snapshot_id, .result = "Saved immutable child context snapshot. No model or tools were invoked." });
        },
        .snapshots => |input| {
            const filter = if (input.agent) |target| (findChild(&registry, target) orelse return error.ChildUnavailable).id else null;
            var page = try snapshots.list(data_alloc, filter, input.limit, input.cursor);
            defer page.deinit();
            return encoded(alloc, .{ .ok = true, .data = .{ .snapshots = page.value } });
        },
        .fork => |input| {
            if (registry.findPersistent(input.agent) != null) return error.NameConflict;
            if (registry.children.len >= child_state.max_children) return error.ChildCapacity;
            var bundle = try snapshots.load(data_alloc, input.snapshot);
            defer bundle.deinit(data_alloc);
            const child_id = try bundle.materialize(data_alloc, runtime.sessions, runtime.root_id);
            defer mem_utils.free(data_alloc, child_id);
            try registry.appendIdlePersistent(scratch, child_id, input.agent, bundle.manifest.instructions orelse "", .{ .snapshot_id = bundle.manifest.snapshot_id, .source_child_id = bundle.manifest.child_id });
            try runtime.managed.state_store.save(scratch, registry);
            return encoded(alloc, .{ .ok = true, .child_id = child_id, .snapshot_id = input.snapshot, .result = "Created a new named idle child from the snapshot. Send message to begin work." });
        },
        .publish => |input| {
            var bundle = try snapshots.load(data_alloc, input.snapshot);
            defer bundle.deinit(data_alloc);
            const published = try resources.publish(data_alloc, &bundle, input.asset, input.version, input.description);
            defer resource_store.freeSummary(data_alloc, published);
            const summary = try std.fmt.allocPrint(scratch, "Published private local resource {s}@{s}. Included child context, saved history and artifacts; no parent chat or authority. Source workspace: {s}", .{ input.asset, input.version, published.source_workspace });
            return encoded(alloc, .{ .ok = true, .snapshot_id = input.snapshot, .asset = input.asset, .version = input.version, .result = summary, .data = .{ .assets = .{ .items = &.{published} } } });
        },
        .assets => |input| {
            var page = try resources.list(data_alloc, input.asset, input.limit, input.cursor);
            defer page.deinit();
            return encoded(alloc, .{ .ok = true, .data = .{ .assets = page.value } });
        },
        .use => |input| {
            if (registry.findPersistent(input.agent) != null) return error.NameConflict;
            if (registry.children.len >= child_state.max_children) return error.ChildCapacity;
            var bundle = try resources.load(data_alloc, input.asset, input.version);
            defer bundle.deinit(data_alloc);
            const child_id = try bundle.materialize(data_alloc, runtime.sessions, runtime.root_id);
            defer mem_utils.free(data_alloc, child_id);
            try registry.appendIdlePersistent(scratch, child_id, input.agent, bundle.manifest.instructions orelse "", .{ .snapshot_id = bundle.manifest.snapshot_id, .source_child_id = bundle.manifest.child_id, .asset = input.asset, .version = input.version });
            try runtime.managed.state_store.save(scratch, registry);
            return encoded(alloc, .{ .ok = true, .child_id = child_id, .snapshot_id = bundle.manifest.snapshot_id, .asset = input.asset, .version = input.version, .result = "Created a new named idle child from the exact local resource version. Current parent permissions apply; send message to begin work." });
        },
        .memorial => |input| {
            const caller = registry.findById(options.caller_id).?;
            const active = &caller.active.?;
            const report = try memorial.Report.init(input.cause, input.bio, input.last_words);
            if (options.cancel_flag) |cancel| if (cancel.load(.seq_cst)) return error.Cancelled;
            active.memorial_report = report;
            registry.generation +|= 1;
            try runtime.managed.state_store.save(scratch, registry);
            return encoded(alloc, .{ .ok = true, .child_id = caller.id, .result = "Saved current-work memorial; this does not finish work." });
        },
        .comment => |input| {
            const recipient = findChild(&registry, input.agent) orelse return error.ChildUnavailable;
            if (!try runtime.managed.state_store.ownsChildSession(scratch, recipient.id)) return error.ChildUnavailable;
            if (input.snapshot) |id| {
                var bundle = try snapshots.load(data_alloc, id);
                defer bundle.deinit(data_alloc);
                if (!std.mem.eql(u8, recipient.id, bundle.manifest.child_id)) return error.SnapshotMismatch;
            }
            const id = try comments.add(scratch, options.caller_id, recipient.id, input.message, input.snapshot, options.timestamp_ms);
            return encoded(alloc, .{ .ok = true, .child_id = recipient.id, .comment_id = id, .result = "Saved untrusted collaboration comment. No steering, approval, completion or agent wake-up occurred." });
        },
        .comments => |input| {
            const recipient: ?[]const u8 = if (input.agent) |target| (findChild(&registry, target) orelse return error.ChildUnavailable).id else if (root_caller) null else options.caller_id;
            if (!root_caller and !std.mem.eql(u8, recipient.?, options.caller_id)) return error.CallerUnavailable;
            if (recipient) |id| if (!try runtime.managed.state_store.ownsChildSession(scratch, id)) return error.ChildUnavailable;
            var page = try comments.list(scratch, recipient, input.after, input.limit);
            defer page.deinit();
            return encoded(alloc, .{ .ok = true, .data = .{ .comments = page.value } });
        },
        .asset_comment => |input| {
            const saved = try resources.addComment(data_alloc, input.asset, input.version, input.message);
            defer resource_store.freeComment(data_alloc, saved);
            return encoded(alloc, .{ .ok = true, .asset = input.asset, .version = input.version, .comment_id = saved.comment_id, .result = "Saved resource metadata comment. It is never included automatically in child context or provider input." });
        },
        .asset_comments => |input| {
            var page = try resources.listComments(data_alloc, input.asset, input.version, input.after, input.limit);
            defer page.deinit();
            return encoded(alloc, .{ .ok = true, .asset = input.asset, .version = input.version, .data = .{ .asset_comments = page.value } });
        },
        .run, .message, .wait, .cancel => unreachable,
    }
}

pub fn errorCode(err: anyerror) []const u8 {
    const name = @errorName(err);
    const mappings = .{
        .{ "ChildBusy", "child_busy" },                      .{ "ChildUnavailable", "child_unavailable" },
        .{ "CallerUnavailable", "caller_unavailable" },      .{ "NameConflict", "name_conflict" },
        .{ "AgentAlreadyExists", "name_conflict" },          .{ "SnapshotMismatch", "snapshot_mismatch" },
        .{ "SnapshotUnavailable", "snapshot_unavailable" },  .{ "VersionExists", "version_exists" },
        .{ "VersionUnavailable", "version_unavailable" },    .{ "ContextIncompatible", "context_incompatible" },
        .{ "ArtifactUnavailable", "artifact_unavailable" },  .{ "InvalidCursor", "invalid_cursor" },
        .{ "CommentCapacity", "comment_capacity" },          .{ "ChildCapacity", "child_capacity" },
        .{ "Cancelled", "cancelled" },                       .{ "InvalidSnapshot", "context_incompatible" },
        .{ "ContextTooLarge", "context_incompatible" },      .{ "InvalidSnapshotId", "invalid_snapshot" },
        .{ "SessionBusy", "child_busy" },                    .{ "SessionTreeBusy", "child_busy" },
        .{ "SessionTreeChildSession", "child_unavailable" }, .{ "SnapshotOwnerMismatch", "child_unavailable" },
        .{ "SessionNotFound", "child_unavailable" },         .{ "InvalidResourceVersion", "context_incompatible" },
        .{ "InvalidAsset", "invalid_asset" },                .{ "InvalidVersion", "invalid_version" },
        .{ "InvalidResourceText", "invalid_context" },       .{ "CommentStoreFull", "comment_capacity" },
        .{ "InvalidPageLimit", "invalid_limit" },            .{ "InvalidMemorial", "invalid_memorial" },
        .{ "ChildFinished", "child_finished" },              .{ "InvalidPageCursor", "invalid_cursor" },
    };
    inline for (mappings) |mapping| if (std.mem.eql(u8, name, mapping[0])) return mapping[1];
    return "state_unavailable";
}
