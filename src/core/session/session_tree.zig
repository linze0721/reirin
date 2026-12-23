//! Authoritative conversation graph. Once tree-head exists, events.jsonl is
//! legacy input only. The atomic head publishes an immutable graph and its
//! protocol-valid selected-path projection together. Session preferences,
//! permissions and accounting remain session-scoped, not rewindable grants.
const std = @import("std");
const test_tier = @import("test_tier");
const builtin = @import("builtin");
const mem_utils = @import("../shared/mem_utils.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const event_mod = @import("session_event.zig");
const session = @import("session.zig");
const children = @import("session_child_store.zig");
const results = @import("result_store.zig");

const Allocator = std.mem.Allocator;
pub const NodeId = u64;
const head_file = "tree-head";
const max_bytes = 64 * 1024 * 1024;
const max_nodes = 100_000;
const closure_text = "This tool call has no result at the selected conversation boundary. It was not executed by navigation. Do not retry it without a new user request.";

const Node = struct {
    id: NodeId,
    parent_id: NodeId,
    frame: []const u8,
    coverage_id: NodeId = 0,
    label: ?[]const u8 = null,
    checkpoint: ?[]const u8 = null,
    /// Workspace bytes captured immediately before a user entry was sent.
    /// Only user nodes carry it; it is never derived from the parent's after bytes.
    before_checkpoint: ?[]const u8 = null,
    close_before: bool = false,
};
const Document = struct {
    version: u8 = 1,
    revision: u64 = 0,
    selected: NodeId = 0,
    close_tail: bool = false,
    root_checkpoint: ?[]const u8 = null,
    nodes: []Node = &.{},
};

const AppendSource = struct {
    file: std.Io.File,
    revision: u64,
    committed_bytes: u64,
    last_seq: u64,
};

pub const Entry = struct {
    id: NodeId,
    parent_id: NodeId,
    kind: std.meta.Tag(event_mod.ConversationEvent),
    timestamp_ms: i64,
    text: []const u8,
    label: ?[]const u8,
    checkpoint: ?[]const u8,
    before_checkpoint: ?[]const u8,
    selected: bool,
};

/// Owns dynamic strings; fixed labels have static lifetime. Call deinit.
/// No pointers into the graph or decode scratch escape.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    revision: u64,
    selected: NodeId,
    root_checkpoint: ?[]const u8,
    entries: []Entry,

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// The caller owns editor_user and checkpoint and frees them with deinit.
pub const Navigation = struct {
    selected: NodeId,
    editor_user: ?session.UserTurn = null,
    checkpoint: ?[]u8 = null,

    pub fn deinit(self: *Navigation, alloc: Allocator) void {
        if (self.editor_user) |user| session.freeUserTurn(alloc, user);
        if (self.checkpoint) |value| mem_utils.free(alloc, value);
        self.* = undefined;
    }
};

pub const PublicationBoundary = enum { events_synced, tree_synced, metadata_synced, head_synced };

/// Transaction owners can inject a crash after each durable publication step.
pub const PublicationHook = struct {
    context: ?*anyopaque = null,
    callback: ?*const fn (?*anyopaque, PublicationBoundary) anyerror!void = null,

    fn reached(self: PublicationHook, point: PublicationBoundary) !void {
        if (self.callback) |callback| try callback(self.context, point);
    }
};

/// An unpublished, fully written generation. The session writer lock must
/// remain held until commit/deinit. Unsuccessful preparation cannot select it.
pub const Publication = struct {
    dir: io_mod.VerifiedDir, // borrowed from the owning session writer
    base_revision: u64,
    next_revision: u64,
    committed: bool = false,
    test_operations: if (builtin.is_test) ?*io_mod.DurableOps else void = if (builtin.is_test) null else {},
    hook: PublicationHook = .{},

    pub fn deinit(self: *Publication) void {
        if (!self.committed) {
            // A post-rename sync failure may already have selected this pair.
            // Never remove it, nor a generation published by a later owner.
            const current = revision(&self.dir) catch return;
            if ((current orelse 0) == self.base_revision) {
                var buffer: [64]u8 = undefined;
                for ([_][]const u8{ ".json", ".jsonl" }) |suffix| {
                    const name = generation_name(&buffer, self.next_revision, suffix) catch unreachable;
                    self.dir.dir.deleteFile(io_mod.getIo(), name) catch {};
                }
            }
        }
        self.* = undefined;
    }

    pub fn open_events(self: *Publication) !std.Io.File {
        var name: [64]u8 = undefined;
        return raw_open(&self.dir, try generation_name(&name, self.next_revision, ".jsonl"), .read_write);
    }

    pub fn commit(self: *Publication, alloc: Allocator) !void {
        if (self.committed or ((try revision(&self.dir)) orelse 0) != self.base_revision) return error.SessionTreeRevisionConflict;
        if (self.base_revision == 0) {
            const codec = @import("session_codec.zig");
            const metadata_bytes = try read_file(alloc, &self.dir, "session.json");
            defer mem_utils.free(alloc, metadata_bytes);
            var metadata = try codec.decodeSessionMetadata(alloc, metadata_bytes);
            defer metadata.deinit();
            metadata.value.conversation_tree = true;
            const guarded = try codec.encodeSessionMetadata(alloc, metadata.value);
            defer mem_utils.free(alloc, guarded);
            try replace(alloc, &self.dir, "session.json", guarded, self.test_operations);
            try self.hook.reached(.metadata_synced);
        }
        var head_buf: [32]u8 = undefined;
        try replace(alloc, &self.dir, head_file, try std.fmt.bufPrint(&head_buf, "{d}\n", .{self.next_revision}), self.test_operations);
        self.committed = true;
        try self.hook.reached(.head_synced);
        // Cleanup cannot turn an acknowledged publication into an ordinary
        // failed navigation. The next prepare must reclaim successfully before
        // it may create another pair, so repeated failures cannot grow storage.
        reclaim_generations(&self.dir, self.next_revision) catch |err| {
            telemetry.log(.warn, "session", .{}, "tree generation cleanup deferred revision={d} err={s}", .{ self.next_revision, @errorName(err) });
        };
    }
};

pub const Tree = struct {
    arena: std.heap.ArenaAllocator,
    doc: Document,
    test_operations: if (builtin.is_test) ?*io_mod.DurableOps else void = if (builtin.is_test) null else {},
    publication_hook: PublicationHook = .{},
    /// Borrowed user metadata sidecar for restoring a selected user's draft.
    user_meta: ?*const @import("session_user_meta.zig").Index = null,

    pub fn deinit(self: *Tree) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Imports a linear log only when there is no authoritative tree head.
    /// Loading is read-only. The caller must own the session writer to publish.
    pub fn load(alloc: Allocator, dir: *io_mod.VerifiedDir) !Tree {
        var arena = std.heap.ArenaAllocator.init(alloc);
        var arena_owned = true;
        errdefer if (arena_owned) mem_utils.deinit_arena(arena);
        const a = arena.allocator();
        // Input and validation are temporary, never children of the graph arena.
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        if (try open_generation(dir, ".json", .read_only)) |pinned| {
            var file = pinned.file;
            defer file.close(io_mod.getIo());
            const rev = pinned.revision;
            const bytes = try io_mod.readFileToEnd(alloc, &file, max_bytes);
            defer mem_utils.free(alloc, bytes);
            const doc = try std.json.parseFromSliceLeaky(Document, a, bytes, .{ .allocate = .alloc_always });
            if (doc.version != 1 or doc.revision != rev or doc.nodes.len > max_nodes or doc.selected > doc.nodes.len) return error.InvalidSessionTree;
            for (doc.nodes, 0..) |node, index| {
                if (node.id != index + 1 or node.parent_id >= node.id or node.coverage_id >= node.id) return error.InvalidSessionTree;
                if (node.coverage_id != 0 and !is_ancestor(doc.nodes, node.coverage_id, node.parent_id)) return error.InvalidSessionTree;
                _ = scratch.reset(.retain_capacity);
                _ = try decode(scratch.allocator(), node.frame);
                if (node.label) |label| try validate_reference(label);
                if (node.checkpoint) |checkpoint| try validate_reference(checkpoint);
                if (node.before_checkpoint) |checkpoint| try validate_reference(checkpoint);
            }
            if (doc.root_checkpoint) |checkpoint| try validate_reference(checkpoint);
            return .{ .arena = arena, .doc = doc };
        }
        var tree = Tree{ .arena = arena, .doc = .{} };
        arena_owned = false;
        errdefer tree.deinit();
        // The arena's address changed; take its allocator again.
        const bytes = try read_file(alloc, dir, "events.jsonl");
        defer mem_utils.free(alloc, bytes);
        try tree.append(bytes);
        return tree;
    }

    pub fn snapshot(self: *Tree, alloc: Allocator) !Snapshot {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer mem_utils.deinit_arena(arena);
        const a = arena.allocator();
        const entries = try a.alloc(Entry, self.doc.nodes.len);
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        for (self.doc.nodes, entries) |node, *entry| {
            _ = scratch.reset(.retain_capacity);
            const frame = try decode(scratch.allocator(), node.frame);
            entry.* = .{
                .id = node.id,
                .parent_id = node.parent_id,
                .kind = std.meta.activeTag(frame.event),
                .timestamp_ms = frame.timestamp_ms,
                .text = switch (frame.event) {
                    .user => |v| try mem_utils.dupe(a, v.text),
                    .assistant => |v| try mem_utils.dupe(a, v.text),
                    .tool_call => |v| try mem_utils.dupe(a, v.tool_name),
                    .tool_result => |v| try mem_utils.dupe(a, v.preview orelse v.tool_name),
                    .steering => |v| try mem_utils.dupe(a, v.text),
                    .cot_review => "CoT review corrected this step",
                    .context_checkpoint => |v| try mem_utils.dupe(a, v.summary),
                    .turn_completed => "turn completed",
                    .interrupted => "interrupted",
                },
                .label = if (node.label) |v| try mem_utils.dupe(a, v) else null,
                .checkpoint = if (node.checkpoint) |v| try mem_utils.dupe(a, v) else null,
                .before_checkpoint = if (node.before_checkpoint) |v| try mem_utils.dupe(a, v) else null,
                .selected = node.id == self.doc.selected,
            };
        }
        const root_checkpoint = if (self.doc.root_checkpoint) |v| try mem_utils.dupe(a, v) else null;
        return .{ .arena = arena, .revision = self.doc.revision, .selected = self.doc.selected, .root_checkpoint = root_checkpoint, .entries = entries };
    }

    pub fn select(self: *Tree, alloc: Allocator, target: NodeId) !Navigation {
        if (target > self.doc.nodes.len) return error.SessionTreeNodeNotFound;
        var result = Navigation{ .selected = target };
        var scratch = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer scratch.deinit();
        errdefer result.deinit(alloc);
        var checkpoint = if (target == 0) self.doc.root_checkpoint else self.doc.nodes[@intCast(target - 1)].checkpoint;
        if (target != 0) {
            const frame = try decode(scratch.allocator(), self.doc.nodes[@intCast(target - 1)].frame);
            if (frame.event == .user) {
                const user = frame.event.user;
                const fields = @import("session_user_meta.zig").merge(.{ .skills = user.skills, .presentation_id = user.presentation_id, .root_turn_id = user.root_turn_id }, self.user_meta, frame.timestamp_ms, user.text);
                result.editor_user = try session.dupeUserTurn(alloc, .{
                    .text = @constCast(user.text),
                    .images = @constCast(user.images),
                    .skills = fields.skills,
                    .presentation_id = fields.presentation_id,
                    .root_turn_id = fields.root_turn_id,
                });
                result.selected = self.doc.nodes[@intCast(target - 1)].parent_id;
                // A user's before bytes are not its parent's after bytes.
                checkpoint = self.doc.nodes[@intCast(target - 1)].before_checkpoint;
            }
        }
        result.checkpoint = if (checkpoint) |v| try mem_utils.dupe(alloc, v) else null;
        self.doc.selected = result.selected;
        self.doc.close_tail = true;
        return result;
    }

    /// Makes this tree an independent selected-path root for a new session.
    /// Source graph storage and source child/work authority are never retained.
    pub fn retain_selected_path(self: *Tree) !void {
        const a = self.arena.allocator();
        var scratch = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer scratch.deinit();
        var path: std.ArrayList(NodeId) = .empty;
        var id = self.doc.selected;
        while (id != 0) {
            try path.append(a, id);
            id = self.doc.nodes[@intCast(id - 1)].parent_id;
        }
        std.mem.reverse(NodeId, path.items);
        const nodes = try a.alloc(Node, path.items.len);
        for (path.items, nodes, 0..) |old_id, *node, index| {
            node.* = self.doc.nodes[@intCast(old_id - 1)];
            node.id = index + 1;
            node.parent_id = index;
            if (node.coverage_id != 0) {
                for (path.items[0..index], 0..) |ancestor, position| if (ancestor == node.coverage_id) {
                    node.coverage_id = position + 1;
                    break;
                };
            }
            _ = scratch.reset(.retain_capacity);
            var frame = try decode(scratch.allocator(), node.frame);
            if (frame.event == .user) frame.event.user.work_id = null;
            node.frame = try event_mod.encodeConversationFrame(a, frame);
        }
        self.doc.nodes = nodes;
        self.doc.selected = nodes.len;
        self.doc.revision = 0;
    }

    pub fn set_label(self: *Tree, target: NodeId, label: ?[]const u8) !void {
        if (target == 0 or target > self.doc.nodes.len) return error.SessionTreeNodeNotFound;
        if (label) |v| try validate_reference(v);
        self.doc.nodes[@intCast(target - 1)].label = if (label) |v| try self.arena.allocator().dupe(u8, v) else null;
    }

    pub fn associate_checkpoint(self: *Tree, target: NodeId, checkpoint: []const u8) !void {
        if (target > self.doc.nodes.len) return error.SessionTreeNodeNotFound;
        try validate_reference(checkpoint);
        const existing = if (target == 0) self.doc.root_checkpoint else self.doc.nodes[@intCast(target - 1)].checkpoint;
        if (existing) |value| {
            if (!std.mem.eql(u8, value, checkpoint)) return error.SessionTreeCheckpointAlreadyAssociated;
            return;
        }
        const value = try self.arena.allocator().dupe(u8, checkpoint);
        if (target == 0) self.doc.root_checkpoint = value else self.doc.nodes[@intCast(target - 1)].checkpoint = value;
    }

    /// Binds the bytes captured before a user entry was sent. User nodes only.
    pub fn associate_before_checkpoint(self: *Tree, target: NodeId, checkpoint: []const u8) !void {
        if (target == 0 or target > self.doc.nodes.len) return error.SessionTreeNodeNotFound;
        try validate_reference(checkpoint);
        const node = &self.doc.nodes[@intCast(target - 1)];
        var scratch = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer scratch.deinit();
        const frame = try decode(scratch.allocator(), node.frame);
        if (frame.event != .user) return error.SessionTreeCheckpointTargetInvalid;
        if (node.before_checkpoint) |value| {
            if (!std.mem.eql(u8, value, checkpoint)) return error.SessionTreeCheckpointAlreadyAssociated;
            return;
        }
        node.before_checkpoint = try self.arena.allocator().dupe(u8, checkpoint);
    }

    /// Appends encoded conversation frames to the selected leaf, never siblings.
    pub fn append(self: *Tree, bytes: []const u8) !void {
        _ = try self.append_from_seq(bytes, null);
    }

    fn append_from_seq(self: *Tree, bytes: []const u8, last_seq: ?u64) !bool {
        if (bytes.len == 0) return true;
        if (bytes[bytes.len - 1] != '\n') return error.TruncatedEventFrame;
        const a = self.arena.allocator();
        var scratch = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer scratch.deinit();
        const temporary = scratch.allocator();
        var validation = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer validation.deinit();
        var mapping: std.ArrayList(NodeId) = .empty;
        var mapped = last_seq == null;
        if (last_seq == null) try self.project_into(temporary, null, &mapping, null);
        var seq = last_seq orelse mapping.items.len;
        var nodes = std.ArrayList(Node).fromOwnedSlice(self.doc.nodes);
        var selected = self.doc.selected;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        var close_before = self.doc.close_tail;
        var projection_unchanged = true;
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            if (nodes.items.len >= max_nodes) return error.SessionTreeTooLarge;
            const frame_bytes = try std.fmt.allocPrint(a, "{s}\n", .{line});
            _ = validation.reset(.retain_capacity);
            const frame = try decode(validation.allocator(), frame_bytes);
            seq = try std.math.add(u64, seq, 1);
            if (frame.seq != seq) return error.InvalidSessionTree;
            const coverage: NodeId = if (frame.event == .context_checkpoint and frame.event.context_checkpoint.covers_through_seq != 0) blk: {
                // Ordinary writer appends need no historical sequence map.
                // Checkpoints alone need the map, including synthetic closures.
                if (!mapped) {
                    try self.project_into(temporary, null, &mapping, null);
                    if (mapping.items.len != last_seq.?) return error.InvalidSessionTree;
                    for (nodes.items[self.doc.nodes.len..]) |node| try mapping.append(temporary, node.id);
                    mapped = true;
                }
                const covered_seq = frame.event.context_checkpoint.covers_through_seq;
                if (covered_seq > mapping.items.len) return error.InvalidSessionTree;
                const covered_id = mapping.items[@intCast(covered_seq - 1)];
                // Projection binds coverage to the last occurrence of an
                // anchor, which can also own synthetic boundary frames.
                for (mapping.items[@intCast(covered_seq)..]) |mapped_id| {
                    if (mapped_id == covered_id) {
                        projection_unchanged = false;
                        break;
                    }
                }
                break :blk covered_id;
            } else 0;
            const id: NodeId = nodes.items.len + 1;
            try nodes.append(a, .{ .id = id, .parent_id = selected, .frame = frame_bytes, .coverage_id = coverage, .close_before = close_before });
            // Appending may relocate the backing allocation. Keep the old
            // selected path readable until a later checkpoint requests its
            // sequence map; selected and the visible node count stay unchanged.
            self.doc.nodes = nodes.items[0..self.doc.nodes.len];
            close_before = false;
            if (mapped) try mapping.append(temporary, id);
            selected = id;
        }
        self.doc.nodes = try nodes.toOwnedSlice(a);
        self.doc.selected = selected;
        self.doc.close_tail = false;
        return projection_unchanged;
    }

    /// Writes an unpublished pair. Callers may hydrate and validate everything
    /// needed for installation before Publication.commit changes authority.
    pub fn prepare(self: *Tree, alloc: Allocator, dir: *io_mod.VerifiedDir) !Publication {
        return self.prepare_with_log(alloc, dir, null);
    }

    /// Extends the writer's already validated selected projection. The source
    /// must pin this freshly loaded graph's revision under the writer lock.
    /// Never append in place: readers own an immutable inode and its exact EOF.
    /// Full generation bytes still get written; avoiding that requires a new
    /// reader contract, not just an append-only graph manifest.
    pub fn prepare_append(self: *Tree, alloc: Allocator, dir: *io_mod.VerifiedDir, source: AppendSource, bytes: []const u8) !Publication {
        if (source.revision != self.doc.revision or (try revision(dir)) != source.revision) return error.SessionTreeRevisionConflict;
        if (try source.file.length(io_mod.getIo()) != source.committed_bytes) return error.SessionWriterChanged;
        // Moving a synthetic tail closure before the first appended node can
        // change its timestamp and result artifacts. Preserve full projection
        // for that first append after navigation/fork, then reuse later heads.
        if (self.doc.close_tail) {
            try self.append(bytes);
            return self.prepare(alloc, dir);
        }
        if (!try self.append_from_seq(bytes, source.last_seq)) return self.prepare(alloc, dir);
        const length = std.math.add(u64, source.committed_bytes, bytes.len) catch return error.SessionTreeTooLarge;
        if (length > max_bytes) return error.SessionTreeTooLarge;
        const log = try alloc.alloc(u8, @intCast(length));
        defer mem_utils.free(alloc, log);
        const prefix_len: usize = @intCast(source.committed_bytes);
        if (try source.file.readPositionalAll(io_mod.getIo(), log[0..prefix_len], 0) != prefix_len) return error.InvalidSessionTree;
        @memcpy(log[prefix_len..], bytes);
        return self.prepare_with_log(alloc, dir, log);
    }

    fn prepare_with_log(self: *Tree, alloc: Allocator, dir: *io_mod.VerifiedDir, appended_log: ?[]const u8) !Publication {
        const current = (try revision(dir)) orelse 0;
        if (current != self.doc.revision) return error.SessionTreeRevisionConflict;
        try reclaim_generations(dir, current);
        var publication = Publication{ .dir = dir.*, .base_revision = current, .next_revision = try std.math.add(u64, current, 1), .test_operations = self.test_operations, .hook = self.publication_hook };
        errdefer publication.deinit();
        var mapping: std.ArrayList(NodeId) = .empty;
        defer mapping.deinit(alloc);
        const projected = if (appended_log == null) try self.project(alloc, dir, &mapping) else null;
        defer if (projected) |log| mem_utils.free(alloc, log);
        const log = appended_log orelse projected.?;
        if (log.len > max_bytes) return error.SessionTreeTooLarge;
        var next = self.doc;
        next.revision = publication.next_revision;
        var output: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&output);
        try std.json.Stringify.value(next, .{}, &output.writer);
        if (output.written().len > max_bytes) return error.SessionTreeTooLarge;
        var name_buf: [64]u8 = undefined;
        try replace(alloc, dir, try generation_name(&name_buf, next.revision, ".jsonl"), log, self.test_operations);
        try self.publication_hook.reached(.events_synced);
        try replace(alloc, dir, try generation_name(&name_buf, next.revision, ".json"), output.written(), self.test_operations);
        try self.publication_hook.reached(.tree_synced);
        return publication;
    }

    pub fn publish(self: *Tree, alloc: Allocator, dir: *io_mod.VerifiedDir) !void {
        var publication = try self.prepare(alloc, dir);
        defer publication.deinit();
        try publication.commit(alloc);
        self.doc.revision = publication.next_revision;
    }

    /// Captures the selected projection without publishing a head or repairing
    /// a file. Used to recover a registered root admission after compaction.
    pub fn selectedProjection(self: *Tree, alloc: Allocator, dir: *io_mod.VerifiedDir) !struct { events: []u8, seq: u64 } {
        var mapping: std.ArrayList(NodeId) = .empty;
        defer mapping.deinit(alloc);
        const events = try self.project(alloc, dir, &mapping);
        return .{ .events = events, .seq = @intCast(mapping.items.len) };
    }

    /// Generates a linear view; synthetic boundary failures never enter the
    /// graph and never execute a tool. A new user after a historical partial
    /// turn closes that turn before starting the new branch.
    fn project(self: *Tree, alloc: Allocator, dir: ?*io_mod.VerifiedDir, mapping: *std.ArrayList(NodeId)) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer mem_utils.deinitWriter(&out);
        try self.project_into(alloc, dir, mapping, &out.writer);
        return out.toOwnedSlice();
    }

    fn project_into(self: *Tree, alloc: Allocator, dir: ?*io_mod.VerifiedDir, mapping: *std.ArrayList(NodeId), out: ?*std.Io.Writer) !void {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer mem_utils.deinit_arena(arena);
        const a = arena.allocator();
        var path: std.ArrayList(NodeId) = .empty;
        var id = self.doc.selected;
        while (id != 0) {
            if (id > self.doc.nodes.len) return error.InvalidSessionTree;
            try path.append(a, id);
            id = self.doc.nodes[@intCast(id - 1)].parent_id;
        }
        std.mem.reverse(NodeId, path.items);
        var pending: std.ArrayList(event_mod.ConversationToolCall) = .empty;
        var turn_open = false;
        var timestamp: i64 = 0;
        for (path.items) |node_id| {
            const node = self.doc.nodes[@intCast(node_id - 1)];
            var frame = try decode(a, node.frame);
            timestamp = frame.timestamp_ms;
            if ((frame.event == .user or node.close_before) and turn_open) {
                try close_turn(a, alloc, dir, out, mapping, &pending, timestamp);
                turn_open = false;
            }
            if (out != null and frame.event == .context_checkpoint) {
                frame.event.context_checkpoint.covers_through_seq = 0;
                if (node.coverage_id != 0) {
                    for (mapping.items, 0..) |mapped, index| if (mapped == node.coverage_id) {
                        frame.event.context_checkpoint.covers_through_seq = index + 1;
                    };
                }
            }
            frame.seq = mapping.items.len + 1;
            try emit(a, alloc, out, mapping, node_id, frame);
            switch (frame.event) {
                .user => turn_open = true,
                .turn_completed, .interrupted => {
                    turn_open = false;
                    pending.clearRetainingCapacity();
                },
                .tool_call => |call| try pending.append(a, call),
                .tool_result => |result| {
                    for (pending.items, 0..) |call, index| if (std.mem.eql(u8, call.call_id, result.call_id)) {
                        _ = pending.orderedRemove(index);
                        break;
                    };
                },
                else => {},
            }
        }
        if (turn_open and self.doc.close_tail) try close_turn(a, alloc, dir, out, mapping, &pending, timestamp);
    }
};

fn close_turn(a: Allocator, alloc: Allocator, dir: ?*io_mod.VerifiedDir, out: ?*std.Io.Writer, mapping: *std.ArrayList(NodeId), pending: *std.ArrayList(event_mod.ConversationToolCall), timestamp: i64) !void {
    var capability: ?children.SessionChildCapability = null;
    defer if (capability) |*value| value.deinit();
    if (dir) |d| {
        const path = try io_mod.dirRealpathAlloc(a, d.dir, ".");
        capability = try children.SessionChildCapability.init(a, d.dir, path, .writable);
    }
    const anchor = if (mapping.items.len == 0) 0 else mapping.items[mapping.items.len - 1];
    for (pending.items) |call| {
        const handle = if (capability) |*c| try results.storeLargeResultManaged(a, c, call.call_id, call.tool_name, closure_text) else "projection-only";
        try emit(a, alloc, out, mapping, anchor, .{ .seq = mapping.items.len + 1, .timestamp_ms = timestamp, .event = .{ .tool_result = .{
            .call_id = call.call_id,
            .tool_name = call.tool_name,
            .status = .failure,
            .artifact_ref = handle,
            .stored_bytes = closure_text.len,
            .output_bytes = closure_text.len,
            .completeness = .complete,
            .preview = closure_text,
        } } });
    }
    pending.clearRetainingCapacity();
    try emit(a, alloc, out, mapping, anchor, .{ .seq = mapping.items.len + 1, .timestamp_ms = timestamp, .event = .{ .turn_completed = .{} } });
}

fn emit(a: Allocator, alloc: Allocator, out: ?*std.Io.Writer, mapping: *std.ArrayList(NodeId), id: NodeId, frame: event_mod.ConversationEnvelope) !void {
    if (out) |writer| {
        const encoded = try event_mod.encodeConversationFrame(a, frame);
        try writer.writeAll(encoded);
    }
    try mapping.append(alloc, id);
}

fn decode(alloc: Allocator, bytes: []const u8) !event_mod.ConversationEnvelope {
    const parsed = try event_mod.decodeConversationFrame(alloc, bytes);
    // All calls use an arena whose lifetime owns the parsed allocation.
    return parsed.value;
}

fn is_ancestor(nodes: []const Node, ancestor: NodeId, target: NodeId) bool {
    var id = target;
    while (id != 0) {
        if (id == ancestor) return true;
        id = nodes[@intCast(id - 1)].parent_id;
    }
    return false;
}

fn validate_reference(value: []const u8) !void {
    if (value.len == 0 or value.len > 512 or !std.unicode.utf8ValidateSlice(value) or std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidSessionTreeReference;
}

fn generation_number(name: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, name, "tree-")) return null;
    const suffix: []const u8 = if (std.mem.endsWith(u8, name, ".jsonl")) ".jsonl" else if (std.mem.endsWith(u8, name, ".json")) ".json" else return null;
    const digits = name[5 .. name.len - suffix.len];
    if (digits.len == 0 or digits[0] == '0') return null;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
    return std.fmt.parseInt(u64, digits, 10) catch null;
}

/// Only storage generations are reclaimed. Every sibling remains in the
/// current graph. Open read descriptors continue to own their unlinked inode.
fn reclaim_generations(dir: *io_mod.VerifiedDir, current: u64) !void {
    if (current <= 2) return;
    const Candidate = struct { number: u64, log: bool };
    var changed = false;
    while (true) {
        var batch: [256]Candidate = undefined;
        var count: usize = 0;
        {
            var scan = try dir.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false });
            defer scan.close(io_mod.getIo());
            var entries = scan.iterate();
            while (try entries.next(io_mod.getIo())) |entry| {
                const number = generation_number(entry.name) orelse continue;
                if (number >= current - 1) continue;
                if (entry.kind != .file) return error.SessionPathUnsafe;
                batch[count] = .{ .number = number, .log = std.mem.endsWith(u8, entry.name, ".jsonl") };
                count += 1;
                if (count == batch.len) break;
            }
        }
        // Do not mutate a directory while iterating it: platforms differ in
        // whether deleting an entry can skip a subsequent directory cookie.
        for (batch[0..count]) |candidate| {
            var buffer: [64]u8 = undefined;
            try dir.dir.deleteFile(io_mod.getIo(), try generation_name(&buffer, candidate.number, if (candidate.log) ".jsonl" else ".json"));
            changed = true;
        }
        if (count < batch.len) break;
    }
    if (changed) try io_mod.syncVerifiedDir(dir.dir);
}

fn generation_name(buffer: []u8, rev: u64, suffix: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "tree-{d}{s}", .{ rev, suffix });
}

pub fn events_name(buffer: []u8, rev: ?u64) ![]const u8 {
    return if (rev) |value| generation_name(buffer, value, ".jsonl") else "events.jsonl";
}

/// No allocator is needed on the file-open path. A malformed head fails closed.
pub fn revision(dir: *io_mod.VerifiedDir) !?u64 {
    var file = raw_open(dir, head_file, .read_only) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io_mod.getIo());
    var bytes: [32]u8 = undefined;
    const len = try file.length(io_mod.getIo());
    if (len < 2 or len > bytes.len) return error.InvalidSessionTree;
    const count = try file.readPositionalAll(io_mod.getIo(), bytes[0..@intCast(len)], 0);
    if (count != len or bytes[count - 1] != '\n') return error.InvalidSessionTree;
    const value = std.fmt.parseInt(u64, bytes[0 .. count - 1], 10) catch return error.InvalidSessionTree;
    if (value == 0) return error.InvalidSessionTree;
    return value;
}

pub const PinnedEvents = struct {
    file: std.Io.File,
    revision: ?u64,
};

/// The returned descriptor pins exactly revision, even after reclamation.
pub fn pin_events(dir: *io_mod.VerifiedDir, mode: std.Io.Dir.OpenFileOptions.Mode) !PinnedEvents {
    if (try open_generation(dir, ".jsonl", mode)) |pinned| return .{ .file = pinned.file, .revision = pinned.revision };
    return .{ .file = try raw_open(dir, "events.jsonl", mode), .revision = null };
}

const PinnedGeneration = struct { file: std.Io.File, revision: u64 };

fn open_generation(dir: *io_mod.VerifiedDir, suffix: []const u8, mode: std.Io.Dir.OpenFileOptions.Mode) !?PinnedGeneration {
    for (0..3) |_| {
        const captured = (try revision(dir)) orelse return null;
        if (try open_captured_generation(dir, captured, suffix, mode)) |file| return .{ .file = file, .revision = captured };
    }
    return error.SessionTreeRevisionConflict;
}

/// A null result means reclamation won the head-to-open race. Absence at an
/// unchanged head is corruption, not permission to fall back to legacy data.
fn open_captured_generation(dir: *io_mod.VerifiedDir, captured: u64, suffix: []const u8, mode: std.Io.Dir.OpenFileOptions.Mode) !?std.Io.File {
    var buffer: [64]u8 = undefined;
    return raw_open(dir, try generation_name(&buffer, captured, suffix), mode) catch |err| switch (err) {
        error.FileNotFound => if ((try revision(dir)) != captured) null else error.InvalidSessionTree,
        else => err,
    };
}

/// All native conversation readers resolve through this authority switch.
pub fn open_events(dir: *io_mod.VerifiedDir, mode: std.Io.Dir.OpenFileOptions.Mode) !std.Io.File {
    return (try pin_events(dir, mode)).file;
}

fn raw_open(dir: *io_mod.VerifiedDir, name: []const u8, mode: std.Io.Dir.OpenFileOptions.Mode) !std.Io.File {
    // Rejects a FIFO or device before any blocking open: a plain open of a
    // FIFO would wait forever for a writer.
    var file = io_mod.openExistingRegularFile(dir.dir, name, mode) catch |err| switch (err) {
        error.DurablePathUnsafe, error.SymLinkLoop, error.IsDir, error.NotDir => return error.SessionPathUnsafe,
        else => return err,
    };
    errdefer file.close(io_mod.getIo());
    const stat = try file.stat(io_mod.getIo());
    if (stat.kind != .file or stat.nlink > 1 or (mode != .read_only and stat.nlink != 1)) return error.SessionPathUnsafe;
    if (mode != .read_only and (@import("builtin").os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o600)) return error.PrivateStatePermissionsUnsupported;
    return file;
}

fn read_file(alloc: Allocator, dir: *io_mod.VerifiedDir, name: []const u8) ![]u8 {
    var file = try raw_open(dir, name, .read_only);
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, max_bytes);
}

fn replace(alloc: Allocator, dir: *io_mod.VerifiedDir, name: []const u8, bytes: []const u8, operations: if (builtin.is_test) ?*io_mod.DurableOps else void) !void {
    if (comptime builtin.is_test) {
        if (operations) |observed| {
            try io_mod.durableReplaceVerifiedWithOps(alloc, dir, name, bytes, observed.*);
            return;
        }
    }
    try io_mod.durableReplaceVerified(alloc, dir, name, bytes);
}

/// Copies data artifacts, never mutable execution registries, locks, proofs,
/// or grants. The target must remain unpublished until the copy succeeds.
pub fn copy_artifacts(alloc: Allocator, source: *io_mod.VerifiedDir, target: *io_mod.VerifiedDir) !void {
    var budget: u64 = 1024 * 1024 * 1024;
    for ([_][]const u8{ "images", "tool-results", "artifacts" }) |name| {
        try copy_directory(alloc, source, target, name, &budget, 0);
    }
    for ([_]struct { parent: []const u8, child: []const u8 }{
        .{ .parent = "logs", .child = "commands" },
        .{ .parent = "background", .child = "logs" },
    }) |route| {
        var input = source.dir.openDir(io_mod.getIo(), route.parent, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer input.close(io_mod.getIo());
        var src = io_mod.VerifiedDir{ .dir = input };
        var dst = try io_mod.openOrCreateVerifiedPrivateDir(target, route.parent);
        defer dst.close();
        try copy_directory(alloc, &src, &dst, route.child, &budget, 0);
    }
}

fn copy_directory(alloc: Allocator, source: *io_mod.VerifiedDir, target: *io_mod.VerifiedDir, name: []const u8, budget: *u64, depth: usize) !void {
    if (depth > 8) return error.SessionForkArtifactsTooLarge;
    var input = source.dir.openDir(io_mod.getIo(), name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer input.close(io_mod.getIo());
    var src = io_mod.VerifiedDir{ .dir = input };
    var dst = try io_mod.openOrCreateVerifiedPrivateDir(target, name);
    defer dst.close();
    var entries = input.iterate();
    while (try entries.next(io_mod.getIo())) |entry| {
        if (budget.* == 0) return error.SessionForkArtifactsTooLarge;
        budget.* -= 1;
        switch (entry.kind) {
            .directory => try copy_directory(alloc, &src, &dst, entry.name, budget, depth + 1),
            .file => {
                var file = try raw_open(&src, entry.name, .read_only);
                defer file.close(io_mod.getIo());
                const size = try file.length(io_mod.getIo());
                if (size > budget.* or size > max_bytes) return error.SessionForkArtifactsTooLarge;
                budget.* -= size;
                const content = try alloc.alloc(u8, @intCast(size));
                defer mem_utils.free(alloc, content);
                const copied = try file.readPositionalAll(io_mod.getIo(), content, 0);
                if (copied != size or try file.length(io_mod.getIo()) != size) return error.SessionForkArtifactChanged;
                try io_mod.durableReplaceVerified(alloc, &dst, entry.name, content);
            },
            else => return error.SessionPathUnsafe,
        }
    }
}

test "session tree reclamation drains old installations in bounded directory batches" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) };
    defer dir.close();
    for (1..303) |number| {
        for ([_][]const u8{ ".json", ".jsonl" }) |suffix| {
            var buffer: [64]u8 = undefined;
            try dir.dir.writeFile(std.testing.io, .{ .sub_path = try generation_name(&buffer, number, suffix), .data = "fixture" });
        }
    }
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "tree-not-a-generation.json", .data = "retain" });
    try reclaim_generations(&dir, 302);
    var scan = dir.dir.iterate();
    var count: usize = 0;
    while (try scan.next(std.testing.io)) |entry| {
        if (generation_number(entry.name)) |number| {
            try std.testing.expect(number == 301 or number == 302);
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 4), count);
    _ = try dir.dir.statFile(std.testing.io, "tree-not-a-generation.json", .{});
}

test "session tree readers retry reclaimed captures but reject missing current generations" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) };
    defer dir.close();
    const metadata = try @import("session_codec.zig").encodeSessionMetadata(alloc, .{
        .id = "pin-reader",
        .origin_workspace_root = "/workspace",
        .workspace_root = "/workspace",
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = "en",
        .model = "test",
        .effort = "auto",
        .fast_mode = false,
    });
    defer alloc.free(metadata);
    try io_mod.durableReplaceVerified(alloc, &dir, "session.json", metadata);
    var tree = Tree{ .arena = std.heap.ArenaAllocator.init(alloc), .doc = .{} };
    defer tree.deinit();
    try tree.publish(alloc, &dir);
    const captured = (try revision(&dir)).?;
    try tree.publish(alloc, &dir);
    try tree.publish(alloc, &dir);
    for ([_][]const u8{ ".json", ".jsonl" }) |suffix| {
        try std.testing.expect((try open_captured_generation(&dir, captured, suffix, .read_only)) == null);
    }
    const pinned = try pin_events(&dir, .read_only);
    defer pinned.file.close(std.testing.io);
    try std.testing.expectEqual(@as(?u64, 3), pinned.revision);
    var loaded = try Tree.load(alloc, &dir);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(u64, 3), loaded.doc.revision);
    var buffer: [64]u8 = undefined;
    try dir.dir.deleteFile(std.testing.io, try generation_name(&buffer, 3, ".jsonl"));
    try std.testing.expectError(error.InvalidSessionTree, pin_events(&dir, .read_only));
    try dir.dir.deleteFile(std.testing.io, try generation_name(&buffer, 3, ".json"));
    try std.testing.expectError(error.InvalidSessionTree, Tree.load(alloc, &dir));
}

test "session tree load preserves validation errors and releases failed owners" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) };
    defer dir.close();
    const frame = try test_frames(alloc, 1, &.{.{ .user = .{ .text = "valid text" } }});
    defer alloc.free(frame);
    const second = try test_frames(alloc, 2, &.{.{ .assistant = .{ .text = "second text" } }});
    defer alloc.free(second);
    const unsupported = try alloc.dupe(u8, second);
    defer alloc.free(unsupported);
    const version_at = std.mem.indexOf(u8, unsupported, "\"schema_version\":").? + "\"schema_version\":".len;
    unsupported[version_at] = '9';
    try io_mod.durableReplaceVerified(alloc, &dir, "tree-head", "1\n");
    for (0..3) |case| {
        const second_frame = switch (case) {
            0 => second,
            1 => second[0 .. second.len - 1],
            else => unsupported,
        };
        var nodes = [_]Node{ .{ .id = 1, .parent_id = 0, .frame = frame }, .{ .id = 2, .parent_id = 1, .frame = second_frame } };
        var bytes: std.Io.Writer.Allocating = .init(alloc);
        defer bytes.deinit();
        const document = Document{ .revision = 1, .selected = 2, .nodes = &nodes };
        try std.json.Stringify.value(document, .{}, &bytes.writer);
        try io_mod.durableReplaceVerified(alloc, &dir, "tree-1.json", bytes.written());
        if (case != 0) {
            try std.testing.expectError(error.InvalidConversationFrame, Tree.load(alloc, &dir));
            var tree = Tree{ .arena = std.heap.ArenaAllocator.init(alloc), .doc = document };
            defer tree.deinit();
            try std.testing.expectError(error.InvalidConversationFrame, tree.snapshot(alloc));
        } else {
            const Case = struct {
                fn run(a: Allocator, source: *io_mod.VerifiedDir) !void {
                    var tree = try Tree.load(a, source);
                    defer tree.deinit();
                    var snapshot = try tree.snapshot(a);
                    defer snapshot.deinit();
                    try std.testing.expectEqualStrings("valid text", snapshot.entries[0].text);
                    try std.testing.expectEqualStrings("second text", snapshot.entries[1].text);
                }
            };
            try std.testing.checkAllAllocationFailures(alloc, Case.run, .{&dir});
        }
    }
}

test "session tree allocation failures release imported graph snapshot and editor ownership" {
    const Case = struct {
        fn run(alloc: Allocator, frame: []const u8) !void {
            var tree = Tree{ .arena = std.heap.ArenaAllocator.init(alloc), .doc = .{} };
            defer tree.deinit();
            try tree.append(frame);
            try tree.associate_before_checkpoint(1, "checkpoint");
            try tree.set_label(1, "label");
            var snapshot = try tree.snapshot(alloc);
            defer snapshot.deinit();
            var selected = try tree.select(alloc, 1);
            defer selected.deinit(alloc);
            try std.testing.expectEqualStrings("draft", selected.editor_user.?.text);
            try std.testing.expectEqualStrings("checkpoint", selected.checkpoint.?);
        }
    };
    const frame = try event_mod.encodeConversationFrame(std.testing.allocator, .{ .seq = 1, .timestamp_ms = 1, .event = .{ .user = .{ .text = "draft" } } });
    defer std.testing.allocator.free(frame);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{frame});
}

test "session tree load and snapshot own every escaping field after source teardown" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) };
    defer dir.close();
    const frames = try test_frames(alloc, 1, &.{
        .{ .user = .{ .text = "user text", .images = &.{.{ .path = @constCast("image.png"), .media_type = @constCast("image/png"), .inline_data = @constCast("image bytes") }}, .runtime_context = "runtime context" } },
        .{ .assistant = .{ .text = "assistant text" } },
        .{ .tool_call = .{ .call_id = "call", .tool_name = "read_file", .arguments_json = "{\"path\":\"file.txt\"}" } },
        .{ .tool_result = .{ .call_id = "call", .tool_name = "read_file", .status = .success, .artifact_ref = "artifact", .stored_bytes = 12, .completeness = .complete, .preview = "preview text", .permission_feedback = &.{"feedback"} } },
        .{ .steering = .{ .text = "steering text" } },
        .{ .context_checkpoint = .{ .covers_through_seq = 2, .summary = "checkpoint text" } },
        .{ .turn_completed = .{} },
        .{ .interrupted = .{ .reason = .cancelled, .partial_text = "partial text" } },
    });
    defer alloc.free(frames);
    try io_mod.durableReplaceVerified(alloc, &dir, "events.jsonl", frames);
    var legacy = try Tree.load(alloc, &dir);
    defer legacy.deinit();
    try legacy.associate_checkpoint(0, "root checkpoint");
    try legacy.associate_checkpoint(2, "after checkpoint");
    try legacy.associate_before_checkpoint(1, "before checkpoint");
    try legacy.set_label(1, "user label");
    try test_metadata(alloc, &dir);
    try legacy.publish(alloc, &dir);
    var snapshot: Snapshot = undefined;
    var navigation: ?Navigation = null;
    defer if (navigation) |*value| value.deinit(alloc);
    {
        var loaded = try Tree.load(alloc, &dir);
        defer loaded.deinit();
        try std.testing.expectEqual(legacy.doc.nodes.len, loaded.doc.nodes.len);
        for (legacy.doc.nodes, loaded.doc.nodes) |expected, actual| {
            try std.testing.expectEqual(expected.id, actual.id);
            try std.testing.expectEqual(expected.parent_id, actual.parent_id);
            try std.testing.expectEqualStrings(expected.frame, actual.frame);
        }
        navigation = try loaded.select(alloc, 1);
        snapshot = try loaded.snapshot(alloc);
    }
    defer snapshot.deinit();
    // Freed scratch and graph buffers are overwritten by the testing allocator.
    const churn = try alloc.alloc(u8, frames.len * 2);
    defer alloc.free(churn);
    @memset(churn, 0xa5);
    try std.testing.expectEqualStrings("user text", navigation.?.editor_user.?.text);
    try std.testing.expectEqualStrings("image.png", navigation.?.editor_user.?.images[0].path);
    try std.testing.expectEqualStrings("image/png", navigation.?.editor_user.?.images[0].media_type);
    try std.testing.expectEqualStrings("image bytes", navigation.?.editor_user.?.images[0].inline_data.?);
    try std.testing.expectEqualStrings("before checkpoint", navigation.?.checkpoint.?);
    try std.testing.expectEqualStrings("root checkpoint", snapshot.root_checkpoint.?);
    const texts = [_][]const u8{ "user text", "assistant text", "read_file", "preview text", "steering text", "checkpoint text", "turn completed", "interrupted" };
    for (snapshot.entries, texts, 0..) |entry, text, index| {
        try std.testing.expectEqual(@as(NodeId, index + 1), entry.id);
        try std.testing.expectEqual(@as(NodeId, index), entry.parent_id);
        try std.testing.expectEqual(@as(i64, 42), entry.timestamp_ms);
        try std.testing.expectEqualStrings(text, entry.text);
    }
    try std.testing.expectEqualStrings("user label", snapshot.entries[0].label.?);
    try std.testing.expectEqualStrings("before checkpoint", snapshot.entries[0].before_checkpoint.?);
    try std.testing.expectEqualStrings("after checkpoint", snapshot.entries[1].checkpoint.?);
}

// Pure graph fixture: exact bytes, deterministic IDs, sibling retention and
// projection sequence are established here; Store tests own disk integration.
test "session tree selection preserves siblings and closes partial tool groups" {
    const alloc = std.testing.allocator;
    var tree = Tree{ .arena = std.heap.ArenaAllocator.init(alloc), .doc = .{} };
    defer tree.deinit();
    var bytes: std.Io.Writer.Allocating = .init(alloc);
    defer bytes.deinit();
    const events = [_]event_mod.ConversationEvent{
        .{ .user = .{ .text = "first", .skills = &.{ "review", "zig" }, .presentation_id = "queued:1", .root_turn_id = 42 } },
        .{ .tool_call = .{ .call_id = "a", .tool_name = "read_file", .arguments_json = "{}" } },
        .{ .tool_call = .{ .call_id = "b", .tool_name = "read_file", .arguments_json = "{}" } },
    };
    for (events, 0..) |event, index| {
        const frame = try event_mod.encodeConversationFrame(alloc, .{ .seq = index + 1, .timestamp_ms = 1, .event = event });
        defer alloc.free(frame);
        try bytes.writer.writeAll(frame);
    }
    try tree.append(bytes.written());
    var selected = try tree.select(alloc, 3);
    defer selected.deinit(alloc);
    var mapping: std.ArrayList(NodeId) = .empty;
    defer mapping.deinit(alloc);
    const projected = try tree.project(alloc, null, &mapping);
    defer alloc.free(projected);
    try std.testing.expectEqualSlices(NodeId, &.{ 1, 2, 3, 3, 3, 3 }, mapping.items);
    try std.testing.expect(std.mem.indexOf(u8, projected, closure_text) != null);
    var root = try tree.select(alloc, 1);
    defer root.deinit(alloc);
    try std.testing.expectEqual(@as(NodeId, 0), root.selected);
    try std.testing.expectEqualStrings("first", root.editor_user.?.text);
    try std.testing.expectEqual(@as(usize, 2), root.editor_user.?.skills.len);
    try std.testing.expectEqualStrings("review", root.editor_user.?.skills[0]);
    try std.testing.expectEqualStrings("zig", root.editor_user.?.skills[1]);
    try std.testing.expectEqualStrings("queued:1", root.editor_user.?.presentation_id.?);
    try std.testing.expectEqual(@as(?u64, 42), root.editor_user.?.root_turn_id);
    @constCast(root.editor_user.?.skills[0])[0] = 'X';
    var independent = try tree.select(alloc, 1);
    defer independent.deinit(alloc);
    try std.testing.expectEqualStrings("review", independent.editor_user.?.skills[0]);
    const branch = try event_mod.encodeConversationFrame(alloc, .{ .seq = 1, .timestamp_ms = 2, .event = .{ .user = .{ .text = "alternative" } } });
    defer alloc.free(branch);
    try tree.append(branch);
    try std.testing.expectEqual(@as(usize, 4), tree.doc.nodes.len);
    try std.testing.expectEqual(@as(NodeId, 0), tree.doc.nodes[3].parent_id);
    try std.testing.expectEqual(@as(NodeId, 2), tree.doc.nodes[2].parent_id);
}

fn test_metadata(alloc: Allocator, dir: *io_mod.VerifiedDir) !void {
    const bytes = try @import("session_codec.zig").encodeSessionMetadata(alloc, .{
        .id = "tree-append",
        .origin_workspace_root = "/workspace",
        .workspace_root = "/workspace",
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = "en",
        .model = "test",
        .effort = "auto",
        .fast_mode = false,
    });
    defer alloc.free(bytes);
    try io_mod.durableReplaceVerified(alloc, dir, "session.json", bytes);
}

fn test_frames(alloc: Allocator, first_seq: u64, events: []const event_mod.ConversationEvent) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    for (events, 0..) |event, index| {
        const frame = try event_mod.encodeConversationFrame(alloc, .{ .seq = first_seq + index, .timestamp_ms = 42, .event = event });
        defer alloc.free(frame);
        try out.writer.writeAll(frame);
    }
    return out.toOwnedSlice();
}

test "session tree selected-head appends preserve immutable generation bytes" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const alloc = std.testing.allocator;
    for ([_]usize{ 0, 2 }) |turn_count| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) };
        defer dir.close();
        try test_metadata(alloc, &dir);
        var tree = Tree{ .arena = std.heap.ArenaAllocator.init(alloc), .doc = .{} };
        defer tree.deinit();
        for (0..turn_count) |index| {
            const frames = try test_frames(alloc, index * 2 + 1, &.{ .{ .user = .{ .text = "retained history" } }, .{ .turn_completed = .{} } });
            defer alloc.free(frames);
            try tree.append(frames);
        }
        try tree.publish(alloc, &dir);
        var pinned = try pin_events(&dir, .read_only);
        defer pinned.file.close(std.testing.io);
        const prefix = try io_mod.readFileToEnd(alloc, &pinned.file, max_bytes);
        defer alloc.free(prefix);
        const suffix = try test_frames(alloc, turn_count * 2 + 1, &.{ .{ .user = .{ .text = "new request" } }, .{ .turn_completed = .{} } });
        defer alloc.free(suffix);
        var publication = try tree.prepare_append(alloc, &dir, .{ .file = pinned.file, .revision = pinned.revision.?, .committed_bytes = prefix.len, .last_seq = turn_count * 2 }, suffix);
        defer publication.deinit();
        try publication.commit(alloc);
        const log = try read_file(alloc, &dir, "tree-2.jsonl");
        defer alloc.free(log);
        try std.testing.expectEqual(prefix.len + suffix.len, log.len);
        try std.testing.expectEqualSlices(u8, prefix, log[0..prefix.len]);
        try std.testing.expectEqualSlices(u8, suffix, log[prefix.len..]);
        try std.testing.expectEqual(@as(u64, prefix.len), try pinned.file.length(std.testing.io));
        const old_bytes = try alloc.alloc(u8, prefix.len);
        defer alloc.free(old_bytes);
        try std.testing.expectEqual(prefix.len, try pinned.file.readPositionalAll(std.testing.io, old_bytes, 0));
        try std.testing.expectEqualSlices(u8, prefix, old_bytes);
        var reloaded = try Tree.load(alloc, &dir);
        defer reloaded.deinit();
        var mapping: std.ArrayList(NodeId) = .empty;
        defer mapping.deinit(alloc);
        const projected = try reloaded.project(alloc, &dir, &mapping);
        defer alloc.free(projected);
        try std.testing.expectEqualSlices(u8, projected, log);
    }
}

test "session tree selected-head append failure leaves old head or a complete new pair" {
    try test_tier.requireSlow();
    const Failure = struct {
        at: usize,
        after_rename: bool,
        calls: usize = 0,

        fn sync_file(ctx: ?*anyopaque, file: std.Io.File) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (!self.after_rename) {
                self.calls += 1;
                if (self.calls == self.at) return error.InjectedSyncFailure;
            }
            try io_mod.syncFile(file);
        }

        fn sync_dir(ctx: ?*anyopaque, dir: std.Io.Dir) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.after_rename) {
                self.calls += 1;
                if (self.calls == self.at) return error.InjectedSyncFailure;
            }
            try io_mod.syncVerifiedDir(dir);
        }
    };
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |after_rename| {
        for (1..4) |at| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) };
            defer dir.close();
            try test_metadata(alloc, &dir);
            var tree = Tree{ .arena = std.heap.ArenaAllocator.init(alloc), .doc = .{} };
            defer tree.deinit();
            try tree.publish(alloc, &dir);
            const pinned = try pin_events(&dir, .read_only);
            defer pinned.file.close(std.testing.io);
            const suffix = try test_frames(alloc, 1, &.{ .{ .user = .{ .text = "request" } }, .{ .turn_completed = .{} } });
            defer alloc.free(suffix);
            var failure = Failure{ .at = at, .after_rename = after_rename };
            var operations = io_mod.DurableOps{ .ctx = &failure, .sync_file = Failure.sync_file, .sync_dir = Failure.sync_dir };
            tree.test_operations = &operations;
            const expected_error = if (after_rename) error.DurableReplacePostRenameFailed else error.DurableReplacePreRenameFailed;
            const prepared = tree.prepare_append(alloc, &dir, .{ .file = pinned.file, .revision = 1, .committed_bytes = 0, .last_seq = 0 }, suffix);
            if (at < 3) {
                try std.testing.expectError(expected_error, prepared);
            } else {
                var publication = try prepared;
                defer publication.deinit();
                try std.testing.expectError(expected_error, publication.commit(alloc));
            }
            const selected_new = after_rename and at == 3;
            try std.testing.expectEqual(@as(?u64, if (selected_new) 2 else 1), try revision(&dir));
            var reloaded = try Tree.load(alloc, &dir);
            defer reloaded.deinit();
            try std.testing.expectEqual(@as(usize, if (selected_new) 2 else 0), reloaded.doc.nodes.len);
            var events = try open_events(&dir, .read_only);
            defer events.close(std.testing.io);
            const bytes = try io_mod.readFileToEnd(alloc, &events, max_bytes);
            defer alloc.free(bytes);
            try std.testing.expectEqualSlices(u8, if (selected_new) suffix else "", bytes);
            try std.testing.expectEqual(@as(u64, 0), try pinned.file.length(std.testing.io));
            if (!selected_new) {
                try std.testing.expectError(error.FileNotFound, raw_open(&dir, "tree-2.jsonl", .read_only));
                try std.testing.expectError(error.FileNotFound, raw_open(&dir, "tree-2.json", .read_only));
                var retried = try reloaded.prepare_append(alloc, &dir, .{ .file = pinned.file, .revision = 1, .committed_bytes = 0, .last_seq = 0 }, suffix);
                defer retried.deinit();
                try retried.commit(alloc);
                try std.testing.expectEqual(@as(?u64, 2), try revision(&dir));
            }
        }
    }
}

test "session tree unpublished append can be abandoned and stale branch heads are rejected" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) };
    defer dir.close();
    try test_metadata(alloc, &dir);
    var tree = Tree{ .arena = std.heap.ArenaAllocator.init(alloc), .doc = .{} };
    defer tree.deinit();
    try tree.publish(alloc, &dir);
    const pinned = try pin_events(&dir, .read_only);
    defer pinned.file.close(std.testing.io);
    const suffix = try test_frames(alloc, 1, &.{ .{ .user = .{ .text = "abandoned" } }, .{ .turn_completed = .{} } });
    defer alloc.free(suffix);
    var abandoned = try tree.prepare_append(alloc, &dir, .{ .file = pinned.file, .revision = 1, .committed_bytes = 0, .last_seq = 0 }, suffix);
    // Simulate restart before the head rename: an unselected, complete pair
    // must not become authoritative merely because its files exist.
    var restarted = try Tree.load(alloc, &dir);
    defer restarted.deinit();
    try std.testing.expectEqual(@as(usize, 0), restarted.doc.nodes.len);
    abandoned.deinit();
    try std.testing.expectError(error.FileNotFound, raw_open(&dir, "tree-2.json", .read_only));
    const alternative = try test_frames(alloc, 1, &.{ .{ .user = .{ .text = "different branch" } }, .{ .turn_completed = .{} } });
    defer alloc.free(alternative);
    try restarted.append(alternative);
    try restarted.publish(alloc, &dir);
    try std.testing.expectError(error.SessionTreeRevisionConflict, restarted.prepare_append(alloc, &dir, .{ .file = pinned.file, .revision = 1, .committed_bytes = 0, .last_seq = 0 }, suffix));
    try std.testing.expectError(error.SessionTreeRevisionConflict, tree.prepare_append(alloc, &dir, .{ .file = pinned.file, .revision = 1, .committed_bytes = 0, .last_seq = 0 }, suffix));
    try std.testing.expectEqual(@as(?u64, 2), try revision(&dir));
}

test "session tree append preserves fork independence and synthetic checkpoint coverage" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) };
    defer root.close();
    var source = try io_mod.openOrCreateVerifiedPrivateDir(&root, "source");
    defer source.close();
    var forked = try io_mod.openOrCreateVerifiedPrivateDir(&root, "forked");
    defer forked.close();
    try test_metadata(alloc, &source);
    try test_metadata(alloc, &forked);
    const legacy = try test_frames(alloc, 1, &.{
        .{ .user = .{ .text = "first", .work_id = "source-work", .skills = &.{ "review", "zig" }, .presentation_id = "queued:1", .root_turn_id = 42 } },
        .{ .assistant = .{ .text = "answer" } },
        .{ .turn_completed = .{} },
        .{ .user = .{ .text = "sibling" } },
        .{ .turn_completed = .{} },
    });
    defer alloc.free(legacy);
    try io_mod.durableReplaceVerified(alloc, &source, "events.jsonl", legacy);
    var original = try Tree.load(alloc, &source);
    defer original.deinit();
    try original.associate_before_checkpoint(1, "before-first");
    try original.associate_checkpoint(2, "after-answer");
    try original.set_label(2, "retained label");
    var selection = try original.select(alloc, 2);
    defer selection.deinit(alloc);
    try original.publish(alloc, &source);
    var fork_tree = try Tree.load(alloc, &source);
    defer fork_tree.deinit();
    try fork_tree.retain_selected_path();
    try fork_tree.publish(alloc, &forked);
    try std.testing.expectEqual(@as(usize, 2), fork_tree.doc.nodes.len);
    const fork_user = try decode(fork_tree.arena.allocator(), fork_tree.doc.nodes[0].frame);
    try std.testing.expect(fork_user.event.user.work_id == null);
    try std.testing.expectEqual(@as(usize, 2), fork_user.event.user.skills.len);
    try std.testing.expectEqualStrings("review", fork_user.event.user.skills[0]);
    try std.testing.expectEqualStrings("zig", fork_user.event.user.skills[1]);
    try std.testing.expectEqualStrings("queued:1", fork_user.event.user.presentation_id.?);
    try std.testing.expectEqual(@as(?u64, 42), fork_user.event.user.root_turn_id);
    const suffix = try test_frames(alloc, 4, &.{ .{ .user = .{ .text = "branch" } }, .{ .turn_completed = .{} } });
    defer alloc.free(suffix);
    const checkpoint = try test_frames(alloc, 6, &.{.{ .context_checkpoint = .{ .covers_through_seq = 3, .summary = "covered synthetic boundary" } }});
    defer alloc.free(checkpoint);
    for ([_]*io_mod.VerifiedDir{ &source, &forked }, 0..) |dir, index| {
        var selected = try Tree.load(alloc, dir);
        defer selected.deinit();
        const pinned = try pin_events(dir, .read_only);
        defer pinned.file.close(std.testing.io);
        var branch = try selected.prepare_append(alloc, dir, .{ .file = pinned.file, .revision = 1, .committed_bytes = try pinned.file.length(std.testing.io), .last_seq = 3 }, suffix);
        defer branch.deinit();
        try branch.commit(alloc);
        var continued = try Tree.load(alloc, dir);
        defer continued.deinit();
        const branch_log = try pin_events(dir, .read_only);
        defer branch_log.file.close(std.testing.io);
        var covered = try continued.prepare_append(alloc, dir, .{ .file = branch_log.file, .revision = 2, .committed_bytes = try branch_log.file.length(std.testing.io), .last_seq = 5 }, checkpoint);
        defer covered.deinit();
        try covered.commit(alloc);
        var reloaded = try Tree.load(alloc, dir);
        defer reloaded.deinit();
        try std.testing.expectEqual(@as(usize, if (index == 0) 8 else 5), reloaded.doc.nodes.len);
        try std.testing.expectEqual(@as(NodeId, 2), reloaded.doc.nodes[reloaded.doc.nodes.len - 1].coverage_id);
        try std.testing.expectEqualStrings("before-first", reloaded.doc.nodes[0].before_checkpoint.?);
        try std.testing.expectEqualStrings("after-answer", reloaded.doc.nodes[1].checkpoint.?);
        try std.testing.expectEqualStrings("retained label", reloaded.doc.nodes[1].label.?);
        if (index == 0) {
            const sibling = try decode(reloaded.arena.allocator(), reloaded.doc.nodes[3].frame);
            try std.testing.expectEqualStrings("sibling", sibling.event.user.text);
        }
        const persisted = try read_file(alloc, dir, "tree-3.jsonl");
        defer alloc.free(persisted);
        var mapping: std.ArrayList(NodeId) = .empty;
        defer mapping.deinit(alloc);
        const projected = try reloaded.project(alloc, dir, &mapping);
        defer alloc.free(projected);
        try std.testing.expectEqualSlices(u8, projected, persisted);
        // Reclamation has unlinked generation 1, but its reader still owns
        // the old selected path rather than either appended branch.
        try std.testing.expectError(error.FileNotFound, raw_open(dir, "tree-1.jsonl", .read_only));
        const old = try alloc.alloc(u8, @intCast(try pinned.file.length(std.testing.io)));
        defer alloc.free(old);
        try std.testing.expectEqual(old.len, try pinned.file.readPositionalAll(std.testing.io, old, 0));
        try std.testing.expect(std.mem.indexOf(u8, old, "branch") == null);
    }
    try source.dir.deleteFile(std.testing.io, "tree-head");
    try source.dir.deleteFile(std.testing.io, "tree-3.json");
    try source.dir.deleteFile(std.testing.io, "tree-3.jsonl");
    var independent = try Tree.load(alloc, &forked);
    defer independent.deinit();
    try std.testing.expectEqual(@as(usize, 5), independent.doc.nodes.len);
}

test "session tree append reprojects checkpoint coverage that aliases a synthetic closure" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) };
    defer dir.close();
    try dir.dir.setPermissions(std.testing.io, io_mod.private_dir_permissions);
    try test_metadata(alloc, &dir);
    var tree = Tree{ .arena = std.heap.ArenaAllocator.init(alloc), .doc = .{} };
    defer tree.deinit();
    const partial = try test_frames(alloc, 1, &.{ .{ .user = .{ .text = "first" } }, .{ .assistant = .{ .text = "partial" } } });
    defer alloc.free(partial);
    try tree.append(partial);
    var selected = try tree.select(alloc, 2);
    defer selected.deinit(alloc);
    const branch = try test_frames(alloc, 4, &.{ .{ .user = .{ .text = "branch" } }, .{ .turn_completed = .{} } });
    defer alloc.free(branch);
    try tree.append(branch);
    try tree.publish(alloc, &dir);
    const pinned = try pin_events(&dir, .read_only);
    defer pinned.file.close(std.testing.io);
    const checkpoint = try test_frames(alloc, 6, &.{.{ .context_checkpoint = .{ .covers_through_seq = 2, .summary = "same anchor as completion at sequence 3" } }});
    defer alloc.free(checkpoint);
    var publication = try tree.prepare_append(alloc, &dir, .{ .file = pinned.file, .revision = 1, .committed_bytes = try pinned.file.length(std.testing.io), .last_seq = 5 }, checkpoint);
    defer publication.deinit();
    try publication.commit(alloc);
    var reloaded = try Tree.load(alloc, &dir);
    defer reloaded.deinit();
    const log = try read_file(alloc, &dir, "tree-2.jsonl");
    defer alloc.free(log);
    var mapping: std.ArrayList(NodeId) = .empty;
    defer mapping.deinit(alloc);
    const projected = try reloaded.project(alloc, &dir, &mapping);
    defer alloc.free(projected);
    try std.testing.expectEqualSlices(u8, projected, log);
    const last_start = std.mem.lastIndexOfScalar(u8, log[0 .. log.len - 1], '\n').? + 1;
    var decoded = try event_mod.decodeConversationFrame(alloc, log[last_start..]);
    defer decoded.deinit();
    try std.testing.expectEqual(@as(u64, 3), decoded.value.event.context_checkpoint.covers_through_seq);
}

test "session tree selected-head batch maps checkpoints to newly appended nodes" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) };
    defer dir.close();
    try test_metadata(alloc, &dir);
    var tree = Tree{ .arena = std.heap.ArenaAllocator.init(alloc), .doc = .{} };
    defer tree.deinit();
    const initial = try test_frames(alloc, 1, &.{ .{ .user = .{ .text = "first" } }, .{ .turn_completed = .{} } });
    defer alloc.free(initial);
    try tree.append(initial);
    try tree.publish(alloc, &dir);
    const pinned = try pin_events(&dir, .read_only);
    defer pinned.file.close(std.testing.io);
    const suffix = try test_frames(alloc, 3, &.{
        .{ .user = .{ .text = "next" } },
        .{ .assistant = .{ .text = "new answer" } },
        .{ .context_checkpoint = .{ .covers_through_seq = 4, .summary = "including new nodes" } },
        .{ .turn_completed = .{} },
    });
    defer alloc.free(suffix);
    var publication = try tree.prepare_append(alloc, &dir, .{ .file = pinned.file, .revision = 1, .committed_bytes = try pinned.file.length(std.testing.io), .last_seq = 2 }, suffix);
    defer publication.deinit();
    try publication.commit(alloc);
    var reloaded = try Tree.load(alloc, &dir);
    defer reloaded.deinit();
    try std.testing.expectEqual(@as(NodeId, 4), reloaded.doc.nodes[4].coverage_id);
    const log = try read_file(alloc, &dir, "tree-2.jsonl");
    defer alloc.free(log);
    var mapping: std.ArrayList(NodeId) = .empty;
    defer mapping.deinit(alloc);
    const projected = try reloaded.project(alloc, &dir, &mapping);
    defer alloc.free(projected);
    try std.testing.expectEqualSlices(u8, projected, log);
}
