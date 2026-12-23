const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const owned_strings = @import("../shared/owned_strings.zig");
const domain = @import("domain.zig");
const io_mod = @import("../shared/io.zig");
const session_child_store = @import("../session/session_child_store.zig");
const session_store = @import("../session/session_store.zig");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");
const json_comparison = @import("../shared/json_comparison.zig");
const resource_contract = @import("resource_contract.zig");
const memorial = @import("../crew/memorial.zig");
const memorial_store = @import("../crew/memorial_store.zig");
const session_log = @import("../session/session_log.zig");
const session_store_paths = @import("../session/session_store_paths.zig");

const Allocator = std.mem.Allocator;
const schema_version: u64 = 7;
const state_file = "children.json";
const lock_file = "children.lock";
const owner_marker_file = "owner.json";
const lock_deadline_ms: u64 = 2_000;
const max_state_bytes: usize = 512 * 1024;
pub const max_children: usize = 256;
comptime {
    // Live distinct-child counts must hold every child a registry can admit.
    std.debug.assert(types.SubagentChildSet.capacity >= max_children);
}

const PersistentIdentity = struct {
    agent: []u8,
    instructions: []u8,

    fn init(alloc: Allocator, agent: []const u8, instructions: []const u8) !PersistentIdentity {
        const owned_agent = try mem_utils.dupe(alloc, agent);
        errdefer mem_utils.free(alloc, owned_agent);
        return .{ .agent = owned_agent, .instructions = try mem_utils.dupe(alloc, instructions) };
    }

    fn deinit(self: *PersistentIdentity, alloc: Allocator) void {
        mem_utils.free(alloc, self.agent);
        if (self.instructions.len > 0) mem_utils.free(alloc, self.instructions);
        self.* = undefined;
    }
};

const Kind = union(enum) {
    one_off,
    persistent: PersistentIdentity,
};
pub const Phase = enum {
    idle,
    queued,
    running,
    awaiting_approval,
    interrupted,
    finished,

    /// True while a child owns active work.
    pub fn isLive(self: Phase) bool {
        return switch (self) {
            .queued, .running, .awaiting_approval => true,
            .idle, .interrupted, .finished => false,
        };
    }
};
pub const Outcome = enum { completed, failed, cancelled, interrupted };

pub const ActiveWork = struct {
    id: []u8,
    root_turn_id: u64 = 0,
    request_fingerprint: [32]u8 = [_]u8{0} ** 32,
    message: []u8,
    root_user_intent_context: []u8 = &.{},
    root_user_messages: [][]u8 = &.{},
    root_user_evidence_complete: bool = false,
    permission_mode: types.PermissionMode = .full_access,
    created_at_ms: i64,
    memorial_report: ?memorial.Report = null,

    pub fn deinit(self: *ActiveWork, alloc: Allocator) void {
        mem_utils.free(alloc, self.id);
        mem_utils.free(alloc, self.message);
        if (self.root_user_intent_context.len > 0) {
            mem_utils.free(alloc, self.root_user_intent_context);
        }
        owned_strings.freeStringSlice(alloc, self.root_user_messages);
        self.* = undefined;
    }

    pub fn clone(self: ActiveWork, alloc: Allocator) !ActiveWork {
        const id = try mem_utils.dupe(alloc, self.id);
        errdefer mem_utils.free(alloc, id);
        const message = try mem_utils.dupe(alloc, self.message);
        errdefer mem_utils.free(alloc, message);
        const context = try mem_utils.dupe(alloc, self.root_user_intent_context);
        errdefer mem_utils.free(alloc, context);
        return .{
            .id = id,
            .root_turn_id = self.root_turn_id,
            .request_fingerprint = self.request_fingerprint,
            .message = message,
            .root_user_intent_context = context,
            .root_user_messages = try domain.cloneStrings(alloc, self.root_user_messages),
            .root_user_evidence_complete = self.root_user_evidence_complete,
            .permission_mode = self.permission_mode,
            .created_at_ms = self.created_at_ms,
            .memorial_report = self.memorial_report,
        };
    }

    pub fn queuedMessage(
        self: ActiveWork,
        alloc: Allocator,
        parent_id: []const u8,
        instructions: []const u8,
    ) !domain.QueuedMessage {
        const id = try mem_utils.dupe(alloc, self.id);
        errdefer mem_utils.free(alloc, id);
        const source_id = try mem_utils.dupe(alloc, parent_id);
        errdefer mem_utils.free(alloc, source_id);
        const content = try mem_utils.dupe(alloc, self.message);
        errdefer mem_utils.free(alloc, content);
        const overlay: []u8 = if (instructions.len == 0)
            &.{}
        else
            try mem_utils.dupe(alloc, instructions);
        errdefer if (overlay.len > 0) mem_utils.free(alloc, overlay);
        const root_context = try mem_utils.dupe(alloc, self.root_user_intent_context);
        errdefer if (root_context.len > 0) mem_utils.free(alloc, root_context);
        return .{
            .id = id,
            .root_turn_id = self.root_turn_id,
            .source_id = source_id,
            .content = content,
            .system_prompt_overlay = overlay,
            .root_user_intent_context = root_context,
            .root_user_messages = try domain.cloneStrings(alloc, self.root_user_messages),
            .root_user_evidence_complete = self.root_user_evidence_complete,
            .created_at_ms = self.created_at_ms,
        };
    }
};

pub const Child = struct {
    id: []u8,
    kind: Kind,
    phase: Phase,
    work_generation: u64 = 0,
    active: ?ActiveWork = null,
    last_work_id: ?[]u8 = null,
    last_root_turn_id: u64 = 0,
    last_request_fingerprint: ?[32]u8 = null,
    last_outcome: ?Outcome = null,
    last_failure: ?types.ModelFailureDiagnostic = null,
    user_cancelled: bool = false,
    origin: ?resource_contract.Origin = null,
    last_memorial_report: ?memorial.Report = null,
    ended_at_ms: ?i64 = null,

    pub fn deinit(self: *Child, alloc: Allocator) void {
        mem_utils.free(alloc, self.id);
        switch (self.kind) {
            .one_off => {},
            .persistent => |*persistent| persistent.deinit(alloc),
        }
        if (self.active) |*active| active.deinit(alloc);
        if (self.last_work_id) |id| mem_utils.free(alloc, id);
        if (self.origin) |origin| deinitOrigin(alloc, origin);
        self.* = undefined;
    }

    pub fn agentName(self: Child) ?[]const u8 {
        return switch (self.kind) {
            .one_off => null,
            .persistent => |persistent| persistent.agent,
        };
    }

    pub fn instructions(self: Child) []const u8 {
        return switch (self.kind) {
            .one_off => "",
            .persistent => |persistent| persistent.instructions,
        };
    }
};

pub const Registry = struct {
    parent_id: []u8,
    generation: u64 = 0,
    children: []Child = &.{},

    pub fn init(alloc: Allocator, parent_id: []const u8) !Registry {
        domain.validateId(parent_id) catch return error.InvalidParentId;
        return .{ .parent_id = try mem_utils.dupe(alloc, parent_id) };
    }

    pub fn deinit(self: *Registry, alloc: Allocator) void {
        mem_utils.free(alloc, self.parent_id);
        for (self.children) |*child| child.deinit(alloc);
        if (self.children.len > 0) mem_utils.free(alloc, self.children);
        self.* = undefined;
    }

    pub fn findById(self: *Registry, child_id: []const u8) ?*Child {
        for (self.children) |*child| {
            if (std.mem.eql(u8, child.id, child_id)) return child;
        }
        return null;
    }

    pub fn findPersistent(self: *Registry, agent: []const u8) ?*Child {
        for (self.children) |*child| {
            const name = child.agentName() orelse continue;
            if (std.mem.eql(u8, name, agent)) return child;
        }
        return null;
    }

    const OperationMatch = enum { none, active, last };

    fn matchOperation(child: Child, root_turn_id: u64, operation_id: []const u8) OperationMatch {
        if (child.active) |active| {
            if (active.root_turn_id == root_turn_id and std.mem.eql(u8, active.id, operation_id)) return .active;
        }
        if (child.last_work_id) |work_id| {
            if (child.last_root_turn_id == root_turn_id and std.mem.eql(u8, work_id, operation_id)) return .last;
        }
        return .none;
    }

    pub fn findByOperation(
        self: *Registry,
        root_turn_id: u64,
        operation_id: []const u8,
    ) ?*Child {
        for (self.children) |*child| {
            if (matchOperation(child.*, root_turn_id, operation_id) != .none) return child;
        }
        return null;
    }

    pub fn operationFingerprint(child: Child, root_turn_id: u64, operation_id: []const u8) ?[32]u8 {
        return switch (matchOperation(child, root_turn_id, operation_id)) {
            .active => child.active.?.request_fingerprint,
            .last => child.last_request_fingerprint,
            .none => null,
        };
    }

    pub fn appendOneOff(
        self: *Registry,
        alloc: Allocator,
        child_id: []const u8,
        active: ActiveWork,
    ) !void {
        try self.insert(alloc, child_id, null, "", active, null);
    }

    pub fn appendPersistent(
        self: *Registry,
        alloc: Allocator,
        child_id: []const u8,
        agent: []const u8,
        instructions: []const u8,
        active: ActiveWork,
    ) !void {
        try self.insert(alloc, child_id, agent, instructions, active, null);
    }

    pub fn appendIdlePersistent(
        self: *Registry,
        alloc: Allocator,
        child_id: []const u8,
        agent: []const u8,
        instructions: []const u8,
        origin: resource_contract.Origin,
    ) !void {
        try self.insert(alloc, child_id, agent, instructions, null, origin);
    }

    /// Appends a child that is running when `active` is given and idle otherwise.
    fn insert(
        self: *Registry,
        alloc: Allocator,
        child_id: []const u8,
        agent: ?[]const u8,
        instructions: []const u8,
        active: ?ActiveWork,
        origin: ?resource_contract.Origin,
    ) !void {
        if (agent) |name| {
            if (self.findPersistent(name) != null) return error.AgentAlreadyExists;
        }
        var child: Child = .{
            .id = try mem_utils.dupe(alloc, child_id),
            .kind = .one_off,
            .phase = if (active != null) .running else .idle,
            .work_generation = if (active != null) 1 else 0,
        };
        errdefer child.deinit(alloc);
        if (agent) |name| child.kind = .{ .persistent = try PersistentIdentity.init(alloc, name, instructions) };
        if (active) |work| child.active = try work.clone(alloc);
        if (origin) |value| child.origin = try cloneOrigin(alloc, value);
        try self.appendChild(alloc, child);
    }

    fn appendChild(self: *Registry, alloc: Allocator, child: Child) !void {
        if (self.children.len >= max_children) return error.CapacityExceeded;
        if (self.findById(child.id) != null) return error.ChildAlreadyExists;
        const next = try alloc.alloc(Child, self.children.len + 1);
        @memcpy(next[0..self.children.len], self.children);
        next[self.children.len] = child;
        if (self.children.len > 0) mem_utils.free(alloc, self.children);
        self.children = next;
        self.generation +|= 1;
    }

    pub fn startIdlePersistent(
        self: *Registry,
        alloc: Allocator,
        agent: []const u8,
        instructions: ?[]const u8,
        active: ActiveWork,
    ) !*Child {
        const child = self.findPersistent(agent) orelse return error.ChildNotFound;
        switch (child.phase) {
            .idle => {},
            .queued, .running, .awaiting_approval => return error.ChildBusy,
            .finished, .interrupted => return error.ChildFinished,
        }
        if (child.work_generation != 0 or child.last_work_id != null or child.last_outcome != null) return error.ChildFinished;
        var next_active = try active.clone(alloc);
        errdefer next_active.deinit(alloc);
        const next_instructions: ?[]u8 = if (instructions) |value|
            try mem_utils.dupe(alloc, value)
        else
            null;
        if (next_instructions) |value| {
            const persistent = &child.kind.persistent;
            if (persistent.instructions.len > 0) mem_utils.free(alloc, persistent.instructions);
            persistent.instructions = value;
        }
        child.active = next_active;
        child.phase = .running;
        child.work_generation +|= 1;
        self.generation +|= 1;
        return child;
    }

    pub fn finish(
        self: *Registry,
        alloc: Allocator,
        root_turn_id: u64,
        child_id: []const u8,
        work_id: []const u8,
        outcome: Outcome,
        failure: ?types.ModelFailureDiagnostic,
    ) !void {
        const child = self.findById(child_id) orelse return error.ChildNotFound;
        const active = child.active orelse return error.StaleWork;
        if (active.root_turn_id != root_turn_id or !std.mem.eql(u8, active.id, work_id)) return error.StaleWork;
        if (failure != null and outcome != .failed) return error.InvalidState;
        const next_work_id = active.id;
        if (child.last_work_id) |old| mem_utils.free(alloc, old);
        child.last_work_id = next_work_id;
        child.last_root_turn_id = active.root_turn_id;
        child.last_request_fingerprint = active.request_fingerprint;
        child.last_outcome = outcome;
        child.last_failure = failure;
        child.last_memorial_report = active.memorial_report;
        child.ended_at_ms = io_mod.milliTimestamp();
        child.active.?.id = &.{};
        child.active.?.deinit(alloc);
        child.active = null;
        child.phase = .finished;
        self.generation +|= 1;
    }

    pub fn interruptActive(self: *Registry, alloc: Allocator) void {
        var changed = false;
        for (self.children) |*child| {
            if (!child.phase.isLive()) continue;
            if (child.active) |active| {
                if (child.last_work_id) |old| mem_utils.free(alloc, old);
                child.last_work_id = active.id;
                child.last_root_turn_id = active.root_turn_id;
                child.last_request_fingerprint = active.request_fingerprint;
                child.last_outcome = .interrupted;
                child.last_failure = null;
                child.last_memorial_report = active.memorial_report;
                child.ended_at_ms = null;
                child.active.?.id = &.{};
                child.active.?.deinit(alloc);
                child.active = null;
            }
            child.phase = .interrupted;
            changed = true;
        }
        if (changed) self.generation +|= 1;
    }
};

pub const Store = struct {
    sessions: *session_store.Store,
    parent_id: []const u8,
    options: session_child_store.Options = .{},

    pub fn acquireLock(self: Store, alloc: Allocator) !io_mod.TimedAdvisoryLock {
        var capability = try self.sessions.openSubagentControlCapabilityWritable(
            alloc,
            self.parent_id,
            self.options,
        );
        defer capability.deinit();
        return capability.acquireTimedAdvisoryLock(
            .subagent_control,
            lock_file,
            lock_deadline_ms,
        );
    }

    pub fn load(self: Store, alloc: Allocator) !Registry {
        var capability = try self.sessions.openSubagentControlCapabilityReadOnly(
            alloc,
            self.parent_id,
            self.options,
        );
        defer capability.deinit();
        var file = capability.openFileReadOnly(
            alloc,
            .subagent_control,
            state_file,
        ) catch |err| {
            if (err == error.FileNotFound) return Registry.init(alloc, self.parent_id);
            return err;
        };
        defer file.deinit();
        const bytes = try file.readToEnd(alloc, max_state_bytes);
        defer mem_utils.free(alloc, bytes);
        return parseRegistry(alloc, bytes, self.parent_id);
    }

    pub fn save(self: Store, alloc: Allocator, registry: Registry) !void {
        if (!std.mem.eql(u8, registry.parent_id, self.parent_id)) {
            return error.InvalidParentId;
        }
        const bytes = try renderRegistry(alloc, registry);
        defer mem_utils.free(alloc, bytes);
        if (bytes.len > max_state_bytes) return error.StateTooLarge;
        var capability = try self.sessions.openSubagentControlCapabilityWritable(
            alloc,
            self.parent_id,
            self.options,
        );
        defer capability.deinit();
        var entry = try capability.atomicReplace(
            alloc,
            .subagent_control,
            state_file,
            bytes,
        );
        entry.deinit(alloc);
    }

    /// Reconciles durable terminal registry facts without consulting histories or UI.
    /// Caller holds the parent registry lock. Failed publication leaves this source intact.
    pub fn reconcileMemorials(self: Store, alloc: Allocator, registry: Registry) !void {
        var entries: std.ArrayList(memorial.Entry) = .empty;
        defer entries.deinit(alloc);
        for (registry.children) |child| {
            const outcome = child.last_outcome orelse continue;
            const work_id = child.last_work_id orelse continue;
            if (child.active != null) continue;
            if (!try childWorkspaceMatches(alloc, self.sessions, child.id)) continue;
            if (!try self.ownsChildSession(alloc, child.id)) return error.InvalidParentId;
            try entries.append(alloc, .{
                .parent_id = .init(registry.parent_id),
                .child_id = .init(child.id),
                .name = .init(child.agentName() orelse child.id),
                .root_turn_id = child.last_root_turn_id,
                .work_id = .init(work_id),
                .work_generation = child.work_generation,
                .outcome = @enumFromInt(@intFromEnum(outcome)),
                .ended_at_ms = child.ended_at_ms,
                .report = child.last_memorial_report,
            });
        }
        if (entries.items.len == 0) return;
        return memorial_store.publish(alloc, self.sessions.home_dir, self.sessions.workspace_root, entries.items);
    }

    pub fn markChildSession(
        self: Store,
        alloc: Allocator,
        child_id: []const u8,
    ) !void {
        if (try self.ownerParent(alloc, child_id)) |parent| {
            defer mem_utils.free(alloc, parent);
            if (!std.mem.eql(u8, parent, self.parent_id)) return error.InvalidParentId;
            return;
        }
        var bytes: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&bytes);
        try bytes.writer.writeAll("{\"schema_version\":1,\"parent_id\":");
        try std.json.Stringify.value(self.parent_id, .{}, &bytes.writer);
        try bytes.writer.writeAll("}");
        var capability = try self.sessions.openSubagentControlCapabilityWritable(
            alloc,
            child_id,
            self.options,
        );
        defer capability.deinit();
        var entry = try capability.atomicReplace(
            alloc,
            .subagent_control,
            owner_marker_file,
            bytes.written(),
        );
        entry.deinit(alloc);
    }

    pub fn ownsChildSession(self: Store, alloc: Allocator, child_id: []const u8) !bool {
        const parent = (try self.ownerParent(alloc, child_id)) orelse return false;
        defer mem_utils.free(alloc, parent);
        return std.mem.eql(u8, parent, self.parent_id);
    }

    fn ownerParent(self: Store, alloc: Allocator, child_id: []const u8) !?[]u8 {
        var capability = try self.sessions.openSubagentControlCapabilityReadOnly(alloc, child_id, self.options);
        defer capability.deinit();
        var file = capability.openFileReadOnly(alloc, .subagent_control, owner_marker_file) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer file.deinit();
        const bytes = try file.readToEnd(alloc, max_state_bytes);
        defer mem_utils.free(alloc, bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        const source = try object(parsed.value);
        try exactFields(source, &.{ "schema_version", "parent_id" });
        if (try unsigned(source, "schema_version") != 1) return error.InvalidState;
        const parent = try string(source, "parent_id");
        domain.validateId(parent) catch return error.InvalidState;
        return try mem_utils.dupe(alloc, parent);
    }
};

/// Startup-only collector: no histories, model calls, or inference from visibility.
/// Other processes may own running parents, so only committed terminal facts qualify.
pub fn reconcileProjectMemorials(alloc: Allocator, sessions: *session_store.Store) !void {
    var candidates = sessions.readOnlyCandidates();
    while (try candidates.nextId(alloc, null)) |parent_id| {
        defer mem_utils.free(alloc, parent_id);
        var capability = (try sessions.openListedSubagentControlReadOnly(alloc, parent_id)) orelse continue;
        defer capability.deinit();
        var file = capability.openFileReadOnly(alloc, .subagent_control, state_file) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer file.deinit();
        const store: Store = .{ .sessions = sessions, .parent_id = parent_id };
        // Load under the lock so only the parent's committed terminal facts
        // are published, never a live parent's stale view.
        var lock = try store.acquireLock(alloc);
        defer lock.release();
        var registry = try store.load(alloc);
        defer registry.deinit(alloc);
        try store.reconcileMemorials(alloc, registry);
    }
}

fn childWorkspaceMatches(alloc: Allocator, sessions: *session_store.Store, child_id: []const u8) !bool {
    try domain.validateId(child_id);
    const root = sessions.canonical_root.sessions orelse return error.SessionNotFound;
    var dir: io_mod.VerifiedDir = .{
        .dir = root.dir.openDir(io_mod.getIo(), child_id, .{ .follow_symlinks = false }) catch |err| switch (err) {
            // Deleting a source session is supported after snapshots/resources and
            // cemetery entries have committed independently. Never remove its stone
            // or infer a workspace from a missing source; continue other records.
            error.FileNotFound => return false,
            else => return err,
        },
    };
    defer dir.close();
    var metadata = (try session_log.readConversationMetadata(alloc, &dir)) orelse return error.InvalidSessionFormat;
    defer metadata.deinit();
    if (!std.mem.eql(u8, metadata.value.id, child_id) or !metadata.value.subagent_child) return error.InvalidSessionFormat;
    return std.mem.eql(u8, session_store_paths.normalizeWorkspaceRoot(metadata.value.workspace_root), session_store_paths.normalizeWorkspaceRoot(sessions.workspace_root));
}

/// Returns true for a child owner marker or a durable child identity. Any
/// unreadable marker fails closed so a child cannot become externally
/// resumable because its private metadata is damaged.
pub fn isManagedChildSession(
    sessions: session_store.Store,
    alloc: Allocator,
    session_id: []const u8,
) !bool {
    if (try hasManagedChildMarker(sessions, alloc, session_id)) return true;
    return loadChildIdentity(sessions, alloc, session_id);
}

/// Reuses discovery's validated identity while retaining all child-marker checks.
pub fn isDiscoveredManagedChildSession(
    sessions: session_store.Store,
    alloc: Allocator,
    session_id: []const u8,
    subagent_child: ?bool,
) !bool {
    if (subagent_child == true) return true;
    var capability = sessions.openListedSubagentControlReadOnly(alloc, session_id) catch |err| switch (err) {
        error.SessionNotFound => return false,
        else => return err,
    };
    defer if (capability) |*value| value.deinit();
    if (capability) |*value| {
        if (try capabilityHasManagedChildMarker(alloc, value)) return true;
    }
    if (subagent_child) |identity| return identity;
    return loadChildIdentity(sessions, alloc, session_id);
}

fn loadChildIdentity(
    sessions: session_store.Store,
    alloc: Allocator,
    session_id: []const u8,
) !bool {
    return sessions.loadSubagentChildIdentity(alloc, session_id) catch |err| switch (err) {
        error.SessionNotFound => false,
        else => return err,
    };
}

/// Checks only the immutable child owner marker. Callers that already hold a
/// loaded session use its durable `subagent_child` bit and this marker-only
/// check rather than reopening session state.
pub fn hasManagedChildMarker(
    sessions: session_store.Store,
    alloc: Allocator,
    session_id: []const u8,
) !bool {
    var capability = sessions.openSubagentControlCapabilityReadOnly(
        alloc,
        session_id,
        .{},
    ) catch |err| return switch (err) {
        error.SessionNotFound => false,
        else => err,
    };
    defer capability.deinit();
    return capabilityHasManagedChildMarker(alloc, &capability);
}

pub fn capabilityHasManagedChildMarker(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
) !bool {
    var owner = capability.openFileReadOnly(
        alloc,
        .subagent_control,
        owner_marker_file,
    ) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    owner.deinit();
    return true;
}

fn renderRegistry(alloc: Allocator, registry: Registry) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    const writer = &out.writer;
    try writer.print("{{\"schema_version\":{d},\"parent_id\":", .{schema_version});
    try std.json.Stringify.value(registry.parent_id, .{}, writer);
    try writer.print(",\"generation\":{d},\"children\":[", .{registry.generation});
    for (registry.children, 0..) |child, index| {
        if (index != 0) try writer.writeByte(',');
        try renderChild(writer, child);
    }
    try writer.writeAll("]}");
    return out.toOwnedSlice();
}

fn renderChild(writer: *std.Io.Writer, child: Child) !void {
    try writer.writeAll("{\"id\":");
    try std.json.Stringify.value(child.id, .{}, writer);
    try writer.writeAll(",\"kind\":");
    try std.json.Stringify.value(@tagName(child.kind), .{}, writer);
    try writer.writeAll(",\"persistent\":");
    switch (child.kind) {
        .one_off => try writer.writeAll("null"),
        .persistent => |persistent| {
            try writer.writeAll("{\"agent\":");
            try std.json.Stringify.value(persistent.agent, .{}, writer);
            try writer.writeAll(",\"instructions\":");
            try std.json.Stringify.value(persistent.instructions, .{}, writer);
            try writer.writeByte('}');
        },
    }
    try writer.writeAll(",\"phase\":");
    try std.json.Stringify.value(@tagName(child.phase), .{}, writer);
    try writer.print(",\"work_generation\":{d},\"active\":", .{child.work_generation});
    if (child.active) |active| try renderActive(writer, active) else try writer.writeAll("null");
    try writer.writeAll(",\"last_work_id\":");
    try json_comparison.writeOptionalString(writer, child.last_work_id);
    try writer.print(",\"last_root_turn_id\":{d}", .{child.last_root_turn_id});
    try writer.writeAll(",\"last_request_fingerprint\":");
    if (child.last_request_fingerprint) |fingerprint| {
        const fingerprint_hex = std.fmt.bytesToHex(fingerprint, .lower);
        try std.json.Stringify.value(&fingerprint_hex, .{}, writer);
    } else try writer.writeAll("null");
    try writer.writeAll(",\"last_outcome\":");
    try json_comparison.writeOptionalString(writer, if (child.last_outcome) |outcome| @tagName(outcome) else null);
    try writer.writeAll(",\"last_failure\":");
    try json_comparison.writeOptionalString(writer, if (child.last_failure) |*failure| failure.view() else null);
    try writer.print(",\"user_cancelled\":{}", .{child.user_cancelled});
    try writer.writeAll(",\"origin\":");
    try std.json.Stringify.value(child.origin, .{}, writer);
    try writer.writeAll(",\"last_memorial_report\":");
    try std.json.Stringify.value(child.last_memorial_report, .{}, writer);
    try writer.writeAll(",\"ended_at_ms\":");
    try std.json.Stringify.value(child.ended_at_ms, .{}, writer);
    try writer.writeByte('}');
}

fn renderActive(writer: *std.Io.Writer, active: ActiveWork) !void {
    try writer.writeAll("{\"id\":");
    try std.json.Stringify.value(active.id, .{}, writer);
    try writer.print(",\"root_turn_id\":{d}", .{active.root_turn_id});
    try writer.writeAll(",\"request_fingerprint\":\"");
    const fingerprint_hex = std.fmt.bytesToHex(active.request_fingerprint, .lower);
    try writer.writeAll(&fingerprint_hex);
    try writer.writeByte('"');
    try writer.writeAll(",\"message\":");
    try std.json.Stringify.value(active.message, .{}, writer);
    try writer.writeAll(",\"root_user_intent_context\":");
    try std.json.Stringify.value(active.root_user_intent_context, .{}, writer);
    try writer.writeAll(",\"root_user_messages\":[");
    for (active.root_user_messages, 0..) |message, index| {
        if (index != 0) try writer.writeByte(',');
        try std.json.Stringify.value(message, .{}, writer);
    }
    try writer.print(
        "],\"root_user_evidence_complete\":{},\"permission_mode\":\"{s}\",\"created_at_ms\":{d},\"memorial_report\":",
        .{ active.root_user_evidence_complete, active.permission_mode.id(), active.created_at_ms },
    );
    try std.json.Stringify.value(active.memorial_report, .{}, writer);
    try writer.writeByte('}');
}

const child_fields = [_][]const u8{ "id", "kind", "persistent", "phase", "work_generation", "active", "last_work_id", "last_request_fingerprint", "last_outcome", "last_failure", "last_root_turn_id", "origin", "last_memorial_report", "ended_at_ms", "user_cancelled" };
const active_fields = [_][]const u8{ "id", "request_fingerprint", "message", "root_user_intent_context", "root_user_messages", "root_user_evidence_complete", "permission_mode", "created_at_ms", "root_turn_id", "memorial_report" };

fn parseRegistry(alloc: Allocator, bytes: []const u8, parent_id: []const u8) !Registry {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const root = try object(parsed.value);
    try exactFields(root, &.{ "schema_version", "parent_id", "generation", "children" });
    if (try unsigned(root, "schema_version") != schema_version) return error.UnsupportedSchema;
    const stored_parent = try string(root, "parent_id");
    if (!std.mem.eql(u8, stored_parent, parent_id)) return error.InvalidParentId;
    const values = root.get("children").?;
    if (values != .array or values.array.items.len > max_children) return error.InvalidState;
    var registry = try Registry.init(alloc, parent_id);
    errdefer registry.deinit(alloc);
    registry.generation = try unsigned(root, "generation");
    const children = try alloc.alloc(Child, values.array.items.len);
    var built: usize = 0;
    var children_owned = true;
    errdefer if (children_owned) {
        for (children[0..built]) |*child| child.deinit(alloc);
        mem_utils.free(alloc, children);
    };
    for (values.array.items) |value| {
        children[built] = try parseChild(alloc, value);
        built += 1;
    }
    registry.children = children;
    children_owned = false;
    try validateRegistry(registry);
    return registry;
}

fn parseChild(alloc: Allocator, value: std.json.Value) !Child {
    const source = try object(value);
    try exactFields(source, &child_fields);
    const failure: ?types.ModelFailureDiagnostic = if (try optionalString(source, "last_failure")) |raw| blk: {
        if (raw.len == 0 or raw.len > types.ModelFailureDiagnostic.max_bytes or
            !text_utils.isTerminalSafe(raw)) return error.InvalidState;
        break :blk types.ModelFailureDiagnostic.init(raw);
    } else null;
    const id_value = try string(source, "id");
    domain.validateId(id_value) catch return error.InvalidState;
    const kind_name = try string(source, "kind");
    const phase = std.meta.stringToEnum(Phase, try string(source, "phase")) orelse return error.InvalidState;
    const persistent_value = source.get("persistent").?;
    var kind = if (std.mem.eql(u8, kind_name, "one_off")) blk: {
        if (persistent_value != .null) return error.InvalidState;
        break :blk Kind.one_off;
    } else if (std.mem.eql(u8, kind_name, "persistent"))
        Kind{ .persistent = try parsePersistent(alloc, persistent_value) }
    else
        return error.InvalidState;
    errdefer switch (kind) {
        .one_off => {},
        .persistent => |*persistent| persistent.deinit(alloc),
    };
    const active_value = source.get("active").?;
    var active = if (active_value == .null) null else try parseActive(alloc, active_value);
    errdefer if (active) |*item| item.deinit(alloc);
    const id = try mem_utils.dupe(alloc, id_value);
    errdefer mem_utils.free(alloc, id);
    const last_work_id = try optionalStringAlloc(alloc, source, "last_work_id");
    errdefer if (last_work_id) |work_id| mem_utils.free(alloc, work_id);
    const origin = try parseOrigin(alloc, source.get("origin").?);
    errdefer if (origin) |item| deinitOrigin(alloc, item);
    const user_cancelled = source.get("user_cancelled").?;
    if (user_cancelled != .bool) return error.InvalidState;
    return .{
        .id = id,
        .kind = kind,
        .phase = phase,
        .work_generation = try unsigned(source, "work_generation"),
        .active = active,
        .last_work_id = last_work_id,
        .last_root_turn_id = try unsigned(source, "last_root_turn_id"),
        .last_request_fingerprint = if (try optionalString(source, "last_request_fingerprint")) |raw|
            try parseFingerprint(raw)
        else
            null,
        .last_outcome = if (try optionalString(source, "last_outcome")) |raw|
            std.meta.stringToEnum(Outcome, raw) orelse return error.InvalidState
        else
            null,
        .last_failure = failure,
        .user_cancelled = user_cancelled.bool,
        .origin = origin,
        .last_memorial_report = try parseOptionalReport(source.get("last_memorial_report").?),
        .ended_at_ms = try optionalTimestamp(source.get("ended_at_ms").?),
    };
}

fn parseOptionalReport(value: std.json.Value) !?memorial.Report {
    return if (value == .null) null else memorial.Report.parse(value) catch return error.InvalidState;
}

fn optionalTimestamp(value: std.json.Value) !?i64 {
    return switch (value) {
        .null => null,
        .integer => value.integer,
        else => error.InvalidState,
    };
}

pub fn cloneOrigin(alloc: Allocator, origin: resource_contract.Origin) !resource_contract.Origin {
    const snapshot_id = try mem_utils.dupe(alloc, origin.snapshot_id);
    errdefer mem_utils.free(alloc, snapshot_id);
    const source_child_id = try mem_utils.dupe(alloc, origin.source_child_id);
    errdefer mem_utils.free(alloc, source_child_id);
    const asset = if (origin.asset) |value| try mem_utils.dupe(alloc, value) else null;
    errdefer if (asset) |value| mem_utils.free(alloc, value);
    return .{ .snapshot_id = snapshot_id, .source_child_id = source_child_id, .asset = asset, .version = if (origin.version) |value| try mem_utils.dupe(alloc, value) else null };
}

pub fn deinitOrigin(alloc: Allocator, origin: resource_contract.Origin) void {
    mem_utils.free(alloc, origin.snapshot_id);
    mem_utils.free(alloc, origin.source_child_id);
    if (origin.asset) |value| mem_utils.free(alloc, value);
    if (origin.version) |value| mem_utils.free(alloc, value);
}

fn parseOrigin(alloc: Allocator, value: std.json.Value) !?resource_contract.Origin {
    if (value == .null) return null;
    const source = try object(value);
    try exactFields(source, &.{ "snapshot_id", "source_child_id", "asset", "version" });
    const snapshot_id = try string(source, "snapshot_id");
    const source_child_id = try string(source, "source_child_id");
    if (!resource_contract.validOpaqueId(snapshot_id)) return error.InvalidState;
    domain.validateId(source_child_id) catch return error.InvalidState;
    const asset = try optionalString(source, "asset");
    const version = try optionalString(source, "version");
    if ((asset == null) != (version == null)) return error.InvalidState;
    if (asset) |name| if (!resource_contract.validIdentifier(name) or !resource_contract.validIdentifier(version.?)) return error.InvalidState;
    return try cloneOrigin(alloc, .{ .snapshot_id = snapshot_id, .source_child_id = source_child_id, .asset = asset, .version = version });
}

fn parsePersistent(alloc: Allocator, value: std.json.Value) !PersistentIdentity {
    const source = try object(value);
    try exactFields(source, &.{ "agent", "instructions" });
    const agent = try string(source, "agent");
    if (!domain.validAgentName(agent)) return error.InvalidState;
    const instructions = try string(source, "instructions");
    if (!domain.validInstructions(instructions)) return error.InvalidState;
    return PersistentIdentity.init(alloc, agent, instructions);
}

fn parseActive(alloc: Allocator, value: std.json.Value) !ActiveWork {
    const source = try object(value);
    try exactFields(source, &active_fields);
    const report = try parseOptionalReport(source.get("memorial_report").?);
    const messages_value = source.get("root_user_messages").?;
    if (messages_value != .array or messages_value.array.items.len > domain.max_admission_items) return error.InvalidState;
    const messages = try alloc.alloc([]u8, messages_value.array.items.len);
    var built: usize = 0;
    errdefer {
        for (messages[0..built]) |message| mem_utils.free(alloc, message);
        mem_utils.free(alloc, messages);
    }
    for (messages_value.array.items) |message| {
        if (message != .string) return error.InvalidState;
        messages[built] = try mem_utils.dupe(alloc, message.string);
        built += 1;
    }
    const evidence = source.get("root_user_evidence_complete").?;
    if (evidence != .bool) return error.InvalidState;
    const created = source.get("created_at_ms").?;
    if (created != .integer) return error.InvalidState;
    const permission_mode = types.PermissionMode.parse(try string(source, "permission_mode")) orelse return error.InvalidState;
    return .{
        .id = try mem_utils.dupe(alloc, try string(source, "id")),
        .root_turn_id = try unsigned(source, "root_turn_id"),
        .request_fingerprint = try parseFingerprint(try string(source, "request_fingerprint")),
        .message = try mem_utils.dupe(alloc, try string(source, "message")),
        .root_user_intent_context = try mem_utils.dupe(alloc, try string(source, "root_user_intent_context")),
        .root_user_messages = messages,
        .root_user_evidence_complete = evidence.bool,
        .permission_mode = permission_mode,
        .created_at_ms = created.integer,
        .memorial_report = report,
    };
}

fn validateRegistry(registry: Registry) !void {
    for (registry.children, 0..) |child, index| {
        if (child.phase.isLive() != (child.active != null)) return error.InvalidState;
        if (child.last_failure != null and (child.last_outcome != .failed or child.last_work_id == null)) return error.InvalidState;
        for (registry.children[0..index]) |prior| {
            if (std.mem.eql(u8, prior.id, child.id)) return error.InvalidState;
            if (child.agentName()) |agent| {
                if (prior.agentName()) |prior_agent| {
                    if (std.mem.eql(u8, prior_agent, agent)) return error.InvalidState;
                }
            }
        }
    }
}

fn object(value: std.json.Value) !std.json.ObjectMap {
    return if (value == .object) value.object else error.InvalidState;
}

fn exactFields(source: std.json.ObjectMap, allowed: []const []const u8) !void {
    var iterator = source.iterator();
    while (iterator.next()) |entry| {
        for (allowed) |name| {
            if (std.mem.eql(u8, entry.key_ptr.*, name)) break;
        } else return error.InvalidState;
    }
    if (source.count() != allowed.len) return error.InvalidState;
}

fn string(source: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = source.get(name) orelse return error.InvalidState;
    return if (value == .string) value.string else error.InvalidState;
}

fn optionalString(source: std.json.ObjectMap, name: []const u8) !?[]const u8 {
    const value = source.get(name) orelse return error.InvalidState;
    return switch (value) {
        .null => null,
        .string => value.string,
        else => error.InvalidState,
    };
}

fn optionalStringAlloc(alloc: Allocator, source: std.json.ObjectMap, name: []const u8) !?[]u8 {
    return if (try optionalString(source, name)) |value| try mem_utils.dupe(alloc, value) else null;
}

fn unsigned(source: std.json.ObjectMap, name: []const u8) !u64 {
    const value = source.get(name) orelse return error.InvalidState;
    return switch (value) {
        .integer => if (value.integer >= 0) @intCast(value.integer) else error.InvalidState,
        .number_string => std.fmt.parseInt(u64, value.number_string, 10) catch error.InvalidState,
        else => error.InvalidState,
    };
}

fn parseFingerprint(raw: []const u8) ![32]u8 {
    if (raw.len != 64) return error.InvalidState;
    var result: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&result, raw) catch return error.InvalidState;
    return result;
}

test "subagent failure and self-report survive reload and terminal work cannot be replaced" {
    const alloc = std.testing.allocator;
    const parent_id = "01J00000000000000000000000";
    const child_id = "01J00000000000000000000001";
    var registry = try Registry.init(alloc, parent_id);
    defer registry.deinit(alloc);
    var active = ActiveWork{
        .id = try alloc.dupe(u8, "work-1"),
        .message = try alloc.dupe(u8, "review"),
        .created_at_ms = 1,
    };
    defer active.deinit(alloc);
    active.memorial_report = try memorial.Report.init("编译失败", "检查了持久化", "交给后人");
    try registry.appendPersistent(alloc, child_id, "reviewer", "", active);
    const failure = types.ModelFailureDiagnostic.init("agent_turn_failed: SessionCommitFailed");
    try std.testing.expectError(error.StaleWork, registry.finish(alloc, 0, child_id, "other", .failed, failure));
    try registry.finish(alloc, 0, child_id, "work-1", .failed, failure);
    const encoded = try renderRegistry(alloc, registry);
    defer alloc.free(encoded);
    var restored = try parseRegistry(alloc, encoded, parent_id);
    defer restored.deinit(alloc);
    try std.testing.expectEqualStrings(failure.view(), restored.children[0].last_failure.?.view());

    alloc.free(active.id);
    active.id = try alloc.dupe(u8, "work-2");
    try std.testing.expectError(error.ChildFinished, restored.startIdlePersistent(alloc, "reviewer", null, active));
    try std.testing.expectError(error.StaleWork, restored.finish(alloc, 0, child_id, "work-2", .completed, null));
    try std.testing.expectEqualStrings(failure.view(), restored.children[0].last_failure.?.view());
    try std.testing.expectEqualStrings("编译失败", restored.children[0].last_memorial_report.?.cause.slice());
    try std.testing.expect(restored.children[0].ended_at_ms != null);
    try std.testing.expect(restored.findByOperation(42, "work-1") == null);
    try std.testing.expect(restored.findByOperation(0, "work-1") != null);
}

test "registry decoder accepts only the current schema and rejects inconsistent state" {
    const alloc = std.testing.allocator;
    const parent_id = "01J00000000000000000000000";
    var registry = try Registry.init(alloc, parent_id);
    defer registry.deinit(alloc);
    try registry.appendOneOff(alloc, "01J00000000000000000000001", .{ .id = @constCast("work-1"), .message = @constCast("review"), .created_at_ms = 1 });
    try registry.finish(alloc, 0, "01J00000000000000000000001", "work-1", .failed, types.ModelFailureDiagnostic.init("agent_turn_failed: SessionCommitFailed"));
    try registry.appendPersistent(alloc, "01J00000000000000000000002", "reviewer", "", .{ .id = @constCast("work-2"), .message = @constCast("review"), .created_at_ms = 1 });
    const encoded = try renderRegistry(alloc, registry);
    defer alloc.free(encoded);
    var restored = try parseRegistry(alloc, encoded, parent_id);
    restored.deinit(alloc);

    const cases = [_]struct { target: enum { root, failed, running }, key: []const u8, value: ?std.json.Value, expected: anyerror }{
        .{ .target = .root, .key = "schema_version", .value = .{ .integer = 6 }, .expected = error.UnsupportedSchema },
        .{ .target = .root, .key = "schema_version", .value = .{ .integer = 99 }, .expected = error.UnsupportedSchema },
        .{ .target = .failed, .key = "last_failure", .value = .{ .string = "x" ** (types.ModelFailureDiagnostic.max_bytes + 1) }, .expected = error.InvalidState },
        .{ .target = .failed, .key = "last_failure", .value = .{ .string = "unsafe\x1b[31m" }, .expected = error.InvalidState },
        .{ .target = .failed, .key = "last_failure", .value = .{ .integer = 7 }, .expected = error.InvalidState },
        .{ .target = .failed, .key = "user_cancelled", .value = null, .expected = error.InvalidState },
        .{ .target = .running, .key = "phase", .value = .{ .string = "interrupted" }, .expected = error.InvalidState },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded, .{});
        defer parsed.deinit();
        const children = parsed.value.object.getPtr("children").?.array.items;
        const target = switch (case.target) {
            .root => &parsed.value,
            .failed => &children[0],
            .running => &children[1],
        };
        if (case.value) |value| target.object.getPtr(case.key).?.* = value else _ = target.object.orderedRemove(case.key);
        const mutated = try std.json.Stringify.valueAlloc(alloc, parsed.value, .{});
        defer alloc.free(mutated);
        try std.testing.expectError(case.expected, parseRegistry(alloc, mutated, parent_id));
    }
}

test "named child starts once and every terminal outcome requires a new identity" {
    const alloc = std.testing.allocator;
    for (std.enums.values(Outcome)) |outcome| {
        var registry = try Registry.init(alloc, "parent");
        defer registry.deinit(alloc);
        try registry.appendIdlePersistent(alloc, "child", "reviewer", "Review carefully.", .{ .snapshot_id = "snapshot", .source_child_id = "source" });
        const active: ActiveWork = .{ .id = @constCast("work"), .message = @constCast("review"), .created_at_ms = 1 };
        const child = try registry.startIdlePersistent(alloc, "reviewer", null, active);
        try std.testing.expectEqual(Phase.running, child.phase);
        try std.testing.expectError(error.ChildBusy, registry.startIdlePersistent(alloc, "reviewer", null, active));
        try registry.finish(alloc, 0, "child", "work", outcome, null);
        try std.testing.expectEqual(Phase.finished, registry.children[0].phase);
        try std.testing.expectError(error.ChildFinished, registry.startIdlePersistent(alloc, "reviewer", "Must not revive.", active));
        try std.testing.expectEqualStrings("Review carefully.", registry.children[0].instructions());
        try registry.appendIdlePersistent(alloc, "descendant", "descendant", "", .{ .snapshot_id = "snapshot", .source_child_id = "child" });
        _ = try registry.startIdlePersistent(alloc, "descendant", null, active);
        try std.testing.expect(registry.children[1].active.?.memorial_report == null);
    }
}

test "child registry preserves interrupted work, terminal root ownership and reports across reload" {
    const alloc = std.testing.allocator;
    var registry = try Registry.init(alloc, "root-owner-session");
    defer registry.deinit(alloc);
    const report = try memorial.Report.init("完成", "修好了边界", "再会");
    try registry.appendPersistent(alloc, "owned-child", "reviewer", "", .{
        .id = @constCast("work-a"),
        .root_turn_id = 11,
        .request_fingerprint = [_]u8{7} ** 32,
        .message = @constCast("first"),
        .created_at_ms = 1,
        .memorial_report = report,
    });
    try std.testing.expectError(error.StaleWork, registry.finish(alloc, 22, "owned-child", "work-a", .cancelled, null));
    var queued = try registry.children[0].active.?.queuedMessage(alloc, registry.parent_id, "");
    defer queued.deinit(alloc);
    try std.testing.expectEqualStrings("first", queued.content);
    try std.testing.expectEqual(@as(u64, 11), queued.root_turn_id);
    registry.interruptActive(alloc);
    const encoded = try renderRegistry(alloc, registry);
    defer alloc.free(encoded);
    var restored = try parseRegistry(alloc, encoded, registry.parent_id);
    defer restored.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 11), restored.children[0].last_root_turn_id);
    try std.testing.expectEqualStrings("再会", restored.children[0].last_memorial_report.?.last_words.slice());
    try std.testing.expect(restored.children[0].ended_at_ms == null);
    try std.testing.expectEqual(Phase.interrupted, restored.children[0].phase);
    try std.testing.expect(restored.children[0].active == null);
    try std.testing.expectEqual(Outcome.interrupted, restored.children[0].last_outcome.?);
    try std.testing.expectEqualStrings("work-a", restored.children[0].last_work_id.?);
    try std.testing.expectEqual([_]u8{7} ** 32, restored.children[0].last_request_fingerprint.?);
    try std.testing.expectError(error.ChildFinished, restored.startIdlePersistent(alloc, "reviewer", null, .{
        .id = @constCast("work-b"),
        .message = @constCast("second"),
        .created_at_ms = 2,
    }));
}
