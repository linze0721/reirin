//! Client-owned projection of daemon protocol session snapshots/events
//! (STANDARD.md, Desktop Client and Daemon Protocol).
//! The daemon is authoritative: duplicates do nothing and a missing sequence or
//! foreground transcript dependency requests a fresh attach without advancing.
//! Tagged background transcript events advance only the shared session cursor;
//! their separate detail projection never aliases snapshot.blocks.
const std = @import("std");
const test_tier = @import("test_tier");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Object = std.json.ObjectMap;
const command_output_tail = @import("../core/output/command_output_tail.zig");

pub const ApplyOutcome = enum { applied, ignored, reattach };
pub const Error = Allocator.Error || error{ InvalidSnapshot, InvalidEvent, SessionMismatch };
const BlockIndex = std.StringHashMapUnmanaged(usize);
const StringCapacities = std.AutoHashMapUnmanaged(usize, usize);
const max_total_command_output_bytes: usize = 4 * 1024 * 1024;

/// Owned detail projection for one background turn. The session store enforces
/// global event continuity before forwarding events here; this filtered stream
/// may skip sequence numbers belonging to the foreground or other turns.
pub const BackgroundStore = struct {
    allocator: Allocator,
    /// Owned {turn_id, seq, blocks}; borrowed fields survive until mutation.
    snapshot: ?Value = null,
    /// Block id -> index in `snapshot.blocks`; keys borrow `block.block_id`.
    block_indices: BlockIndex = .empty,
    /// Allocated capacity for geometrically grown string buffers, keyed by `@intFromPtr(slice.ptr)`.
    string_capacities: StringCapacities = .empty,

    pub fn init(allocator: Allocator) BackgroundStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *BackgroundStore) void {
        if (self.snapshot) |value| free_value_with_capacities(self.allocator, &self.string_capacities, value);
        self.block_indices.deinit(self.allocator);
        self.string_capacities.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn seq(self: *const BackgroundStore) ?u64 {
        return unsigned(get(self.snapshot orelse return null, "seq") orelse return null);
    }

    pub fn turn_id(self: *const BackgroundStore) ?[]const u8 {
        return string(get(self.snapshot orelse return null, "turn_id") orelse return null);
    }

    /// Borrows input. Invalid snapshots and allocation failures preserve state.
    pub fn apply_snapshot(self: *BackgroundStore, value: Value) Error!void {
        validate_background_snapshot(self.allocator, value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidSnapshot,
        };
        const replacement = try clone_value(self.allocator, value);
        errdefer free_value(self.allocator, replacement);
        var next_indices = try build_block_indices(self.allocator, replacement.object.get("blocks").?.array.items);
        errdefer next_indices.deinit(self.allocator);
        if (self.snapshot) |previous| free_value_with_capacities(self.allocator, &self.string_capacities, previous);
        self.block_indices.deinit(self.allocator);
        self.block_indices = next_indices;
        self.snapshot = replacement;
    }

    /// Receives globally applied events. Other turns and foreground events do
    /// nothing; missing transcript dependencies request only a detail refetch.
    pub fn apply_event(self: *BackgroundStore, event: Value) Error!ApplyOutcome {
        const next_seq = unsigned(get(event, "seq") orelse return error.InvalidEvent) orelse return error.InvalidEvent;
        const current_seq = self.seq() orelse return .reattach;
        if (next_seq <= current_seq) return .ignored;
        if (!eql(try string_field(event, "turn_id"), self.turn_id() orelse return error.InvalidSnapshot)) return .ignored;
        if (!try background_marker(event)) return .ignored;
        const kind = try string_field(event, "type");
        try validate_event(event, kind);
        const snapshot = &self.snapshot.?;
        _ = try array_field(snapshot.*, "blocks");
        var sequence = try uint_value(self.allocator, next_seq);
        defer free_value(self.allocator, sequence);
        if (is_block_event(kind)) {
            if (try apply_block_event(self.allocator, snapshot.object.getPtr("blocks").?, &self.block_indices, &self.string_capacities, event, kind) == .reattach) return .reattach;
        }
        replace_owned(self.allocator, snapshot.object.getPtr("seq").?, sequence);
        sequence = .null;
        return .applied;
    }
};

pub const SessionStore = struct {
    allocator: Allocator,
    /// Owned JSON; UI mappers may borrow fields until the next mutation/deinit.
    snapshot: ?Value = null,
    /// Block id -> index in `snapshot.blocks`; keys borrow `block.block_id`.
    block_indices: BlockIndex = .empty,
    /// Allocated capacity for geometrically grown string buffers, keyed by `@intFromPtr(slice.ptr)`.
    string_capacities: StringCapacities = .empty,
    suggestion: ?[]const u8 = null,
    /// Client-local observation, never a wire/snapshot field. A fresh snapshot
    /// resets this until a foreground turn_started event is observed.
    foreground_turn_id: ?[]const u8 = null,

    pub fn init(allocator: Allocator) SessionStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *SessionStore) void {
        if (self.snapshot) |value| free_value_with_capacities(self.allocator, &self.string_capacities, value);
        self.block_indices.deinit(self.allocator);
        self.string_capacities.deinit(self.allocator);
        self.clear_transients();
        self.clear_foreground_turn();
        self.* = undefined;
    }

    pub fn block_by_id(self: *const SessionStore, block_id: []const u8) ?Value {
        const snapshot = self.snapshot orelse return null;
        const blocks = get(snapshot, "blocks") orelse return null;
        if (blocks != .array) return null;
        const index = self.block_indices.get(block_id) orelse return null;
        if (index >= blocks.array.items.len) return null;
        return blocks.array.items[index];
    }

    pub fn seq(self: *const SessionStore) ?u64 {
        return unsigned(get(self.snapshot orelse return null, "seq") orelse return null);
    }

    pub fn session_id(self: *const SessionStore) ?[]const u8 {
        const session = get(self.snapshot orelse return null, "session") orelse return null;
        return string(get(session, "session_id") orelse return null);
    }

    /// Borrows input. Validation/allocation failure preserves the previous state.
    /// A replacement deliberately resets the event-only suggestion.
    pub fn apply_snapshot(self: *SessionStore, value: Value) Error!void {
        validate_snapshot(self.allocator, value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidSnapshot,
        };
        var replacement = try clone_value(self.allocator, value);
        errdefer free_value(self.allocator, replacement);
        var next_indices = try build_block_indices(self.allocator, replacement.object.get("blocks").?.array.items);
        errdefer next_indices.deinit(self.allocator);
        if (status_running(replacement.object.get("status").?)) |running| {
            replace_owned(self.allocator, summary(&replacement.object).getPtr("running").?, .{ .bool = running });
        }
        if (self.snapshot) |previous| free_value_with_capacities(self.allocator, &self.string_capacities, previous);
        self.block_indices.deinit(self.allocator);
        self.block_indices = next_indices;
        self.snapshot = replacement;
        enforce_command_output_budget(self.allocator, self.snapshot.?.object.getPtr("blocks").?.array.items, &self.string_capacities);
        self.clear_transients();
        self.clear_foreground_turn();
    }

    /// Daemon-wide summaries update metadata without changing session sequence.
    pub fn apply_summary(self: *SessionStore, value: Value) Error!bool {
        const id = try string_field(value, "session_id");
        if (!eql(self.session_id() orelse return false, id)) return false;
        try put_clone(self.allocator, &self.snapshot.?.object, "session", value);
        return true;
    }

    /// Unsequenced app projection. Replace app prompts without changing the
    /// transcript cursor, turn prompts, or attention count.
    pub fn apply_app_interactions(self: *SessionStore, params: Value) Error!bool {
        if (!eql(self.session_id() orelse return false, try string_field(params, "session_id"))) return false;
        const incoming = try object_array_field(params, "interactions");
        var next: Value = .{ .array = .init(self.allocator) };
        errdefer free_value(self.allocator, next);
        const slot = self.snapshot.?.object.getPtr("interactions").?;
        try next.array.ensureTotalCapacity(slot.array.items.len + incoming.len);
        for (slot.array.items) |item| {
            if (!is_app_interaction(item)) next.array.appendAssumeCapacity(try clone_value(self.allocator, item));
        }
        for (incoming) |item| {
            if (!is_app_interaction(item)) return error.InvalidEvent;
            try validate_interaction(item);
            next.array.appendAssumeCapacity(try clone_value(self.allocator, item));
        }
        replace_owned(self.allocator, slot, next);
        return true;
    }

    /// Attach may refresh crew independently of snapshot/replay. Borrows input,
    /// owns the replacement, and never changes the event cursor or transients.
    /// Crew remains extensible raw JSON, matching the crew event reducer.
    pub fn apply_crew(self: *SessionStore, crew: Value) Error!void {
        if (crew != .object) return error.InvalidSnapshot;
        const snapshot = if (self.snapshot) |*value| value else return error.InvalidSnapshot;
        if (snapshot.* != .object) return error.InvalidSnapshot;
        try put_clone(self.allocator, &snapshot.object, "crew", crew);
    }

    /// Borrows input, retaining only owned copies. A reattach outcome never
    /// mutates the snapshot, transients, or sequence. Unknown event types still
    /// advance the sequence so future protocol additions do not create gaps.
    pub fn apply_event(self: *SessionStore, event: Value) Error!ApplyOutcome {
        const next_seq = unsigned(get(event, "seq") orelse return error.InvalidEvent) orelse return error.InvalidEvent;
        const event_session = try string_field(event, "session_id");
        const current_seq = self.seq() orelse return .reattach;
        if (!eql(self.session_id() orelse return error.InvalidSnapshot, event_session)) return error.SessionMismatch;
        if (next_seq <= current_seq) return .ignored;
        if (current_seq == std.math.maxInt(u64) or next_seq != current_seq + 1) return .reattach;
        const kind = try string_field(event, "type");
        try validate_event(event, kind);
        const block_event = is_block_event(kind);
        const background_block = block_event and try background_marker(event);
        const snapshot = &self.snapshot.?;
        if (eql(kind, "block_text_delta")) {
            _ = try array_field(snapshot.*, "blocks");
        } else {
            try validate_projection(snapshot.*);
        }

        // Prepare the sequence before any mutation, including the uncommon u64
        // values that JSON represents as a number_string rather than an i64.
        var sequence = try uint_value(self.allocator, next_seq);
        defer free_value(self.allocator, sequence);
        const object = &snapshot.object;
        if (block_event) {
            // A null target validates tagged events without consulting or
            // mutating foreground identities. The renderer owns their detail.
            const target = if (background_block) null else object.getPtr("blocks").?;
            if (try apply_block_event(self.allocator, target, &self.block_indices, &self.string_capacities, event, kind) == .reattach) return .reattach;
        } else if (is_replacement(kind)) {
            const value = get(event, kind).?;
            const owned = try clone_value(self.allocator, value);
            errdefer free_value(self.allocator, owned);
            try put_owned(self.allocator, object, kind, owned);
            if (eql(kind, "status")) {
                if (status_running(object.get("status").?)) |running| {
                    replace_owned(self.allocator, summary(object).getPtr("running").?, .{ .bool = running });
                    if (!running) {
                        self.clear_foreground_turn();
                        const blocks = object.getPtr("blocks").?.array.items;
                        shrink_settled_blocks(self.allocator, blocks, &self.string_capacities, true);
                        enforce_command_output_budget(self.allocator, blocks, &self.string_capacities);
                    }
                }
            } else if (eql(kind, "background")) {
                const background = object.get("background").?.array.items;
                set_count(self.allocator, summary(object), "background_turns", background.len);
                if (self.foreground_turn_id) |id| {
                    if (position(background, "turn_id", id) != null) self.clear_foreground_turn();
                }
            }
        } else if (eql(kind, "interaction_opened")) {
            const interaction = get(event, "interaction").?;
            const interactions = &object.getPtr("interactions").?.array;
            const owned = try clone_value(self.allocator, interaction);
            errdefer free_value(self.allocator, owned);
            if (position(interactions.items, "interaction_id", try string_field(interaction, "interaction_id"))) |index| {
                replace_owned(self.allocator, &interactions.items[index], owned);
            } else try interactions.append(owned);
            set_count(self.allocator, summary(object), "attention", turn_interaction_count(interactions.items));
        } else if (eql(kind, "interaction_resolved")) {
            const interactions = &object.getPtr("interactions").?.array;
            if (position(interactions.items, "interaction_id", try string_field(event, "interaction_id"))) |index| {
                free_value(self.allocator, interactions.orderedRemove(index));
            }
            set_count(self.allocator, summary(object), "attention", turn_interaction_count(interactions.items));
        } else if (eql(kind, "suggestion")) {
            const text = string(get(event, "text") orelse .null);
            const owned = if (text) |bytes| try self.allocator.dupe(u8, bytes) else null;
            if (self.suggestion) |previous| self.allocator.free(previous);
            self.suggestion = owned;
        } else if (eql(kind, "notice")) {
            // The renderer presents the borrowed event; nothing is retained.
        } else if (eql(kind, "turn_started")) {
            try self.start_turn(object, event);
        } else if (eql(kind, "turn_finished")) {
            try self.finish_turn(object, event);
        } else if (eql(kind, "session_closed")) {
            try self.close_session(object, event);
        } else if (eql(kind, "visual_state_changed")) {
            const visual_id = try string_field(event, "visual_id");
            const blocks = &object.getPtr("blocks").?.array;
            for (blocks.items) |*item| {
                if (item.* != .object) continue;
                if (!field_equals(item.*, "kind", "visual")) continue;
                if (!field_equals(item.*, "visual_id", visual_id)) continue;
                if (get(event, "state_rev")) |rev| try put_clone(self.allocator, &item.object, "state_rev", rev);
                if (get(event, "scene")) |scene| {
                    try put_clone(self.allocator, &item.object, "scene", scene);
                }
                if (get(event, "scene_blob_id")) |blob_id| {
                    try put_clone(self.allocator, &item.object, "scene_blob_id", blob_id);
                }
                if (get(event, "state")) |state| {
                    try put_clone(self.allocator, &item.object, "state", state);
                }
                if (get(event, "closed")) |closed| {
                    try put_clone(self.allocator, &item.object, "closed", closed);
                }
                if (get(event, "error")) |err_val| {
                    try put_clone(self.allocator, &item.object, "error", err_val);
                }
                break;
            }
        }
        replace_owned(self.allocator, object.getPtr("seq").?, sequence);
        sequence = .null;
        return .applied;
    }

    fn clear_transients(self: *SessionStore) void {
        if (self.suggestion) |text| self.allocator.free(text);
        self.suggestion = null;
    }

    fn clear_foreground_turn(self: *SessionStore) void {
        if (self.foreground_turn_id) |id| self.allocator.free(id);
        self.foreground_turn_id = null;
    }

    fn start_turn(self: *SessionStore, snapshot: *Object, event: Value) Error!void {
        const id = try string_field(event, "turn_id");
        const root = try string_field(event, "root");
        const known = known_turn(snapshot, id);
        const already_running = if (known) |turn| field_equals(turn, "state", "running") else false;
        const background = snapshot.getPtr("background").?.array.items;
        const in_background = position(background, "turn_id", id) != null;
        var turn: Value = .{ .object = .empty };
        errdefer free_value(self.allocator, turn);
        try put_clone(self.allocator, &turn.object, "turn_id", .{ .string = id });
        try put_clone(self.allocator, &turn.object, "root", .{ .string = root });
        try put_clone(self.allocator, &turn.object, "state", .{ .string = "running" });
        var count: Value = .null;
        defer free_value(self.allocator, count);
        if (eql(root, "background") and !already_running and !in_background) {
            count = try uint_value(self.allocator, summary_count(snapshot, "background_turns") +| 1);
        }
        var foreground_id: ?[]const u8 = null;
        defer if (foreground_id) |owned| self.allocator.free(owned);
        if (eql(root, "foreground")) {
            if (self.foreground_turn_id == null or !eql(self.foreground_turn_id.?, id)) {
                foreground_id = try self.allocator.dupe(u8, id);
            }
        }
        // put_turn borrows until successful, leaving turn for errdefer on OOM.
        try put_turn(self.allocator, snapshot, id, turn);
        if (eql(root, "foreground")) {
            if (foreground_id) |owned| {
                self.clear_foreground_turn();
                self.foreground_turn_id = owned;
                foreground_id = null;
            }
            replace_owned(self.allocator, summary(snapshot).getPtr("running").?, .{ .bool = true });
        } else {
            if (self.foreground_turn_id) |observed| {
                if (eql(observed, id)) self.clear_foreground_turn();
            }
            if (count != .null) {
                replace_owned(self.allocator, summary(snapshot).getPtr("background_turns").?, count);
                count = .null;
            }
        }
    }

    fn finish_turn(self: *SessionStore, snapshot: *Object, event: Value) Error!void {
        const id = try string_field(event, "turn_id");
        const background_index = position(snapshot.get("background").?.array.items, "turn_id", id);
        const known = known_turn(snapshot, id);
        const is_background = background_index != null or (if (known) |turn| field_equals(turn, "root", "background") else false);
        const matches_foreground = if (self.foreground_turn_id) |observed| eql(observed, id) else false;
        const is_foreground = !is_background and matches_foreground;
        const was_finished = if (known) |turn| field_equals(turn, "state", "finished") else false;
        var turn = if (known) |value| try clone_value(self.allocator, value) else Value{ .object = .empty };
        errdefer free_value(self.allocator, turn);
        if (known == null) try put_clone(self.allocator, &turn.object, "turn_id", .{ .string = id });
        // A snapshot-only attach may omit turn history. Absence from the
        // background list does not establish foreground ownership.
        // Background membership supersedes an earlier foreground start when
        // that turn has since been detached to the background.
        if (is_background and !field_equals(turn, "root", "background")) {
            try put_clone(self.allocator, &turn.object, "root", .{ .string = "background" });
        }
        try put_clone(self.allocator, &turn.object, "state", .{ .string = "finished" });
        try put_clone(self.allocator, &turn.object, "outcome", get(event, "outcome").?);
        var usage: Value = .null;
        defer free_value(self.allocator, usage);
        if (get(event, "usage")) |value| {
            if (value != .null) {
                try put_clone(self.allocator, &turn.object, "usage", value);
                usage = try clone_value(self.allocator, value);
            }
        }
        var count: Value = .null;
        defer free_value(self.allocator, count);
        if (is_background and (background_index != null or !was_finished)) count = try uint_value(self.allocator, summary_count(snapshot, "background_turns") -| 1);
        try put_turn(self.allocator, snapshot, id, turn);
        if (is_background) {
            if (background_index) |index| free_value(self.allocator, snapshot.getPtr("background").?.array.orderedRemove(index));
            if (count != .null) {
                replace_owned(self.allocator, summary(snapshot).getPtr("background_turns").?, count);
                count = .null;
            }
        }
        if (is_foreground) replace_owned(self.allocator, summary(snapshot).getPtr("running").?, .{ .bool = false });
        if (matches_foreground) self.clear_foreground_turn();
        if (usage != .null) {
            replace_owned(self.allocator, snapshot.getPtr("usage").?, usage);
            usage = .null;
        }
        const blocks = snapshot.getPtr("blocks").?.array.items;
        shrink_turn_blocks(self.allocator, blocks, &self.string_capacities, id);
        enforce_command_output_budget(self.allocator, blocks, &self.string_capacities);
    }

    fn close_session(self: *SessionStore, snapshot: *Object, event: Value) Error!void {
        var fields: Value = .{ .object = .empty };
        defer free_value(self.allocator, fields);
        try put_clone(self.allocator, &fields.object, "closed", .{ .bool = true });
        try put_clone(self.allocator, &fields.object, "close_reason", get(event, "reason").?);
        var states: std.ArrayList(Value) = .empty;
        defer {
            for (states.items) |state| free_value(self.allocator, state);
            states.deinit(self.allocator);
        }
        if (snapshot.getPtr("turns")) |turns| {
            for (turns.object.values()) |turn| {
                if (field_equals(turn, "state", "running")) {
                    const state = try clone_value(self.allocator, .{ .string = "finished" });
                    errdefer free_value(self.allocator, state);
                    try states.append(self.allocator, state);
                }
            }
        }
        try snapshot.ensureTotalCapacity(self.allocator, snapshot.count() + 2);
        var it = fields.object.iterator();
        while (it.next()) |entry| {
            if (snapshot.getPtr(entry.key_ptr.*)) |target| {
                replace_owned(self.allocator, target, entry.value_ptr.*);
                self.allocator.free(entry.key_ptr.*);
            } else snapshot.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
        }
        fields.object.clearRetainingCapacity();
        replace_owned(self.allocator, summary(snapshot).getPtr("running").?, .{ .bool = false });
        set_count(self.allocator, summary(snapshot), "background_turns", 0);
        const background = &snapshot.getPtr("background").?.array;
        for (background.items) |value| free_value(self.allocator, value);
        background.clearRetainingCapacity();
        if (snapshot.getPtr("turns")) |turns| {
            var index: usize = 0;
            for (turns.object.values()) |*turn| {
                if (field_equals(turn.*, "state", "running")) {
                    replace_owned(self.allocator, turn.object.getPtr("state").?, states.items[index]);
                    states.items[index] = .null;
                    index += 1;
                }
            }
        }
        self.clear_foreground_turn();
        const blocks = snapshot.getPtr("blocks").?.array.items;
        shrink_settled_blocks(self.allocator, blocks, &self.string_capacities, true);
        enforce_command_output_budget(self.allocator, blocks, &self.string_capacities);
    }
};

fn status_running(status: Value) ?bool {
    const phase = string(get(status, "phase") orelse return null) orelse return null;
    if (eql(phase, "idle")) return false;
    for ([_][]const u8{ "planning", "thinking", "answering", "running_tool", "compacting", "waiting" }) |running| {
        if (eql(phase, running)) return true;
    }
    return null;
}

fn get(value: Value, key: []const u8) ?Value {
    return if (value == .object) value.object.get(key) else null;
}

fn string(value: Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}

fn unsigned(value: Value) ?u64 {
    return switch (value) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        .number_string => |text| std.fmt.parseInt(u64, text, 10) catch null,
        else => null,
    };
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn field_equals(value: Value, key: []const u8, expected: []const u8) bool {
    return eql(string(get(value, key) orelse return false) orelse return false, expected);
}

fn string_field(value: Value, key: []const u8) error{InvalidEvent}![]const u8 {
    return string(get(value, key) orelse return error.InvalidEvent) orelse error.InvalidEvent;
}

fn object_field(value: Value, key: []const u8) error{InvalidEvent}!Value {
    const field = get(value, key) orelse return error.InvalidEvent;
    return if (field == .object) field else error.InvalidEvent;
}

fn array_field(value: Value, key: []const u8) error{InvalidEvent}![]const Value {
    const field = get(value, key) orelse return error.InvalidEvent;
    return if (field == .array) field.array.items else error.InvalidEvent;
}

fn object_array_field(value: Value, key: []const u8) error{InvalidEvent}![]const Value {
    const values = try array_field(value, key);
    for (values) |item| if (item != .object) return error.InvalidEvent;
    return values;
}

fn optional_string(value: Value, key: []const u8) error{InvalidEvent}!void {
    if (get(value, key)) |field| if (field != .null and field != .string) return error.InvalidEvent;
}

fn optional_unsigned(value: Value, key: []const u8) error{InvalidEvent}!void {
    if (get(value, key)) |field| if (field != .null and unsigned(field) == null) return error.InvalidEvent;
}

fn require_fields(value: Value, strings: []const []const u8, integers: []const []const u8, booleans: []const []const u8) error{InvalidEvent}!void {
    for (strings) |key| _ = try string_field(value, key);
    for (integers) |key| if (unsigned(get(value, key) orelse return error.InvalidEvent) == null) return error.InvalidEvent;
    for (booleans) |key| if ((get(value, key) orelse return error.InvalidEvent) != .bool) return error.InvalidEvent;
}

fn validate_projection(snapshot: Value) error{InvalidEvent}!void {
    const session = try object_field(snapshot, "session");
    _ = try string_field(session, "session_id");
    try require_fields(session, &.{}, &.{ "background_turns", "attention" }, &.{"running"});
    _ = try array_field(snapshot, "blocks");
    _ = try array_field(snapshot, "interactions");
    _ = try array_field(snapshot, "background");
    for ([_][]const u8{ "status", "progress", "usage", "config", "draft" }) |key| _ = try object_field(snapshot, key);
    for ([_][]const u8{ "activity", "children" }) |key| _ = try array_field(snapshot, key);
    if (get(snapshot, "turns")) |turns| {
        if (turns != .object) return error.InvalidEvent;
        for (turns.object.values()) |turn| if (turn != .object) return error.InvalidEvent;
    }
}

fn validate_snapshot(allocator: Allocator, snapshot: Value) Error!void {
    try validate_projection(snapshot);
    _ = unsigned(get(snapshot, "seq") orelse return error.InvalidEvent) orelse return error.InvalidEvent;
    const session = get(snapshot, "session").?;
    try require_fields(session, &.{ "session_id", "title", "workspace_root", "model" }, &.{ "created_at_ms", "updated_at_ms", "attached_clients", "history_len" }, &.{});
    try optional_string(session, "parent_session_id");
    for ([_][]const u8{ "background_turns", "attention", "attached_clients" }) |key| {
        if (unsigned(get(session, key).?).? > std.math.maxInt(u32)) return error.InvalidEvent;
    }
    const draft = get(snapshot, "draft").?;
    try require_fields(draft, &.{"text"}, &.{"revision"}, &.{});
    const attachments = try object_array_field(draft, "attachments");
    for (attachments) |blob| try validate_blob(blob);
    try string_array(draft, "skills");
    const status = get(snapshot, "status").?;
    try require_fields(status, &.{ "phase", "label" }, &.{}, &.{});
    try optional_strings(status, &.{ "target", "provider" });
    try optional_unsigned(status, "step");
    try optional_unsigned(status, "elapsed_ms");
    const progress = get(snapshot, "progress").?;
    for (try object_array_field(progress, "nodes")) |node| {
        try require_fields(node, &.{ "id", "title", "state" }, &.{}, &.{});
        try optional_strings(node, &.{ "parent", "detail" });
    }
    for (try object_array_field(snapshot, "activity")) |activity| {
        try require_fields(activity, &.{ "id", "kind", "title" }, &.{"elapsed_ms"}, &.{});
        try optional_strings(activity, &.{ "target", "last_sentence" });
        try optional_unsigned(activity, "tokens");
        try optional_unsigned(activity, "steps");
        try optional_number(activity, "cost");
    }
    for (try object_array_field(snapshot, "children")) |child| {
        try require_fields(child, &.{ "child_id", "session_id", "state", "title" }, &.{}, &.{});
        try optional_strings(child, &.{ "name", "outcome" });
    }
    for (try object_array_field(snapshot, "background")) |turn| {
        try require_fields(turn, &.{ "turn_id", "title", "state" }, &.{}, &.{});
        try optional_unsigned(turn, "started_at_ms");
    }
    try validate_usage(get(snapshot, "usage").?);
    if (non_null(snapshot, "crew")) |crew| if (crew != .object) return error.InvalidEvent;
    const config = get(snapshot, "config").?;
    try require_fields(config, &.{ "model", "provider", "permission_mode" }, &.{}, &.{"fast_mode"});
    try optional_string(config, "effort");
    try string_array(config, "workspaces");
    for (try object_array_field(snapshot, "blocks")) |block| try validate_block(block);
    for (try object_array_field(snapshot, "interactions")) |interaction| try validate_interaction(interaction);
    try unique_ids(allocator, get(snapshot, "blocks").?.array.items, "block_id");
    try unique_ids(allocator, get(snapshot, "interactions").?.array.items, "interaction_id");
}

fn non_null(value: Value, key: []const u8) ?Value {
    const field = get(value, key) orelse return null;
    return if (field == .null) null else field;
}

fn optional_strings(value: Value, keys: []const []const u8) error{InvalidEvent}!void {
    for (keys) |key| try optional_string(value, key);
}

fn optional_number(value: Value, key: []const u8) error{InvalidEvent}!void {
    const field = non_null(value, key) orelse return;
    switch (field) {
        .integer, .float => {},
        .number_string => |text| _ = std.fmt.parseFloat(f64, text) catch return error.InvalidEvent,
        else => return error.InvalidEvent,
    }
}

fn optional_i32(value: Value, key: []const u8) error{InvalidEvent}!void {
    const field = non_null(value, key) orelse return;
    if (field != .integer or field.integer < std.math.minInt(i32) or field.integer > std.math.maxInt(i32)) return error.InvalidEvent;
}

fn string_array(value: Value, key: []const u8) error{InvalidEvent}!void {
    for (try array_field(value, key)) |item| if (item != .string) return error.InvalidEvent;
}

fn validate_blob(blob: Value) error{InvalidEvent}!void {
    try require_fields(blob, &.{ "blob_id", "mime_type" }, &.{"size"}, &.{});
    try optional_string(blob, "name");
}

fn validate_usage(usage: Value) error{InvalidEvent}!void {
    if (usage != .object) return error.InvalidEvent;
    for ([_][]const u8{ "input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "reasoning_tokens", "context_used", "context_size" }) |key| try optional_unsigned(usage, key);
    try optional_number(usage, "cost_usd");
}

fn validate_block(block: Value) error{InvalidEvent}!void {
    try require_fields(block, &.{ "block_id", "kind" }, &.{"created_at_ms"}, &.{});
    try optional_string(block, "turn_id");
    const kind = try string_field(block, "kind");
    if (eql(kind, "user")) {
        try require_fields(block, &.{"text"}, &.{}, &.{"steering"});
        try optional_string(block, "queued");
        for (try object_array_field(block, "images")) |blob| try validate_blob(blob);
        try string_array(block, "skills");
    } else if (eql(kind, "assistant")) {
        try require_fields(block, &.{"text"}, &.{}, &.{"streaming"});
        try optional_strings(block, &.{ "thinking", "model" });
    } else if (eql(kind, "tool")) {
        try require_fields(block, &.{ "tool_call_id", "name", "title", "tool_kind", "status", "args_summary" }, &.{}, &.{"output_truncated"});
        try optional_strings(block, &.{ "raw_input", "output", "collapsed_group", "child_session_id" });
        try optional_unsigned(block, "duration_ms");
        try optional_i32(block, "exit_code");
    } else if (eql(kind, "command_output")) {
        try require_fields(block, &.{ "command", "cwd", "output" }, &.{}, &.{"streaming"});
        try optional_string(block, "tool_call_id");
        try optional_i32(block, "exit_code");
        try optional_unsigned(block, "elided_bytes");
    } else if (eql(kind, "diff")) {
        try require_fields(block, &.{ "path", "status", "patch" }, &.{ "additions", "deletions" }, &.{});
        try optional_string(block, "old_path");
    } else if (eql(kind, "notice")) {
        try require_fields(block, &.{ "level", "text" }, &.{}, &.{});
        try optional_string(block, "code");
    } else if (eql(kind, "subagent")) {
        try require_fields(block, &.{ "child_id", "session_id", "title", "state" }, &.{}, &.{});
        try optional_strings(block, &.{ "name", "outcome" });
    } else if (eql(kind, "turn_summary")) {
        try require_fields(block, &.{}, &.{"elapsed_ms"}, &.{});
        try validate_usage(try object_field(block, "usage"));
        if (non_null(block, "evidence")) |evidence| try validate_evidence(evidence);
    } else if (eql(kind, "checklist")) {
        for (try object_array_field(block, "items")) |item| try require_fields(item, &.{ "text", "state" }, &.{}, &.{});
    } else if (eql(kind, "context")) {
        try require_fields(block, &.{"text"}, &.{}, &.{"compacted"});
    } else if (eql(kind, "welcome")) {
        try require_fields(block, &.{ "version", "workspace_root" }, &.{}, &.{});
        try string_array(block, "tips");
    } else if (eql(kind, "visual")) {
        try require_fields(block, &.{ "visual_id", "title", "summary", "placement", "mode" }, &.{"state_rev"}, &.{ "has_script", "closed" });
        try optional_strings(block, &.{ "scene_blob_id", "interaction_id" });
        try optional_unsigned(block, "tick_ms");
    }
    // Unknown discriminators deliberately retain their complete JSON payload.
}

fn validate_evidence(evidence: Value) error{InvalidEvent}!void {
    if (non_null(evidence, "done")) |done| {
        try require_fields(done, &.{ "condition", "verdict" }, &.{}, &.{});
        try string_array(done, "proof_commands");
    }
    for (try object_array_field(evidence, "commands")) |command| {
        try require_fields(command, &.{"command"}, &.{}, &.{"after_last_edit"});
        const exit = try object_field(command, "exit");
        if (eql(try string_field(exit, "kind"), "code")) {
            const code = get(exit, "code") orelse return error.InvalidEvent;
            if (code == .null) return error.InvalidEvent;
            try optional_i32(exit, "code");
        }
    }
    try string_array(evidence, "files_changed");
    for (try object_array_field(evidence, "decisions")) |decision| try require_fields(decision, &.{ "kind", "decision", "reason" }, &.{}, &.{});
}

fn validate_choices(value: Value, key: []const u8) error{InvalidEvent}!void {
    for (try object_array_field(value, key)) |choice| {
        try require_fields(choice, &.{ "id", "label" }, &.{}, &.{});
        try optional_string(choice, "description");
    }
}

fn is_app_interaction(interaction: Value) bool {
    return eql(string(get(interaction, "scope") orelse .null) orelse "", "app");
}

fn turn_interaction_count(items: []const Value) usize {
    var count: usize = 0;
    for (items) |item| count += @intFromBool(!is_app_interaction(item));
    return count;
}

fn validate_interaction(interaction: Value) error{InvalidEvent}!void {
    try require_fields(interaction, &.{ "interaction_id", "title", "kind" }, &.{"created_at_ms"}, &.{});
    try optional_string(interaction, "turn_id");
    const origin = try object_field(interaction, "origin");
    _ = try string_field(origin, "kind");
    try optional_string(origin, "label");
    const kind = try string_field(interaction, "kind");
    if (eql(kind, "permission")) {
        const action = try object_field(interaction, "action");
        try require_fields(action, &.{ "tool", "summary", "detail" }, &.{}, &.{});
        try string_array(action, "targets");
        try string_array(interaction, "risk_markers");
        for (try object_array_field(interaction, "choices")) |choice| try require_fields(choice, &.{ "id", "label", "scope" }, &.{}, &.{});
    } else if (eql(kind, "question")) {
        for (try object_array_field(interaction, "questions")) |question| {
            try require_fields(question, &.{ "id", "prompt" }, &.{}, &.{ "multi", "allow_other" });
            try validate_choices(question, "options");
        }
    } else if (eql(kind, "secret")) {
        try require_fields(interaction, &.{ "prompt", "field_label" }, &.{}, &.{});
    } else if (eql(kind, "confirm")) {
        try require_fields(interaction, &.{ "prompt", "confirm_label" }, &.{}, &.{"danger"});
        try optional_strings(interaction, &.{ "detail", "typed_confirmation" });
    } else if (eql(kind, "form")) {
        _ = try string_field(interaction, "submit_label");
        for (try object_array_field(interaction, "fields")) |field| {
            try require_fields(field, &.{ "id", "label", "type" }, &.{}, &.{"required"});
            if (non_null(field, "options") != null) try validate_choices(field, "options");
        }
    } else if (eql(kind, "choice")) {
        try require_fields(interaction, &.{"prompt"}, &.{}, &.{"multi"});
        try validate_choices(interaction, "options");
    }
}

fn validate_event(event: Value, kind: []const u8) Error!void {
    if (eql(kind, "block_added") or eql(kind, "block_updated")) {
        _ = try string_field(try object_field(event, "block"), "block_id");
        if (eql(kind, "block_added")) try optional_string(event, "after");
    } else if (eql(kind, "block_text_delta")) {
        try require_fields(event, &.{ "block_id", "field", "delta" }, &.{}, &.{});
    } else if (eql(kind, "block_removed")) {
        _ = try string_field(event, "block_id");
    } else if (eql(kind, "blocks_reset")) {
        _ = try object_array_field(event, "blocks");
    } else if (eql(kind, "activity") or eql(kind, "children") or eql(kind, "background")) {
        _ = try object_array_field(event, kind);
    } else if (is_replacement(kind)) {
        _ = try object_field(event, kind);
        if (eql(kind, "draft")) try require_fields(event, &.{}, &.{"origin_connection_id"}, &.{});
    } else if (eql(kind, "interaction_opened")) {
        _ = try string_field(try object_field(event, "interaction"), "interaction_id");
    } else if (eql(kind, "interaction_resolved")) {
        try require_fields(event, &.{ "interaction_id", "resolution" }, &.{}, &.{});
        try optional_unsigned(event, "by_connection_id");
    } else if (eql(kind, "suggestion")) {
        try optional_string(event, "text");
    } else if (eql(kind, "notice")) {
        try require_fields(event, &.{ "level", "text" }, &.{}, &.{});
        try optional_string(event, "code");
    } else if (eql(kind, "turn_started")) {
        try require_fields(event, &.{ "turn_id", "root" }, &.{}, &.{});
    } else if (eql(kind, "turn_finished")) {
        try require_fields(event, &.{ "turn_id", "outcome" }, &.{}, &.{});
        if (get(event, "usage")) |usage| if (usage != .null and usage != .object) return error.InvalidEvent;
    } else if (eql(kind, "session_closed")) {
        _ = try string_field(event, "reason");
    } else if (eql(kind, "visual_state_changed")) {
        try require_fields(event, &.{"visual_id"}, &.{"state_rev"}, &.{});
        try optional_strings(event, &.{ "scene_blob_id", "error" });
    }
}

fn is_block_event(kind: []const u8) bool {
    for ([_][]const u8{ "block_added", "block_updated", "block_removed", "block_text_delta", "blocks_reset" }) |block_kind| {
        if (eql(kind, block_kind)) return true;
    }
    return false;
}

fn background_marker(event: Value) error{InvalidEvent}!bool {
    const marker = get(event, "background") orelse return false;
    if (marker != .bool) return error.InvalidEvent;
    return marker.bool;
}

/// Input shape is validated by the entry point. A null target still validates
/// reset identities and supported delta fields, but has no block dependencies.
fn apply_block_event(allocator: Allocator, target: ?*Value, block_indices: *BlockIndex, capacities: *StringCapacities, event: Value, kind: []const u8) Error!ApplyOutcome {
    const delta_field = if (eql(kind, "block_text_delta")) try string_field(event, "field") else null;
    if (delta_field) |field| {
        if (!eql(field, "text") and !eql(field, "thinking") and !eql(field, "output")) return .reattach;
    }
    if (eql(kind, "blocks_reset")) try unique_ids(allocator, get(event, "blocks").?.array.items, "block_id");
    const value = target orelse return .applied;
    const blocks = &value.array;
    if (eql(kind, "block_added")) {
        const block = get(event, "block").?;
        const id = try string_field(block, "block_id");
        if (block_indices.contains(id)) return .reattach;
        const index = if (string(get(event, "after") orelse .null)) |after|
            (block_indices.get(after) orelse return .reattach) + 1
        else
            blocks.items.len;
        try block_indices.ensureUnusedCapacity(allocator, 1);
        const owned = try clone_value(allocator, block);
        errdefer free_value(allocator, owned);
        try blocks.insert(index, owned);
        const owned_id = owned.object.get("block_id").?.string;
        block_indices.putAssumeCapacityNoClobber(owned_id, index);
        for (blocks.items[index + 1 ..], index + 1..) |later, later_index| {
            if (string(get(later, "block_id") orelse .null)) |later_id| {
                if (block_indices.getPtr(later_id)) |slot| slot.* = later_index;
            }
        }
        if (field_equals(blocks.items[index], "kind", "command_output") and !is_streaming_block(blocks.items[index])) {
            enforce_command_output_budget(allocator, blocks.items, capacities);
        }
    } else if (eql(kind, "block_updated")) {
        const block = get(event, "block").?;
        const id = try string_field(block, "block_id");
        const index = block_indices.get(id) orelse return .reattach;
        const owned = try clone_value(allocator, block);
        const owned_id = owned.object.get("block_id").?.string;
        block_indices.getEntry(id).?.key_ptr.* = owned_id;
        replace_owned_with_capacities(allocator, capacities, &blocks.items[index], owned);
        if (!is_streaming_block(blocks.items[index])) {
            shrink_block_grown_strings(allocator, capacities, &blocks.items[index]);
            if (field_equals(blocks.items[index], "kind", "command_output")) {
                enforce_command_output_budget(allocator, blocks.items, capacities);
            }
        }
    } else if (delta_field) |field| {
        const index = block_indices.get(try string_field(event, "block_id")) orelse return .reattach;
        const block = &blocks.items[index];
        if (block.* != .object) return .reattach;
        const delta = try string_field(event, "delta");
        if (eql(field, "output") and field_equals(block.*, "kind", "command_output")) {
            if (get(block.*, "elided_bytes") == null) try put_clone(allocator, &block.object, "elided_bytes", .{ .integer = 0 });
            const text = block.object.getPtr("output") orelse return .reattach;
            if (text.* != .string) return .reattach;
            const old_ptr = @intFromPtr(text.string.ptr);
            const had_cap = capacities.get(old_ptr) != null;
            const old_cap = capacities.get(old_ptr) orelse text.string.len;
            try capacities.ensureUnusedCapacity(allocator, 1);
            var tail: std.ArrayList(u8) = .{
                .items = @constCast(text.string),
                .capacity = old_cap,
            };
            const removed = blk: {
                defer {
                    if (had_cap) _ = capacities.remove(old_ptr);
                    if (tail.capacity > tail.items.len) {
                        capacities.putAssumeCapacityNoClobber(@intFromPtr(tail.items.ptr), tail.capacity);
                    }
                    text.* = .{ .string = tail.items };
                }
                if (delta.len > 0 and tail.items.len +| delta.len > tail.capacity and tail.capacity < command_output_tail.max_bytes) {
                    const target_cap = @min(command_output_tail.max_bytes, @max(tail.items.len +| delta.len, @max(tail.capacity *| 2, 256)));
                    try tail.ensureTotalCapacityPrecise(allocator, target_cap);
                }
                break :blk try command_output_tail.append(allocator, &tail, delta);
            };
            const elided = block.object.getPtr("elided_bytes").?;
            const count = unsigned(elided.*) orelse return error.InvalidEvent;
            const next = std.math.add(u64, count, @intCast(removed)) catch return error.InvalidEvent;
            replace_owned(allocator, elided, try uint_value(allocator, next));
        } else if (block.object.getPtr(field)) |text| {
            if (text.* == .string) {
                try append_string_grow(allocator, capacities, text, delta);
            } else if (text.* == .null) {
                text.* = try clone_value(allocator, .{ .string = delta });
            } else return .reattach;
        } else {
            try put_clone(allocator, &block.object, field, .{ .string = delta });
        }
    } else if (eql(kind, "block_removed")) {
        const id = try string_field(event, "block_id");
        const index = block_indices.get(id) orelse return .reattach;
        _ = block_indices.remove(id);
        free_value_with_capacities(allocator, capacities, blocks.orderedRemove(index));
        for (blocks.items[index..], index..) |later, later_index| {
            if (string(get(later, "block_id") orelse .null)) |later_id| {
                if (block_indices.getPtr(later_id)) |slot| slot.* = later_index;
            }
        }
    } else if (eql(kind, "blocks_reset")) {
        const owned = try clone_value(allocator, get(event, "blocks").?);
        errdefer free_value(allocator, owned);
        var next_indices = try build_block_indices(allocator, owned.array.items);
        errdefer next_indices.deinit(allocator);
        replace_owned_with_capacities(allocator, capacities, value, owned);
        block_indices.deinit(allocator);
        block_indices.* = next_indices;
        enforce_command_output_budget(allocator, value.array.items, capacities);
    }
    return .applied;
}

fn is_streaming_block(block: Value) bool {
    if (get(block, "streaming")) |flag| return flag == .bool and flag.bool;
    return false;
}

fn shrink_string_to_exact(allocator: Allocator, capacities: *StringCapacities, text: *Value) void {
    if (text.* != .string) return;
    const slice = text.string;
    const old_ptr = @intFromPtr(slice.ptr);
    const old_cap = capacities.get(old_ptr) orelse return;
    if (old_cap <= slice.len) {
        _ = capacities.remove(old_ptr);
        return;
    }
    const old_alloc: []u8 = @constCast(slice.ptr)[0..old_cap];
    if (slice.len == 0) {
        allocator.free(old_alloc);
        _ = capacities.remove(old_ptr);
        text.* = .{ .string = &.{} };
        return;
    }
    if (allocator.resize(old_alloc, slice.len)) {
        _ = capacities.remove(old_ptr);
        return;
    }
    const exact = allocator.realloc(old_alloc, slice.len) catch return;
    _ = capacities.remove(old_ptr);
    text.* = .{ .string = exact };
}

fn shrink_block_grown_strings(allocator: Allocator, capacities: *StringCapacities, block: *Value) void {
    if (block.* != .object) return;
    inline for (.{ "text", "thinking", "output" }) |field_name| {
        if (block.object.getPtr(field_name)) |slot| {
            shrink_string_to_exact(allocator, capacities, slot);
        }
    }
}

fn shrink_settled_blocks(allocator: Allocator, blocks: []Value, capacities: *StringCapacities, include_streaming: bool) void {
    if (capacities.count() == 0) return;
    for (blocks) |*block| {
        if (!include_streaming and is_streaming_block(block.*)) continue;
        shrink_block_grown_strings(allocator, capacities, block);
    }
}

fn shrink_turn_blocks(allocator: Allocator, blocks: []Value, capacities: *StringCapacities, turn_id: []const u8) void {
    if (capacities.count() == 0) return;
    for (blocks) |*block| {
        if (!is_streaming_block(block.*) or field_equals(block.*, "turn_id", turn_id)) {
            shrink_block_grown_strings(allocator, capacities, block);
        }
    }
}

fn enforce_command_output_budget(allocator: Allocator, blocks: []Value, capacities: *StringCapacities) void {
    var total_bytes: usize = 0;
    for (blocks) |block| {
        if (block != .object) continue;
        if (!field_equals(block, "kind", "command_output")) continue;
        if (is_streaming_block(block)) continue;
        const output = string(get(block, "output") orelse .null) orelse continue;
        total_bytes +|= output.len;
    }
    if (total_bytes <= max_total_command_output_bytes) return;
    var excess = total_bytes - max_total_command_output_bytes;
    for (blocks) |*block| {
        if (excess == 0) break;
        if (block.* != .object) continue;
        if (!field_equals(block.*, "kind", "command_output")) continue;
        if (is_streaming_block(block.*)) continue;
        const output_slot = block.object.getPtr("output") orelse continue;
        if (output_slot.* != .string or output_slot.string.len == 0) continue;

        const old_slice = output_slot.string;
        const old_ptr = @intFromPtr(old_slice.ptr);
        const had_cap = capacities.get(old_ptr) != null;
        const old_cap = capacities.get(old_ptr) orelse old_slice.len;
        if (!had_cap) capacities.ensureUnusedCapacity(allocator, 1) catch continue;

        const current_elided: u64 = if (get(block.*, "elided_bytes")) |slot|
            unsigned(slot) orelse continue
        else blk: {
            put_clone(allocator, &block.object, "elided_bytes", .{ .integer = 0 }) catch continue;
            break :blk 0;
        };

        var tail: std.ArrayList(u8) = .{
            .items = @constCast(old_slice),
            .capacity = old_cap,
        };
        const removed = command_output_tail.discardPrefix(&tail, @min(excess, tail.items.len));
        if (removed == 0) continue;

        const next_elided = std.math.add(u64, current_elided, @intCast(removed)) catch std.math.maxInt(u64);
        const elided_value = uint_value(allocator, next_elided) catch continue;
        replace_owned(allocator, block.object.getPtr("elided_bytes").?, elided_value);

        const old_alloc: []u8 = @constCast(old_slice.ptr)[0..old_cap];
        if (tail.items.len == 0) {
            if (had_cap) _ = capacities.remove(old_ptr);
            allocator.free(old_alloc);
            output_slot.* = .{ .string = &.{} };
        } else if (allocator.resize(old_alloc, tail.items.len)) {
            if (had_cap) _ = capacities.remove(old_ptr);
            output_slot.* = .{ .string = tail.items };
        } else if (allocator.realloc(old_alloc, tail.items.len)) |exact| {
            if (had_cap) _ = capacities.remove(old_ptr);
            output_slot.* = .{ .string = exact };
        } else |_| {
            output_slot.* = .{ .string = tail.items };
            if (!had_cap and old_cap > tail.items.len) {
                capacities.putAssumeCapacityNoClobber(@intFromPtr(tail.items.ptr), old_cap);
            }
        }
        excess -|= removed;
    }
}

fn build_block_indices(allocator: Allocator, blocks: []const Value) Allocator.Error!BlockIndex {
    var indices: BlockIndex = .empty;
    errdefer indices.deinit(allocator);
    try indices.ensureTotalCapacity(allocator, @intCast(blocks.len));
    for (blocks, 0..) |block, index| {
        if (string(get(block, "block_id") orelse .null)) |id| indices.putAssumeCapacity(id, index);
    }
    return indices;
}

fn append_string_grow(allocator: Allocator, capacities: *StringCapacities, text: *Value, delta: []const u8) Allocator.Error!void {
    if (delta.len == 0) return;
    const old_slice = text.string;
    const old_len = old_slice.len;
    const new_len = std.math.add(usize, old_len, delta.len) catch return error.OutOfMemory;
    const old_ptr = @intFromPtr(old_slice.ptr);
    const old_cap = capacities.get(old_ptr) orelse old_len;
    if (new_len <= old_cap) {
        const raw_ptr: [*]u8 = @constCast(old_slice.ptr);
        @memcpy(raw_ptr[old_len..new_len], delta);
        text.* = .{ .string = raw_ptr[0..new_len] };
        return;
    }
    try capacities.ensureUnusedCapacity(allocator, 1);
    const target_cap = @max(new_len, @max(old_cap *| 2, 256));
    const old_alloc_slice: []u8 = @constCast(old_slice.ptr)[0..old_cap];
    const new_buf = try allocator.realloc(old_alloc_slice, target_cap);
    @memcpy(new_buf[old_len..new_len], delta);
    _ = capacities.remove(old_ptr);
    if (target_cap > new_len) {
        capacities.putAssumeCapacityNoClobber(@intFromPtr(new_buf.ptr), target_cap);
    }
    text.* = .{ .string = new_buf[0..new_len] };
}

fn validate_background_snapshot(allocator: Allocator, snapshot: Value) Error!void {
    _ = try string_field(snapshot, "turn_id");
    _ = unsigned(get(snapshot, "seq") orelse return error.InvalidEvent) orelse return error.InvalidEvent;
    const blocks = try object_array_field(snapshot, "blocks");
    for (blocks) |block| try validate_block(block);
    try unique_ids(allocator, blocks, "block_id");
}

fn is_replacement(kind: []const u8) bool {
    for ([_][]const u8{ "status", "progress", "activity", "children", "background", "usage", "config", "draft", "crew" }) |field| if (eql(kind, field)) return true;
    return false;
}

fn unique_ids(allocator: Allocator, values: []const Value, key: []const u8) Error!void {
    var seen: std.StringHashMap(void) = .init(allocator);
    defer seen.deinit();
    for (values) |value| {
        const entry = try seen.getOrPut(try string_field(value, key));
        if (entry.found_existing) return error.InvalidEvent;
    }
}

fn position(values: []const Value, key: []const u8, id: []const u8) ?usize {
    for (values, 0..) |value, index| if (field_equals(value, key, id)) return index;
    return null;
}

fn summary(snapshot: *Object) *Object {
    return &snapshot.getPtr("session").?.object;
}

fn summary_count(snapshot: *Object, key: []const u8) u64 {
    return unsigned(summary(snapshot).get(key) orelse .null) orelse 0;
}

fn set_count(allocator: Allocator, object: *Object, key: []const u8, count: usize) void {
    // A materialized JSON array cannot reach i64::MAX elements in this process.
    replace_owned(allocator, object.getPtr(key).?, .{ .integer = @intCast(count) });
}

fn known_turn(snapshot: *Object, id: []const u8) ?Value {
    const turns = snapshot.get("turns") orelse return null;
    return turns.object.get(id);
}

/// Transfers turn only on success, including when the turns map is first made.
fn put_turn(allocator: Allocator, snapshot: *Object, id: []const u8, turn: Value) Allocator.Error!void {
    if (snapshot.getPtr("turns")) |turns| return put_owned(allocator, &turns.object, id, turn);
    var turns: Object = .empty;
    errdefer turns.deinit(allocator);
    const key = try allocator.dupe(u8, id);
    errdefer allocator.free(key);
    try turns.put(allocator, key, turn);
    try put_owned(allocator, snapshot, "turns", .{ .object = turns });
}

fn uint_value(allocator: Allocator, value: u64) Allocator.Error!Value {
    if (value <= std.math.maxInt(i64)) return .{ .integer = @intCast(value) };
    return .{ .number_string = try std.fmt.allocPrint(allocator, "{d}", .{value}) };
}

fn replace_owned(allocator: Allocator, target: *Value, value: Value) void {
    free_value(allocator, target.*);
    target.* = value;
}

fn replace_owned_with_capacities(allocator: Allocator, capacities: *StringCapacities, target: *Value, value: Value) void {
    free_value_with_capacities(allocator, capacities, target.*);
    target.* = value;
}

/// Transfers value on success; the caller retains it on allocation failure.
fn put_owned(allocator: Allocator, object: *Object, key: []const u8, value: Value) Allocator.Error!void {
    if (object.getPtr(key)) |target| {
        replace_owned(allocator, target, value);
    } else {
        const owned_key = try allocator.dupe(u8, key);
        errdefer allocator.free(owned_key);
        try object.put(allocator, owned_key, value);
    }
}

fn put_clone(allocator: Allocator, object: *Object, key: []const u8, value: Value) Allocator.Error!void {
    const owned = try clone_value(allocator, value);
    errdefer free_value(allocator, owned);
    try put_owned(allocator, object, key, owned);
}

fn clone_value(allocator: Allocator, value: Value) Allocator.Error!Value {
    return switch (value) {
        .string => |text| .{ .string = try allocator.dupe(u8, text) },
        .number_string => |text| .{ .number_string = try allocator.dupe(u8, text) },
        .array => |array| blk: {
            var copy = std.json.Array.init(allocator);
            errdefer free_value(allocator, .{ .array = copy });
            try copy.ensureTotalCapacity(array.items.len);
            for (array.items) |item| copy.appendAssumeCapacity(try clone_value(allocator, item));
            break :blk .{ .array = copy };
        },
        .object => |object| blk: {
            var copy: Object = .empty;
            errdefer free_value(allocator, .{ .object = copy });
            try copy.ensureTotalCapacity(allocator, object.count());
            var it = object.iterator();
            while (it.next()) |entry| {
                const key = try allocator.dupe(u8, entry.key_ptr.*);
                errdefer allocator.free(key);
                const item = try clone_value(allocator, entry.value_ptr.*);
                copy.putAssumeCapacity(key, item);
            }
            break :blk .{ .object = copy };
        },
        else => value,
    };
}

fn free_value(allocator: Allocator, value: Value) void {
    free_value_with_capacities(allocator, null, value);
}

fn free_value_with_capacities(allocator: Allocator, capacities: ?*StringCapacities, value: Value) void {
    switch (value) {
        .string => |text| {
            if (capacities) |caps| {
                if (caps.fetchRemove(@intFromPtr(text.ptr))) |entry| {
                    allocator.free(@constCast(text.ptr)[0..entry.value]);
                    return;
                }
            }
            allocator.free(text);
        },
        .number_string => |text| allocator.free(text),
        .array => |array| {
            for (array.items) |item| free_value_with_capacities(allocator, capacities, item);
            var owned = array;
            owned.deinit();
        },
        .object => |object| {
            var it = object.iterator();
            while (it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                free_value_with_capacities(allocator, capacities, entry.value_ptr.*);
            }
            var owned = object;
            owned.deinit(allocator);
        },
        else => {},
    }
}

const test_snapshot_json =
    \\{"session":{"session_id":"s","title":"Session","workspace_root":"/tmp/project",
    \\"created_at_ms":1,"updated_at_ms":1,"running":false,"background_turns":0,
    \\"attention":0,"model":"model","attached_clients":1,"history_len":0},"seq":0,"blocks":[],
    \\"draft":{"revision":0,"text":"","attachments":[],"skills":[]},
    \\"interactions":[],"status":{"phase":"idle","label":"Idle"},"progress":{"nodes":[]},
    \\"activity":[],"children":[],"background":[],"usage":{},
    \\"config":{"model":"model","provider":"provider","fast_mode":false,
    \\"permission_mode":"ask","workspaces":["/tmp/project"]}}
;

const test_background_snapshot_json =
    \\{"turn_id":"bg","seq":10,"blocks":[{"block_id":"shared","turn_id":"bg",
    \\"kind":"assistant","created_at_ms":0,"text":"prefix","streaming":true}]}
;

fn test_store(allocator: Allocator) !SessionStore {
    var store = SessionStore.init(allocator);
    errdefer store.deinit();
    const parsed = try std.json.parseFromSlice(Value, allocator, test_snapshot_json, .{});
    defer parsed.deinit();
    try store.apply_snapshot(parsed.value);
    return store;
}

fn test_background_store(allocator: Allocator) !BackgroundStore {
    var store = BackgroundStore.init(allocator);
    errdefer store.deinit();
    const parsed = try std.json.parseFromSlice(Value, allocator, test_background_snapshot_json, .{});
    defer parsed.deinit();
    try store.apply_snapshot(parsed.value);
    return store;
}

fn test_event(store: anytype, event_seq: u64, kind: []const u8, fields: []const u8) !ApplyOutcome {
    const bytes = try std.fmt.allocPrint(std.testing.allocator, "{{\"session_id\":\"s\",\"seq\":{d},\"type\":\"{s}\"{s}{s}}}", .{ event_seq, kind, if (fields.len == 0) "" else ",", fields });
    defer std.testing.allocator.free(bytes);
    const parsed = try std.json.parseFromSlice(Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    return store.apply_event(parsed.value);
}

fn test_apply(store: *SessionStore, kind: []const u8, fields: []const u8) !void {
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(store, store.seq().? + 1, kind, fields));
}

fn expect_json(actual: Value, json: []const u8) !void {
    const expected = try std.json.parseFromSlice(Value, std.testing.allocator, json, .{});
    defer expected.deinit();
    try expect_value(actual, expected.value);
}

fn expect_value(actual: Value, expected: Value) anyerror!void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .object => |object| {
            try std.testing.expectEqual(object.count(), actual.object.count());
            var it = object.iterator();
            while (it.next()) |entry| try expect_value(actual.object.get(entry.key_ptr.*) orelse return error.TestExpectedEqual, entry.value_ptr.*);
        },
        .array => |array| {
            try std.testing.expectEqual(array.items.len, actual.array.items.len);
            for (array.items, actual.array.items) |want, value| try expect_value(value, want);
        },
        .string, .number_string => |text| try std.testing.expectEqualStrings(text, if (actual == .string) actual.string else actual.number_string),
        .integer => |number| try std.testing.expectEqual(number, actual.integer),
        .float => |number| try std.testing.expectEqual(number, actual.float),
        .bool => |boolean| try std.testing.expectEqual(boolean, actual.bool),
        .null => {},
    }
}

test "session store snapshot ownership replacement and atomic rejection" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try std.testing.expectEqualStrings("s", store.session_id().?);
    try test_apply(&store, "suggestion", "\"text\":\"old suggestion\"");
    try test_apply(&store, "notice", "\"level\":\"info\",\"text\":\"old notice\"");
    var invalid = try std.json.parseFromSlice(Value, std.testing.allocator, test_snapshot_json, .{});
    defer invalid.deinit();
    _ = invalid.value.object.getPtr("draft").?.object.swapRemove("revision");
    try std.testing.expectError(error.InvalidSnapshot, store.apply_snapshot(invalid.value));
    try std.testing.expectEqual(@as(?u64, 2), store.seq());
    try std.testing.expectEqualStrings("old suggestion", store.suggestion.?);
    {
        var fresh = try std.json.parseFromSlice(Value, std.testing.allocator, test_snapshot_json, .{});
        defer fresh.deinit();
        const blocks = try std.json.parseFromSlice(Value, std.testing.allocator, "[{\"block_id\":\"future\",\"kind\":\"future_kind\",\"created_at_ms\":0,\"new\":{\"kept\":true}}]", .{});
        defer blocks.deinit();
        fresh.value.object.getPtr("seq").?.* = .{ .integer = 17 };
        fresh.value.object.getPtr("blocks").?.* = blocks.value;
        try store.apply_snapshot(fresh.value);
    }
    // The parsers above have gone away: nested fields and object keys are owned.
    try std.testing.expectEqual(@as(?u64, 17), store.seq());
    try expect_json(store.snapshot.?.object.get("blocks").?, "[{\"block_id\":\"future\",\"kind\":\"future_kind\",\"created_at_ms\":0,\"new\":{\"kept\":true}}]");
    try std.testing.expect(store.suggestion == null);
}

test "session store duplicate gap unknown and cross-session envelopes" {
    var unattached = SessionStore.init(std.testing.allocator);
    defer unattached.deinit();
    try std.testing.expectEqual(ApplyOutcome.reattach, try test_event(&unattached, 1, "future", ""));
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try test_apply(&store, "notice", "\"level\":\"info\",\"text\":\"one\"");
    try std.testing.expectEqual(ApplyOutcome.ignored, try test_event(&store, 1, "notice", ""));
    try std.testing.expectEqual(ApplyOutcome.ignored, try test_event(&store, 0, "future", ""));
    try std.testing.expectEqual(ApplyOutcome.reattach, try test_event(&store, 3, "suggestion", "\"text\":\"gap\""));
    try std.testing.expectEqual(@as(?u64, 1), store.seq());
    try std.testing.expect(store.suggestion == null);
    try test_apply(&store, "future", "\"unknown\":{\"retained_by_server\":true}");
    try std.testing.expectEqual(@as(?u64, 2), store.seq());
    const wrong = try std.json.parseFromSlice(Value, std.testing.allocator, "{\"session_id\":\"other\",\"seq\":3,\"type\":\"future\"}", .{});
    defer wrong.deinit();
    try std.testing.expectError(error.SessionMismatch, store.apply_event(wrong.value));
    const malformed = try std.json.parseFromSlice(Value, std.testing.allocator, "{\"session_id\":\"s\",\"seq\":-1,\"type\":\"future\"}", .{});
    defer malformed.deinit();
    try std.testing.expectError(error.InvalidEvent, store.apply_event(malformed.value));
    try std.testing.expectEqual(@as(?u64, 2), store.seq());
}

test "session store unsigned sequence reaches u64 maximum without overflow" {
    var store = SessionStore.init(std.testing.allocator);
    defer store.deinit();
    var initial = try std.json.parseFromSlice(Value, std.testing.allocator, test_snapshot_json, .{});
    defer initial.deinit();
    initial.value.object.getPtr("seq").?.* = .{ .number_string = "18446744073709551614" };
    try store.apply_snapshot(initial.value);
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&store, std.math.maxInt(u64), "future", ""));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), store.seq());
    try std.testing.expectEqual(ApplyOutcome.ignored, try test_event(&store, std.math.maxInt(u64), "future", ""));
}

test "session store block ordering replacement removal reset and unknown kinds" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try test_apply(&store, "block_added", "\"block\":{\"block_id\":\"a\",\"kind\":\"assistant\",\"text\":\"A\"}");
    try test_apply(&store, "block_added", "\"block\":{\"block_id\":\"c\",\"kind\":\"future\",\"raw\":{\"x\":1}}");
    try test_apply(&store, "block_added", "\"block\":{\"block_id\":\"b\",\"text\":\"B\"},\"after\":\"a\"");
    try expect_json(store.snapshot.?.object.get("blocks").?, "[{\"block_id\":\"a\",\"kind\":\"assistant\",\"text\":\"A\"},{\"block_id\":\"b\",\"text\":\"B\"},{\"block_id\":\"c\",\"kind\":\"future\",\"raw\":{\"x\":1}}]");
    try test_apply(&store, "block_updated", "\"block\":{\"block_id\":\"b\",\"kind\":\"context\",\"text\":\"replacement\"}");
    try expect_json(store.snapshot.?.object.get("blocks").?.array.items[1], "{\"block_id\":\"b\",\"kind\":\"context\",\"text\":\"replacement\"}");
    for ([_]struct { kind: []const u8, fields: []const u8 }{
        .{ .kind = "block_added", .fields = "\"block\":{\"block_id\":\"a\"}" },
        .{ .kind = "block_added", .fields = "\"block\":{\"block_id\":\"d\"},\"after\":\"missing\"" },
        .{ .kind = "block_updated", .fields = "\"block\":{\"block_id\":\"missing\"}" },
        .{ .kind = "block_removed", .fields = "\"block_id\":\"missing\"" },
    }) |event| try std.testing.expectEqual(ApplyOutcome.reattach, try test_event(&store, 5, event.kind, event.fields));
    try std.testing.expectEqual(@as(?u64, 4), store.seq());
    try std.testing.expectError(error.InvalidEvent, test_event(&store, 5, "blocks_reset", "\"blocks\":[{\"block_id\":\"x\"},{\"block_id\":\"x\"}]"));
    try test_apply(&store, "block_removed", "\"block_id\":\"a\"");
    try test_apply(&store, "blocks_reset", "\"blocks\":[{\"block_id\":\"branch\",\"kind\":\"future\",\"opaque\":[1,2]}]");
    try expect_json(store.snapshot.?.object.get("blocks").?, "[{\"block_id\":\"branch\",\"kind\":\"future\",\"opaque\":[1,2]}]");
    try test_apply(&store, "blocks_reset", "\"blocks\":[]");
    try expect_json(store.snapshot.?.object.get("blocks").?, "[]");
}

test "session store deltas append unicode and nullable fields without losing gaps" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try test_apply(&store, "blocks_reset", "\"blocks\":[{\"block_id\":\"a\",\"text\":\"Hello \",\"thinking\":null},{\"block_id\":\"command\",\"output\":\"\",\"text\":false}]");
    try test_apply(&store, "block_text_delta", "\"block_id\":\"a\",\"field\":\"text\",\"delta\":\"世界\"");
    try test_apply(&store, "block_text_delta", "\"block_id\":\"a\",\"field\":\"thinking\",\"delta\":\"reason\"");
    try test_apply(&store, "block_text_delta", "\"block_id\":\"a\",\"field\":\"thinking\",\"delta\":\"ing\"");
    try test_apply(&store, "block_text_delta", "\"block_id\":\"a\",\"field\":\"output\",\"delta\":\"optional\"");
    try test_apply(&store, "block_text_delta", "\"block_id\":\"command\",\"field\":\"output\",\"delta\":\"✓\\n\"");
    try test_apply(&store, "block_text_delta", "\"block_id\":\"command\",\"field\":\"output\",\"delta\":\"\"");
    try expect_json(store.snapshot.?.object.get("blocks").?, "[{\"block_id\":\"a\",\"text\":\"Hello 世界\",\"thinking\":\"reasoning\",\"output\":\"optional\"},{\"block_id\":\"command\",\"output\":\"✓\\n\",\"text\":false}]");
    for ([_][]const u8{
        "\"block_id\":\"missing\",\"field\":\"text\",\"delta\":\"lost\"",
        "\"block_id\":\"a\",\"field\":\"future_field\",\"delta\":\"lost\"",
        "\"block_id\":\"command\",\"field\":\"text\",\"delta\":\"lost\"",
    }) |fields| try std.testing.expectEqual(ApplyOutcome.reattach, try test_event(&store, 8, "block_text_delta", fields));
    try std.testing.expectEqual(@as(?u64, 7), store.seq());
}

test "session store daemon summary updates metadata without advancing session events" {
    const alloc = std.testing.allocator;
    var store = try test_store(alloc);
    defer store.deinit();
    var parsed = try std.json.parseFromSlice(Value, alloc, test_snapshot_json, .{});
    defer parsed.deinit();
    var session = parsed.value.object.get("session").?;
    session.object.getPtr("title").?.* = .{ .string = "Renamed" };
    try std.testing.expect(try store.apply_summary(session));
    try std.testing.expectEqualStrings("Renamed", store.snapshot.?.object.get("session").?.object.get("title").?.string);
    try std.testing.expectEqual(@as(?u64, 0), store.seq());
    session.object.getPtr("session_id").?.* = .{ .string = "other" };
    try std.testing.expect(!try store.apply_summary(session));
    try std.testing.expectEqualStrings("s", store.session_id().?);
}

test "session store background transcript collisions never change foreground blocks" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    const foreground = "[{\"block_id\":\"shared\",\"turn_id\":\"foreground\",\"text\":\"foreground\",\"thinking\":\"reasoning\",\"output\":\"output\"},{\"block_id\":\"keep\",\"text\":\"retained\"}]";
    try test_apply(&store, "blocks_reset", "\"blocks\":" ++ foreground);
    for ([_]struct { kind: []const u8, fields: []const u8 }{
        .{ .kind = "block_added", .fields = "\"background\":true,\"block\":{\"block_id\":\"shared\",\"text\":\"background\"},\"after\":\"background-only\"" },
        .{ .kind = "block_updated", .fields = "\"background\":true,\"block\":{\"block_id\":\"shared\",\"text\":\"replacement\"}" },
        .{ .kind = "block_text_delta", .fields = "\"background\":true,\"block_id\":\"shared\",\"field\":\"text\",\"delta\":\" background\"" },
        .{ .kind = "block_text_delta", .fields = "\"background\":true,\"block_id\":\"shared\",\"field\":\"thinking\",\"delta\":\" background\"" },
        .{ .kind = "block_text_delta", .fields = "\"background\":true,\"block_id\":\"shared\",\"field\":\"output\",\"delta\":\" background\"" },
        .{ .kind = "block_removed", .fields = "\"background\":true,\"block_id\":\"shared\"" },
        .{ .kind = "blocks_reset", .fields = "\"background\":true,\"blocks\":[{\"block_id\":\"shared\",\"text\":\"background reset\"},{\"block_id\":\"background-only\"}]" },
    }) |event| {
        try test_apply(&store, event.kind, event.fields);
        try expect_json(store.snapshot.?.object.get("blocks").?, foreground);
    }
    try std.testing.expectEqual(@as(?u64, 8), store.seq());
    try expect_json(store.snapshot.?.object.get("background").?, "[]");
}

test "session store background transcript missing dependencies never force foreground reattach" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try test_apply(&store, "block_added", "\"block\":{\"block_id\":\"foreground\",\"text\":\"kept\"}");
    try test_apply(&store, "block_text_delta", "\"background\":true,\"block_id\":\"missing\",\"field\":\"text\",\"delta\":\"background\"");
    try test_apply(&store, "block_updated", "\"background\":true,\"block\":{\"block_id\":\"missing\",\"text\":\"background\"}");
    try test_apply(&store, "block_removed", "\"background\":true,\"block_id\":\"missing\"");
    try std.testing.expectEqual(@as(?u64, 4), store.seq());
    try std.testing.expectEqual(ApplyOutcome.reattach, try test_event(&store, 5, "block_text_delta", "\"block_id\":\"missing\",\"field\":\"text\",\"delta\":\"foreground\""));
    try std.testing.expectEqual(ApplyOutcome.reattach, try test_event(&store, 5, "block_text_delta", "\"background\":false,\"block_id\":\"missing\",\"field\":\"text\",\"delta\":\"foreground\""));
    try std.testing.expectEqual(@as(?u64, 4), store.seq());
    try expect_json(store.snapshot.?.object.get("blocks").?, "[{\"block_id\":\"foreground\",\"text\":\"kept\"}]");
}

test "session store background transcript shares strict global sequence gap and duplicate rules" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    const delta = "\"background\":true,\"block_id\":\"background-only\",\"field\":\"text\",\"delta\":\"background\"";
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&store, 1, "block_text_delta", delta));
    // Duplicates are ignored before payload validation, just like foreground events.
    try std.testing.expectEqual(ApplyOutcome.ignored, try test_event(&store, 1, "block_added", "\"background\":true"));
    try std.testing.expectEqual(ApplyOutcome.reattach, try test_event(&store, 3, "block_text_delta", delta));
    try std.testing.expectEqual(@as(?u64, 1), store.seq());
    try test_apply(&store, "notice", "\"level\":\"info\",\"text\":\"foreground event\"");
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&store, 3, "block_text_delta", delta));
    try std.testing.expectEqual(ApplyOutcome.ignored, try test_event(&store, 2, "blocks_reset", "\"background\":true"));
    const wrong = try std.json.parseFromSlice(Value, std.testing.allocator, "{\"session_id\":\"other\",\"seq\":4,\"type\":\"block_removed\",\"background\":true,\"block_id\":\"background-only\"}", .{});
    defer wrong.deinit();
    try std.testing.expectError(error.SessionMismatch, store.apply_event(wrong.value));
    try std.testing.expectEqual(@as(?u64, 3), store.seq());
    try expect_json(store.snapshot.?.object.get("blocks").?, "[]");
}

test "session store background transcript validates markers and payloads before advancing" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try test_apply(&store, "block_added", "\"block\":{\"block_id\":\"foreground\",\"text\":\"kept\"}");
    for ([_]struct { kind: []const u8, fields: []const u8 }{
        .{ .kind = "block_added", .fields = "\"background\":[],\"block\":{\"block_id\":\"a\"}" },
        .{ .kind = "block_updated", .fields = "\"background\":\"true\",\"block\":{\"block_id\":\"a\"}" },
        .{ .kind = "block_text_delta", .fields = "\"background\":1,\"block_id\":\"a\",\"field\":\"text\",\"delta\":\"x\"" },
        .{ .kind = "block_removed", .fields = "\"background\":null,\"block_id\":\"a\"" },
        .{ .kind = "blocks_reset", .fields = "\"background\":{},\"blocks\":[]" },
        .{ .kind = "block_added", .fields = "\"background\":true,\"block\":null" },
        .{ .kind = "block_added", .fields = "\"background\":true,\"block\":{\"block_id\":\"a\"},\"after\":1" },
        .{ .kind = "block_updated", .fields = "\"background\":true,\"block\":{\"block_id\":false}" },
        .{ .kind = "block_text_delta", .fields = "\"background\":true,\"block_id\":\"a\",\"field\":\"text\"" },
        .{ .kind = "block_text_delta", .fields = "\"background\":true,\"block_id\":\"a\",\"field\":1,\"delta\":\"x\"" },
        .{ .kind = "block_removed", .fields = "\"background\":true,\"block_id\":null" },
        .{ .kind = "blocks_reset", .fields = "\"background\":true,\"blocks\":[null]" },
        .{ .kind = "blocks_reset", .fields = "\"background\":true,\"blocks\":[{}]" },
        .{ .kind = "blocks_reset", .fields = "\"background\":true,\"blocks\":[{\"block_id\":\"same\"},{\"block_id\":\"same\"}]" },
    }) |event| {
        try std.testing.expectError(error.InvalidEvent, test_event(&store, 2, event.kind, event.fields));
        try std.testing.expectEqual(@as(?u64, 1), store.seq());
        try expect_json(store.snapshot.?.object.get("blocks").?, "[{\"block_id\":\"foreground\",\"text\":\"kept\"}]");
    }
    try std.testing.expectEqual(ApplyOutcome.reattach, try test_event(&store, 2, "block_text_delta", "\"background\":true,\"block_id\":\"a\",\"field\":\"future\",\"delta\":\"x\""));
    try std.testing.expectEqual(@as(?u64, 1), store.seq());
}

test "session store background transcript false markers preserve foreground and array replacements" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try test_apply(&store, "background", "\"background\":[{\"turn_id\":\"bg\"}]");
    try test_apply(&store, "block_added", "\"background\":false,\"block\":{\"block_id\":\"foreground\",\"text\":\"old\"}");
    try test_apply(&store, "block_updated", "\"background\":false,\"block\":{\"block_id\":\"foreground\",\"text\":\"new\"}");
    try test_apply(&store, "block_text_delta", "\"background\":false,\"block_id\":\"foreground\",\"field\":\"text\",\"delta\":\" text\"");
    try expect_json(store.snapshot.?.object.get("blocks").?, "[{\"block_id\":\"foreground\",\"text\":\"new text\"}]");
    try test_apply(&store, "block_removed", "\"background\":false,\"block_id\":\"foreground\"");
    try expect_json(store.snapshot.?.object.get("blocks").?, "[]");
    try test_apply(&store, "blocks_reset", "\"background\":false,\"blocks\":[{\"block_id\":\"replacement\"}]");
    try expect_json(store.snapshot.?.object.get("blocks").?, "[{\"block_id\":\"replacement\"}]");
    try expect_json(store.snapshot.?.object.get("background").?, "[{\"turn_id\":\"bg\"}]");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("background_turns").?, "1");
    try std.testing.expectError(error.InvalidEvent, test_event(&store, 7, "background", "\"background\":true"));
    try std.testing.expectEqual(@as(?u64, 6), store.seq());
    try test_apply(&store, "background", "\"background\":[]");
    try expect_json(store.snapshot.?.object.get("background").?, "[]");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("background_turns").?, "0");
}

test "background store snapshot ownership and atomic rejection" {
    var unattached = BackgroundStore.init(std.testing.allocator);
    defer unattached.deinit();
    try std.testing.expect(unattached.seq() == null);
    try std.testing.expect(unattached.turn_id() == null);
    try std.testing.expectEqual(ApplyOutcome.reattach, try test_event(&unattached, 11, "block_removed", "\"turn_id\":\"bg\",\"background\":true,\"block_id\":\"shared\""));
    var store = try test_background_store(std.testing.allocator);
    defer store.deinit();
    // The parser in test_background_store has already released its arena.
    try expect_json(store.snapshot.?, test_background_snapshot_json);
    try std.testing.expectEqualStrings("bg", store.turn_id().?);
    for ([_][]const u8{
        "{\"turn_id\":null,\"seq\":20,\"blocks\":[]}",
        "{\"turn_id\":\"bg\",\"seq\":-1,\"blocks\":[]}",
        "{\"turn_id\":\"bg\",\"seq\":20,\"blocks\":null}",
        "{\"turn_id\":\"bg\",\"seq\":20,\"blocks\":[{\"block_id\":\"a\",\"kind\":\"assistant\",\"created_at_ms\":0,\"text\":\"missing streaming\"}]}",
        "{\"turn_id\":\"bg\",\"seq\":20,\"blocks\":[{\"block_id\":\"same\",\"kind\":\"future\",\"created_at_ms\":0},{\"block_id\":\"same\",\"kind\":\"future\",\"created_at_ms\":1}]}",
    }) |json| {
        const parsed = try std.json.parseFromSlice(Value, std.testing.allocator, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidSnapshot, store.apply_snapshot(parsed.value));
        try expect_json(store.snapshot.?, test_background_snapshot_json);
    }
    {
        const replacement = try std.json.parseFromSlice(Value, std.testing.allocator, "{\"turn_id\":\"next\",\"seq\":25,\"blocks\":[]}", .{});
        defer replacement.deinit();
        try store.apply_snapshot(replacement.value);
    }
    try expect_json(store.snapshot.?, "{\"turn_id\":\"next\",\"seq\":25,\"blocks\":[]}");
}

test "background store scoped deltas accept global gaps duplicates unknown kinds and colliding ids" {
    var foreground = try test_store(std.testing.allocator);
    defer foreground.deinit();
    try test_apply(&foreground, "block_added", "\"block\":{\"block_id\":\"shared\",\"text\":\"foreground\"}");
    while (foreground.seq().? < 10) try test_apply(&foreground, "future", "");
    var background = try test_background_store(std.testing.allocator);
    defer background.deinit();
    const delta = "\"turn_id\":\"bg\",\"background\":true,\"block_id\":\"shared\",\"field\":\"text\",\"delta\":\" 世界\"";
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&foreground, 11, "block_text_delta", delta));
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&background, 11, "block_text_delta", delta));
    while (foreground.seq().? < 16) try test_apply(&foreground, "future", "");
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&foreground, 17, "block_text_delta", delta));
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&background, 17, "block_text_delta", delta));
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&foreground, 18, "block_finalized", "\"turn_id\":\"bg\",\"background\":true"));
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&background, 18, "block_finalized", "\"turn_id\":\"bg\",\"background\":true"));
    try std.testing.expectEqual(ApplyOutcome.ignored, try test_event(&background, 17, "blocks_reset", ""));
    try std.testing.expectEqual(ApplyOutcome.ignored, try test_event(&background, 18, "block_added", ""));
    try std.testing.expectEqual(ApplyOutcome.ignored, try test_event(&background, 20, "block_removed", "\"turn_id\":\"other\",\"background\":true,\"block_id\":\"shared\""));
    try std.testing.expectEqual(ApplyOutcome.ignored, try test_event(&background, 20, "block_removed", "\"turn_id\":\"bg\",\"background\":false,\"block_id\":\"shared\""));
    try std.testing.expectEqual(ApplyOutcome.ignored, try test_event(&background, 20, "block_removed", "\"turn_id\":\"bg\",\"block_id\":\"shared\""));
    try std.testing.expectError(error.InvalidEvent, test_event(&background, 20, "block_removed", "\"background\":true,\"block_id\":\"shared\""));
    try std.testing.expectError(error.InvalidEvent, test_event(&background, 20, "block_removed", "\"turn_id\":\"bg\",\"background\":\"true\",\"block_id\":\"shared\""));
    try std.testing.expectEqual(@as(?u64, 18), foreground.seq());
    try std.testing.expectEqual(@as(?u64, 18), background.seq());
    try expect_json(foreground.snapshot.?.object.get("blocks").?, "[{\"block_id\":\"shared\",\"text\":\"foreground\"}]");
    try expect_json(background.snapshot.?.object.get("blocks").?.array.items[0].object.get("text").?, "\"prefix 世界 世界\"");
}

test "background store reuses block ordering replacement removal reset and dependency rejection" {
    var store = try test_background_store(std.testing.allocator);
    defer store.deinit();
    const scope = "\"turn_id\":\"bg\",\"background\":true,";
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&store, 12, "block_added", scope ++ "\"block\":{\"block_id\":\"tail\",\"text\":\"tail\"},\"after\":\"shared\""));
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&store, 15, "block_added", scope ++ "\"block\":{\"block_id\":\"middle\",\"text\":\"old\"},\"after\":\"shared\""));
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&store, 20, "block_updated", scope ++ "\"block\":{\"block_id\":\"middle\",\"text\":\"new\",\"thinking\":null}"));
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&store, 24, "block_text_delta", scope ++ "\"block_id\":\"middle\",\"field\":\"thinking\",\"delta\":\"reasoning\""));
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&store, 30, "block_removed", scope ++ "\"block_id\":\"shared\""));
    try expect_json(store.snapshot.?.object.get("blocks").?, "[{\"block_id\":\"middle\",\"text\":\"new\",\"thinking\":\"reasoning\"},{\"block_id\":\"tail\",\"text\":\"tail\"}]");
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&store, 40, "blocks_reset", scope ++ "\"blocks\":[{\"block_id\":\"branch\",\"output\":false}]"));
    for ([_]struct { kind: []const u8, fields: []const u8 }{
        .{ .kind = "block_added", .fields = scope ++ "\"block\":{\"block_id\":\"branch\"}" },
        .{ .kind = "block_added", .fields = scope ++ "\"block\":{\"block_id\":\"next\"},\"after\":\"missing\"" },
        .{ .kind = "block_updated", .fields = scope ++ "\"block\":{\"block_id\":\"missing\"}" },
        .{ .kind = "block_removed", .fields = scope ++ "\"block_id\":\"missing\"" },
        .{ .kind = "block_text_delta", .fields = scope ++ "\"block_id\":\"missing\",\"field\":\"text\",\"delta\":\"lost\"" },
        .{ .kind = "block_text_delta", .fields = scope ++ "\"block_id\":\"branch\",\"field\":\"future\",\"delta\":\"lost\"" },
        .{ .kind = "block_text_delta", .fields = scope ++ "\"block_id\":\"branch\",\"field\":\"output\",\"delta\":\"lost\"" },
    }) |event| {
        try std.testing.expectEqual(ApplyOutcome.reattach, try test_event(&store, 41, event.kind, event.fields));
        try std.testing.expectEqual(@as(?u64, 40), store.seq());
        try expect_json(store.snapshot.?.object.get("blocks").?, "[{\"block_id\":\"branch\",\"output\":false}]");
    }
    try std.testing.expectError(error.InvalidEvent, test_event(&store, 41, "blocks_reset", scope ++ "\"blocks\":[{\"block_id\":\"same\"},{\"block_id\":\"same\"}]"));
    try std.testing.expectError(error.InvalidEvent, test_event(&store, 41, "block_text_delta", scope ++ "\"block_id\":\"branch\",\"field\":\"text\""));
    try std.testing.expectEqual(@as(?u64, 40), store.seq());
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&store, 42, "blocks_reset", scope ++ "\"blocks\":[]"));
    try expect_json(store.snapshot.?.object.get("blocks").?, "[]");
}

test "session store replaces every projection family without inventing usage" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    const changes = [_]struct { kind: []const u8, fields: []const u8, value: []const u8 }{
        .{ .kind = "status", .fields = "\"status\":{\"phase\":\"thinking\",\"label\":\"Thinking\"}", .value = "{\"phase\":\"thinking\",\"label\":\"Thinking\"}" },
        .{ .kind = "progress", .fields = "\"progress\":{\"nodes\":[{\"id\":\"n\",\"title\":\"Task\",\"state\":\"active\"}]}", .value = "{\"nodes\":[{\"id\":\"n\",\"title\":\"Task\",\"state\":\"active\"}]}" },
        .{ .kind = "activity", .fields = "\"activity\":[{\"id\":\"a\",\"title\":\"Read\"}]", .value = "[{\"id\":\"a\",\"title\":\"Read\"}]" },
        .{ .kind = "children", .fields = "\"children\":[{\"child_id\":\"c\",\"session_id\":\"child\"}]", .value = "[{\"child_id\":\"c\",\"session_id\":\"child\"}]" },
        .{ .kind = "background", .fields = "\"background\":[{\"turn_id\":\"bg\"}]", .value = "[{\"turn_id\":\"bg\"}]" },
        .{ .kind = "usage", .fields = "\"usage\":{\"output_tokens\":7}", .value = "{\"output_tokens\":7}" },
        .{ .kind = "config", .fields = "\"config\":{\"model\":\"new-model\",\"future\":true}", .value = "{\"model\":\"new-model\",\"future\":true}" },
        .{ .kind = "draft", .fields = "\"draft\":{\"revision\":3,\"text\":\"shared\",\"attachments\":[],\"skills\":[\"review\"]},\"origin_connection_id\":9", .value = "{\"revision\":3,\"text\":\"shared\",\"attachments\":[],\"skills\":[\"review\"]}" },
    };
    for (changes) |change| {
        try test_apply(&store, change.kind, change.fields);
        try expect_json(store.snapshot.?.object.get(change.kind).?, change.value);
    }
    try expect_json(store.snapshot.?.object.get("session").?.object.get("background_turns").?, "1");
    try std.testing.expect(store.snapshot.?.object.get("usage").?.object.get("input_tokens") == null);
    try test_apply(&store, "usage", "\"usage\":{}");
    try expect_json(store.snapshot.?.object.get("usage").?, "{}");
    try test_apply(&store, "background", "\"background\":[]");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("background_turns").?, "0");
}

test "session store interactions and suggestions are owned and independent" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try test_apply(&store, "interaction_opened", "\"interaction\":{\"interaction_id\":\"q\",\"title\":\"Question\",\"kind\":\"future\",\"payload\":{\"secret\":false}}");
    try test_apply(&store, "interaction_opened", "\"interaction\":{\"interaction_id\":\"q\",\"title\":\"Replacement\"}");
    try std.testing.expectEqual(@as(usize, 1), store.snapshot.?.object.get("interactions").?.array.items.len);
    try expect_json(store.snapshot.?.object.get("session").?.object.get("attention").?, "1");
    try expect_json(store.snapshot.?.object.get("interactions").?.array.items[0], "{\"interaction_id\":\"q\",\"title\":\"Replacement\"}");
    try test_apply(&store, "suggestion", "\"text\":\"Next prompt\"");
    try std.testing.expectEqualStrings("Next prompt", store.suggestion.?);
    try std.testing.expect(store.snapshot.?.object.get("suggestion") == null);
    try test_apply(&store, "notice", "\"level\":\"warning\",\"text\":\"Transient\",\"code\":\"note\",\"future\":[1]");
    try expect_json(store.snapshot.?.object.get("seq").?, "4");
    try expect_json(store.snapshot.?.object.get("blocks").?, "[]");
    try test_apply(&store, "interaction_resolved", "\"interaction_id\":\"missing\",\"resolution\":\"expired\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("attention").?, "1");
    try test_apply(&store, "interaction_resolved", "\"interaction_id\":\"q\",\"resolution\":\"answered\",\"by_connection_id\":10");
    try expect_json(store.snapshot.?.object.get("interactions").?, "[]");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("attention").?, "0");
    try test_apply(&store, "suggestion", "\"text\":null");
    try std.testing.expect(store.suggestion == null);
    try test_apply(&store, "suggestion", "\"text\":\"replacement\"");
    try test_apply(&store, "suggestion", "");
    try std.testing.expect(store.suggestion == null);
}

test "session store presents notices without retaining their payloads" {
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var store = try test_store(counting.allocator());
    defer store.deinit();
    try test_apply(&store, "notice", "\"level\":\"info\",\"text\":\"compacting\"");
    const live = counting.allocated_bytes - counting.freed_bytes;
    for (0..64) |_| try test_apply(&store, "notice", "\"level\":\"info\",\"text\":\"compacting\",\"code\":\"compaction\"");
    try std.testing.expectEqual(live, counting.allocated_bytes - counting.freed_bytes);
    try std.testing.expectEqual(@as(?u64, 65), store.seq());
}

test "session store foreground and background turns retain attribution through close" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try test_apply(&store, "turn_started", "\"turn_id\":\"fg\",\"root\":\"foreground\"");
    try test_apply(&store, "turn_started", "\"turn_id\":\"bg\",\"root\":\"background\"");
    try test_apply(&store, "turn_started", "\"turn_id\":\"bg\",\"root\":\"background\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("background_turns").?, "1");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"bg\",\"outcome\":\"cancelled\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("background_turns").?, "0");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"fg\",\"outcome\":\"completed\",\"usage\":{\"output_tokens\":12}");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "false");
    try expect_json(store.snapshot.?.object.get("turns").?.object.get("fg").?, "{\"turn_id\":\"fg\",\"root\":\"foreground\",\"state\":\"finished\",\"outcome\":\"completed\",\"usage\":{\"output_tokens\":12}}");
    try expect_json(store.snapshot.?.object.get("usage").?, "{\"output_tokens\":12}");
    try test_apply(&store, "turn_started", "\"turn_id\":\"closing-fg\",\"root\":\"foreground\"");
    try test_apply(&store, "background", "\"background\":[{\"turn_id\":\"closing-bg\"}]");
    try test_apply(&store, "turn_started", "\"turn_id\":\"closing-bg\",\"root\":\"background\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("background_turns").?, "1");
    try test_apply(&store, "session_closed", "\"reason\":\"removed\"");
    try expect_json(store.snapshot.?.object.get("closed").?, "true");
    try expect_json(store.snapshot.?.object.get("close_reason").?, "\"removed\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "false");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("background_turns").?, "0");
    try expect_json(store.snapshot.?.object.get("background").?, "[]");
    try expect_json(store.snapshot.?.object.get("turns").?.object.get("closing-fg").?.object.get("state").?, "\"finished\"");
    try expect_json(store.snapshot.?.object.get("turns").?.object.get("closing-bg").?.object.get("state").?, "\"finished\"");
}

test "session store background snapshot finish and repeated finish do not stop foreground" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try test_apply(&store, "turn_started", "\"turn_id\":\"fg\",\"root\":\"foreground\"");
    try test_apply(&store, "background", "\"background\":[{\"turn_id\":\"restored\"},{\"turn_id\":\"other\"}]");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"restored\",\"outcome\":\"failed\",\"usage\":null");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"restored\",\"outcome\":\"failed\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("background_turns").?, "1");
    try expect_json(store.snapshot.?.object.get("background").?, "[{\"turn_id\":\"other\"}]");
    try expect_json(store.snapshot.?.object.get("turns").?.object.get("restored").?.object.get("root").?, "\"background\"");
    try expect_json(store.snapshot.?.object.get("usage").?, "{}");
}

test "session store malformed known families cannot mutate or advance" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    const malformed = [_]struct { kind: []const u8, fields: []const u8 }{
        .{ .kind = "block_added", .fields = "\"block\":null" },
        .{ .kind = "block_added", .fields = "\"block\":{\"block_id\":\"a\"},\"after\":1" },
        .{ .kind = "block_updated", .fields = "\"block\":{\"block_id\":false}" },
        .{ .kind = "block_removed", .fields = "\"block_id\":null" },
        .{ .kind = "block_text_delta", .fields = "\"block_id\":\"a\",\"field\":\"text\"" },
        .{ .kind = "block_text_delta", .fields = "\"block_id\":1,\"field\":\"text\",\"delta\":\"x\"" },
        .{ .kind = "blocks_reset", .fields = "\"blocks\":[null]" },
        .{ .kind = "status", .fields = "\"status\":[]" },
        .{ .kind = "progress", .fields = "\"progress\":false" },
        .{ .kind = "activity", .fields = "\"activity\":[null]" },
        .{ .kind = "children", .fields = "\"children\":{}" },
        .{ .kind = "background", .fields = "\"background\":[false]" },
        .{ .kind = "usage", .fields = "\"usage\":0" },
        .{ .kind = "config", .fields = "\"config\":[]" },
        .{ .kind = "draft", .fields = "\"draft\":{}" },
        .{ .kind = "interaction_opened", .fields = "\"interaction\":{\"interaction_id\":true}" },
        .{ .kind = "interaction_resolved", .fields = "\"interaction_id\":\"i\",\"resolution\":1" },
        .{ .kind = "interaction_resolved", .fields = "\"interaction_id\":\"i\",\"resolution\":\"answered\",\"by_connection_id\":-1" },
        .{ .kind = "suggestion", .fields = "\"text\":1" },
        .{ .kind = "notice", .fields = "\"level\":\"info\",\"text\":false" },
        .{ .kind = "turn_started", .fields = "\"turn_id\":\"t\",\"root\":false" },
        .{ .kind = "turn_finished", .fields = "\"turn_id\":\"t\",\"outcome\":\"completed\",\"usage\":[]" },
        .{ .kind = "session_closed", .fields = "\"reason\":null" },
    };
    for (malformed) |event| {
        try std.testing.expectError(error.InvalidEvent, test_event(&store, 1, event.kind, event.fields));
        try std.testing.expectEqual(@as(?u64, 0), store.seq());
        try std.testing.expect(store.suggestion == null);
        try expect_json(store.snapshot.?, test_snapshot_json);
    }
}

fn allocation_scenario(allocator: Allocator) !void {
    var store = try test_store(allocator);
    defer store.deinit();
    try test_apply(&store, "block_added", "\"block\":{\"block_id\":\"a\",\"text\":\"hello\"}");
    try test_apply(&store, "block_text_delta", "\"block_id\":\"a\",\"field\":\"text\",\"delta\":\" world\"");
    try test_apply(&store, "turn_started", "\"turn_id\":\"bg\",\"root\":\"background\"");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"bg\",\"outcome\":\"completed\",\"usage\":{\"output_tokens\":1}");
    try test_apply(&store, "turn_started", "\"turn_id\":\"fg\",\"root\":\"foreground\"");
    try test_apply(&store, "suggestion", "\"text\":\"owned\"");
    try test_apply(&store, "notice", "\"level\":\"info\",\"text\":\"owned\"");
    try test_apply(&store, "interaction_opened", "\"interaction\":{\"interaction_id\":\"i\"}");
    const crew = try std.json.parseFromSlice(Value, std.testing.allocator, "{\"kind\":\"crew\",\"cemetery\":{\"available\":false,\"incomplete\":true,\"records\":[{\"id\":\"retained\"}]}}", .{});
    defer crew.deinit();
    try store.apply_crew(crew.value);
    try test_apply(&store, "crew", "\"crew\":{\"kind\":\"crew\",\"future\":[1,2]}");
    try test_apply(&store, "session_closed", "\"reason\":\"removed\"");
}

test "session store releases partial owned values on allocation failure" {
    try test_tier.requireSlow();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocation_scenario, .{});
}

fn background_allocation_scenario(allocator: Allocator) !void {
    var store = try test_background_store(allocator);
    defer store.deinit();
    const scope = "\"turn_id\":\"bg\",\"background\":true,";
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&store, 12, "block_text_delta", scope ++ "\"block_id\":\"shared\",\"field\":\"text\",\"delta\":\" appended\""));
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&store, 15, "block_updated", scope ++ "\"block\":{\"block_id\":\"shared\",\"text\":\"replacement\"}"));
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&store, 20, "block_added", scope ++ "\"block\":{\"block_id\":\"next\"},\"after\":\"shared\""));
    try std.testing.expectEqual(ApplyOutcome.applied, try test_event(&store, 25, "blocks_reset", scope ++ "\"blocks\":[{\"block_id\":\"branch\",\"opaque\":[1,2]}]"));
}

test "background store releases partial owned values on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, background_allocation_scenario, .{});
}

test "session store preserves long canonical histories and cross-turn block attribution" {
    try test_tier.requireSlow();
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    var initial = try std.json.parseFromSlice(Value, std.testing.allocator, test_snapshot_json, .{});
    defer initial.deinit();
    const allocator = initial.arena.allocator();
    const blocks = &initial.value.object.getPtr("blocks").?.array;
    try blocks.ensureTotalCapacity(3000);
    for (0..3000) |index| {
        var block: Value = .{ .object = .empty };
        try block.object.put(allocator, "block_id", .{ .string = try std.fmt.allocPrint(allocator, "history-{d}", .{index}) });
        try block.object.put(allocator, "kind", .{ .string = "context" });
        try block.object.put(allocator, "created_at_ms", .{ .integer = 0 });
        try block.object.put(allocator, "text", .{ .string = "canonical history" });
        try block.object.put(allocator, "compacted", .{ .bool = false });
        blocks.appendAssumeCapacity(block);
    }
    try store.apply_snapshot(initial.value);
    try test_apply(&store, "turn_started", "\"turn_id\":\"foreground\",\"root\":\"foreground\"");
    try test_apply(&store, "block_added", "\"block\":{\"block_id\":\"steer\",\"turn_id\":\"foreground\",\"kind\":\"user\",\"steering\":true,\"text\":\"typed continuation\"}");
    try test_apply(&store, "turn_started", "\"turn_id\":\"background\",\"root\":\"background\"");
    try test_apply(&store, "block_added", "\"block\":{\"block_id\":\"tool\",\"turn_id\":\"background\",\"kind\":\"tool\",\"status\":\"in_progress\"}");
    try test_apply(&store, "block_updated", "\"block\":{\"block_id\":\"tool\",\"turn_id\":\"background\",\"kind\":\"tool\",\"status\":\"completed\",\"output\":\"terminal result\"}");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"background\",\"outcome\":\"completed\"");
    const history = store.snapshot.?.object.get("blocks").?.array.items;
    try std.testing.expectEqual(@as(usize, 3002), history.len);
    try expect_json(history[0].object.get("block_id").?, "\"history-0\"");
    try expect_json(history[2999].object.get("block_id").?, "\"history-2999\"");
    try expect_json(history[3000].object.get("turn_id").?, "\"foreground\"");
    try expect_json(history[3001].object.get("turn_id").?, "\"background\"");
    try expect_json(history[3001].object.get("status").?, "\"completed\"");
    try test_apply(&store, "blocks_reset", "\"blocks\":[{\"block_id\":\"interrupted-prefix\",\"turn_id\":\"foreground\",\"text\":\"prefix\"}]");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"foreground\",\"outcome\":\"cancelled\"");
    try test_apply(&store, "turn_started", "\"turn_id\":\"next\",\"root\":\"foreground\"");
    try test_apply(&store, "block_added", "\"block\":{\"block_id\":\"next-output\",\"turn_id\":\"next\",\"text\":\"\"}");
    try test_apply(&store, "block_text_delta", "\"block_id\":\"next-output\",\"field\":\"text\",\"delta\":\"live\"");
    try expect_json(store.snapshot.?.object.get("blocks").?, "[{\"block_id\":\"interrupted-prefix\",\"turn_id\":\"foreground\",\"text\":\"prefix\"},{\"block_id\":\"next-output\",\"turn_id\":\"next\",\"text\":\"live\"}]");
}

test "session store preserves simultaneous approvals and questions without foreground reassignment" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try test_apply(&store, "turn_started", "\"turn_id\":\"fg\",\"root\":\"foreground\"");
    try test_apply(&store, "interaction_opened", "\"interaction\":{\"interaction_id\":\"approval-a\",\"turn_id\":\"bg-a\",\"kind\":\"permission\"}");
    try test_apply(&store, "interaction_opened", "\"interaction\":{\"interaction_id\":\"approval-b\",\"turn_id\":\"bg-b\",\"kind\":\"permission\"}");
    try test_apply(&store, "interaction_opened", "\"interaction\":{\"interaction_id\":\"question\",\"turn_id\":\"fg\",\"kind\":\"question\"}");
    try expect_json(store.snapshot.?.object.get("interactions").?, "[{\"interaction_id\":\"approval-a\",\"turn_id\":\"bg-a\",\"kind\":\"permission\"},{\"interaction_id\":\"approval-b\",\"turn_id\":\"bg-b\",\"kind\":\"permission\"},{\"interaction_id\":\"question\",\"turn_id\":\"fg\",\"kind\":\"question\"}]");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("attention").?, "3");
    try test_apply(&store, "interaction_resolved", "\"interaction_id\":\"approval-a\",\"resolution\":\"answered\"");
    try expect_json(store.snapshot.?.object.get("interactions").?.array.items[0].object.get("interaction_id").?, "\"approval-b\"");
    try expect_json(store.snapshot.?.object.get("interactions").?.array.items[1].object.get("interaction_id").?, "\"question\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
}

test "session store rejects duplicate snapshot identities before replacing state" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    for ([_]struct { field: []const u8, values: []const u8 }{
        .{ .field = "blocks", .values = "[{\"block_id\":\"same\",\"kind\":\"future\",\"created_at_ms\":0},{\"block_id\":\"same\",\"kind\":\"future\",\"created_at_ms\":1}]" },
        .{ .field = "interactions", .values = "[{\"interaction_id\":\"same\",\"title\":\"A\",\"kind\":\"future\",\"created_at_ms\":0,\"origin\":{\"kind\":\"root\"}},{\"interaction_id\":\"same\",\"title\":\"B\",\"kind\":\"future\",\"created_at_ms\":1,\"origin\":{\"kind\":\"root\"}}]" },
    }) |duplicate| {
        var initial = try std.json.parseFromSlice(Value, std.testing.allocator, test_snapshot_json, .{});
        defer initial.deinit();
        const values = try std.json.parseFromSlice(Value, std.testing.allocator, duplicate.values, .{});
        defer values.deinit();
        initial.value.object.getPtr(duplicate.field).?.* = values.value;
        try std.testing.expectError(error.InvalidSnapshot, store.apply_snapshot(initial.value));
        try expect_json(store.snapshot.?, test_snapshot_json);
    }
}

test "session store validates known snapshot payloads without hiding them as unknown" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    for ([_]struct { field: []const u8, values: []const u8 }{
        .{ .field = "blocks", .values = "[{\"block_id\":\"a\",\"kind\":\"assistant\",\"created_at_ms\":0,\"text\":\"missing streaming\"}]" },
        .{ .field = "blocks", .values = "[{\"block_id\":\"tool\",\"kind\":\"tool\",\"created_at_ms\":0,\"status\":\"completed\"}]" },
        .{ .field = "interactions", .values = "[{\"interaction_id\":\"q\",\"kind\":\"question\",\"title\":\"Q\",\"created_at_ms\":0,\"origin\":{\"kind\":\"root\"},\"questions\":null}]" },
        .{ .field = "usage", .values = "{\"input_tokens\":\"unknown\"}" },
        .{ .field = "config", .values = "{\"model\":\"m\",\"provider\":\"p\",\"permission_mode\":\"ask\",\"fast_mode\":false,\"workspaces\":[],\"effort\":1}" },
    }) |malformed| {
        var initial = try std.json.parseFromSlice(Value, std.testing.allocator, test_snapshot_json, .{});
        defer initial.deinit();
        const values = try std.json.parseFromSlice(Value, std.testing.allocator, malformed.values, .{});
        defer values.deinit();
        initial.value.object.getPtr(malformed.field).?.* = values.value;
        try std.testing.expectError(error.InvalidSnapshot, store.apply_snapshot(initial.value));
        try expect_json(store.snapshot.?, test_snapshot_json);
    }
}

test "session store attach crew refresh owns fields without advancing replay cursor" {
    var unattached = SessionStore.init(std.testing.allocator);
    defer unattached.deinit();
    var empty: Object = .empty;
    defer empty.deinit(std.testing.allocator);
    try std.testing.expectError(error.InvalidSnapshot, unattached.apply_crew(.{ .object = empty }));
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try test_apply(&store, "suggestion", "\"text\":\"keep suggestion\"");
    try test_apply(&store, "notice", "\"level\":\"info\",\"text\":\"keep notice\"");
    {
        const parsed = try std.json.parseFromSlice(Value, std.testing.allocator, "{\"kind\":\"crew\",\"employees\":[{\"id\":\"main\"}],\"future\":{\"kept\":true}}", .{});
        defer parsed.deinit();
        try store.apply_crew(parsed.value);
    }
    try expect_json(store.snapshot.?.object.get("crew").?, "{\"kind\":\"crew\",\"employees\":[{\"id\":\"main\"}],\"future\":{\"kept\":true}}");
    try std.testing.expectEqual(@as(?u64, 2), store.seq());
    try std.testing.expectEqualStrings("keep suggestion", store.suggestion.?);
    try std.testing.expectError(error.InvalidSnapshot, store.apply_crew(.null));
    try std.testing.expectEqual(@as(?u64, 2), store.seq());
    try expect_json(store.snapshot.?.object.get("crew").?, "{\"kind\":\"crew\",\"employees\":[{\"id\":\"main\"}],\"future\":{\"kept\":true}}");
    try test_apply(&store, "crew", "\"crew\":{\"kind\":\"crew\",\"employees\":[],\"new\":7}");
    try expect_json(store.snapshot.?.object.get("crew").?, "{\"kind\":\"crew\",\"employees\":[],\"new\":7}");
    try std.testing.expectEqual(@as(?u64, 3), store.seq());
    try std.testing.expectError(error.InvalidEvent, test_event(&store, 4, "crew", "\"crew\":[]"));
    try std.testing.expectEqual(@as(?u64, 3), store.seq());
    try expect_json(store.snapshot.?.object.get("crew").?, "{\"kind\":\"crew\",\"employees\":[],\"new\":7}");
}

test "session store first crew event inserts an optional projection field" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try std.testing.expect(store.snapshot.?.object.get("crew") == null);
    try test_apply(&store, "crew", "\"crew\":{\"kind\":\"crew\",\"future\":{\"enabled\":true}}");
    try expect_json(store.snapshot.?.object.get("crew").?, "{\"kind\":\"crew\",\"future\":{\"enabled\":true}}");
}

test "session store snapshot-only turn finish never invents foreground ownership" {
    var store = SessionStore.init(std.testing.allocator);
    defer store.deinit();
    var initial = try std.json.parseFromSlice(Value, std.testing.allocator, test_snapshot_json, .{});
    defer initial.deinit();
    initial.value.object.getPtr("session").?.object.getPtr("running").?.* = .{ .bool = true };
    initial.value.object.getPtr("status").?.object.getPtr("phase").?.* = .{ .string = "thinking" };
    try store.apply_snapshot(initial.value);
    try test_apply(&store, "turn_finished", "\"turn_id\":\"unattributed\",\"outcome\":\"completed\",\"usage\":{\"output_tokens\":2}");
    try expect_json(store.snapshot.?.object.get("turns").?.object.get("unattributed").?, "{\"turn_id\":\"unattributed\",\"state\":\"finished\",\"outcome\":\"completed\",\"usage\":{\"output_tokens\":2}}");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    try expect_json(store.snapshot.?.object.get("usage").?, "{\"output_tokens\":2}");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"unattributed\",\"outcome\":\"completed\"");
    try std.testing.expect(store.snapshot.?.object.get("turns").?.object.get("unattributed").?.object.get("root") == null);
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    try test_apply(&store, "turn_started", "\"turn_id\":\"future-root\",\"root\":\"future\"");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"future-root\",\"outcome\":\"completed\"");
    try expect_json(store.snapshot.?.object.get("turns").?.object.get("future-root").?.object.get("root").?, "\"future\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    try test_apply(&store, "background", "\"background\":[{\"turn_id\":\"late-background\"}]");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"late-background\",\"outcome\":\"cancelled\"");
    try expect_json(store.snapshot.?.object.get("turns").?.object.get("late-background").?.object.get("root").?, "\"background\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("background_turns").?, "0");
}

test "session store authoritative background membership overrides foreground start once" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try test_apply(&store, "turn_started", "\"turn_id\":\"detached\",\"root\":\"foreground\"");
    try test_apply(&store, "background", "\"background\":[{\"turn_id\":\"detached\"},{\"turn_id\":\"other\"}]");
    try test_apply(&store, "turn_started", "\"turn_id\":\"current\",\"root\":\"foreground\"");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"detached\",\"outcome\":\"completed\"");
    try expect_json(store.snapshot.?.object.get("turns").?.object.get("detached").?, "{\"turn_id\":\"detached\",\"root\":\"background\",\"state\":\"finished\",\"outcome\":\"completed\"}");
    try expect_json(store.snapshot.?.object.get("background").?, "[{\"turn_id\":\"other\"}]");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("background_turns").?, "1");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"detached\",\"outcome\":\"completed\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("background_turns").?, "1");
    // A fresh background projection can identify a previously unattributed
    // finish. Removing its authoritative row must decrement that projection.
    try test_apply(&store, "turn_finished", "\"turn_id\":\"late-attribution\",\"outcome\":\"completed\"");
    try test_apply(&store, "background", "\"background\":[{\"turn_id\":\"late-attribution\"},{\"turn_id\":\"other\"}]");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"late-attribution\",\"outcome\":\"completed\"");
    try expect_json(store.snapshot.?.object.get("turns").?.object.get("late-attribution").?.object.get("root").?, "\"background\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("background_turns").?, "1");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"late-attribution\",\"outcome\":\"completed\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("background_turns").?, "1");
}

test "session store unknown finish converges only when authoritative idle status arrives" {
    var store = SessionStore.init(std.testing.allocator);
    defer store.deinit();
    var initial = try std.json.parseFromSlice(Value, std.testing.allocator, test_snapshot_json, .{});
    defer initial.deinit();
    initial.value.object.getPtr("status").?.object.getPtr("phase").?.* = .{ .string = "thinking" };
    try store.apply_snapshot(initial.value);
    // Status wins over the snapshot summary's stale running=false value.
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    try std.testing.expect(store.foreground_turn_id == null);
    try test_apply(&store, "turn_finished", "\"turn_id\":\"unknown\",\"outcome\":\"completed\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    try std.testing.expect(store.foreground_turn_id == null);
    try std.testing.expect(store.snapshot.?.object.get("turns").?.object.get("unknown").?.object.get("root") == null);
    try test_apply(&store, "block_added", "\"block\":{\"block_id\":\"late-output\",\"turn_id\":\"unknown\",\"text\":\"retained\"}");
    try test_apply(&store, "status", "\"status\":{\"phase\":\"idle\",\"label\":\"Idle\"}");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "false");
    try std.testing.expect(store.foreground_turn_id == null);
    try expect_json(store.snapshot.?.object.get("blocks").?, "[{\"block_id\":\"late-output\",\"turn_id\":\"unknown\",\"text\":\"retained\"}]");
}

test "session store stale foreground finish cannot clear newer observed foreground" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try test_apply(&store, "turn_started", "\"turn_id\":\"previous\",\"root\":\"foreground\"");
    try test_apply(&store, "turn_started", "\"turn_id\":\"current\",\"root\":\"foreground\"");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"previous\",\"outcome\":\"completed\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    try std.testing.expectEqualStrings("current", store.foreground_turn_id.?);
    try expect_json(store.snapshot.?.object.get("turns").?.object.get("previous").?.object.get("state").?, "\"finished\"");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"current\",\"outcome\":\"completed\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "false");
    try std.testing.expect(store.foreground_turn_id == null);
    // A later authoritative running phase does not revive an old identity.
    try test_apply(&store, "status", "\"status\":{\"phase\":\"thinking\",\"label\":\"Thinking\"}");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"current\",\"outcome\":\"completed\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    try std.testing.expect(store.foreground_turn_id == null);
}

test "session store status phases and snapshot replacement reset observed ownership" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try test_apply(&store, "turn_started", "\"turn_id\":\"observed\",\"root\":\"foreground\"");
    try test_apply(&store, "status", "\"status\":{\"phase\":\"future_phase\",\"label\":\"Future\"}");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    try std.testing.expectEqualStrings("observed", store.foreground_turn_id.?);
    try std.testing.expectError(error.InvalidSnapshot, store.apply_snapshot(.null));
    try std.testing.expectEqualStrings("observed", store.foreground_turn_id.?);
    try test_apply(&store, "status", "\"status\":{\"phase\":\"idle\",\"label\":\"Idle\"}");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "false");
    try std.testing.expect(store.foreground_turn_id == null);
    try test_apply(&store, "status", "\"status\":{\"phase\":\"future_phase\",\"label\":\"Future\"}");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "false");
    for ([_][]const u8{ "planning", "thinking", "answering", "running_tool", "compacting", "waiting" }) |phase| {
        var status: Object = .empty;
        defer status.deinit(std.testing.allocator);
        try status.put(std.testing.allocator, "phase", .{ .string = phase });
        var event: Object = .empty;
        defer event.deinit(std.testing.allocator);
        try event.put(std.testing.allocator, "seq", .{ .integer = @intCast(store.seq().? + 1) });
        try event.put(std.testing.allocator, "session_id", .{ .string = "s" });
        try event.put(std.testing.allocator, "type", .{ .string = "status" });
        try event.put(std.testing.allocator, "status", .{ .object = status });
        try std.testing.expectEqual(ApplyOutcome.applied, try store.apply_event(.{ .object = event }));
        try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
        try std.testing.expect(store.foreground_turn_id == null);
        try test_apply(&store, "status", "\"status\":{\"phase\":\"idle\",\"label\":\"Idle\"}");
    }
    try test_apply(&store, "turn_started", "\"turn_id\":\"pre-reconnect\",\"root\":\"foreground\"");
    var initial = try std.json.parseFromSlice(Value, std.testing.allocator, test_snapshot_json, .{});
    defer initial.deinit();
    initial.value.object.getPtr("status").?.object.getPtr("phase").?.* = .{ .string = "thinking" };
    try store.apply_snapshot(initial.value);
    try std.testing.expect(store.foreground_turn_id == null);
    try test_apply(&store, "turn_finished", "\"turn_id\":\"pre-reconnect\",\"outcome\":\"completed\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    initial.value.object.getPtr("session").?.object.getPtr("running").?.* = .{ .bool = true };
    initial.value.object.getPtr("status").?.object.getPtr("phase").?.* = .{ .string = "idle" };
    try store.apply_snapshot(initial.value);
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "false");
}

test "session store background handoff clears observation before a late finish" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try test_apply(&store, "turn_started", "\"turn_id\":\"detached\",\"root\":\"foreground\"");
    try test_apply(&store, "background", "\"background\":[{\"turn_id\":\"detached\"}]");
    try std.testing.expect(store.foreground_turn_id == null);
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    try test_apply(&store, "background", "\"background\":[]");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"detached\",\"outcome\":\"completed\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    try std.testing.expect(store.foreground_turn_id == null);
    try expect_json(store.snapshot.?.object.get("session").?.object.get("background_turns").?, "0");
    try test_apply(&store, "status", "\"status\":{\"phase\":\"idle\",\"label\":\"Idle\"}");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "false");
}

test "session store matching background finish clears identity without clearing running" {
    var store = try test_store(std.testing.allocator);
    defer store.deinit();
    try test_apply(&store, "background", "\"background\":[{\"turn_id\":\"conflict\"}]");
    try test_apply(&store, "turn_started", "\"turn_id\":\"conflict\",\"root\":\"foreground\"");
    try std.testing.expectEqualStrings("conflict", store.foreground_turn_id.?);
    try test_apply(&store, "turn_finished", "\"turn_id\":\"conflict\",\"outcome\":\"completed\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    try std.testing.expect(store.foreground_turn_id == null);
    try expect_json(store.snapshot.?.object.get("turns").?.object.get("conflict").?.object.get("root").?, "\"background\"");
    try expect_json(store.snapshot.?.object.get("background").?, "[]");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("background_turns").?, "0");
    try test_apply(&store, "turn_finished", "\"turn_id\":\"conflict\",\"outcome\":\"completed\"");
    try expect_json(store.snapshot.?.object.get("session").?.object.get("running").?, "true");
    try std.testing.expect(store.foreground_turn_id == null);
    try expect_json(store.snapshot.?.object.get("session").?.object.get("background_turns").?, "0");
}

test "session store command deltas retain exact bounded UTF8 tails" {
    const alloc = std.testing.allocator;
    var store = try test_store(alloc);
    defer store.deinit();
    try test_apply(&store, "block_added", "\"block\":{\"block_id\":\"command\",\"kind\":\"command_output\",\"created_at_ms\":0,\"command\":\"cat output.txt\",\"cwd\":\"/workspace\",\"output\":\"\",\"streaming\":true}");
    const source = try alloc.alloc(u8, (command_output_tail.max_bytes / 3 + 100) * 3);
    defer alloc.free(source);
    for (0..source.len / 3) |index| @memcpy(source[index * 3 ..][0..3], "界");
    var offset: usize = 0;
    while (offset < source.len) {
        const end = @min(source.len, offset + 8190);
        const event = try std.json.Stringify.valueAlloc(alloc, .{ .session_id = "s", .seq = store.seq().? + 1, .type = "block_text_delta", .block_id = "command", .field = "output", .delta = source[offset..end] }, .{});
        defer alloc.free(event);
        const parsed = try std.json.parseFromSlice(Value, alloc, event, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(ApplyOutcome.applied, try store.apply_event(parsed.value));
        offset = end;
    }
    const block = store.snapshot.?.object.get("blocks").?.array.items[0].object;
    try std.testing.expectEqual(@as(i64, 300), block.get("elided_bytes").?.integer);
    try std.testing.expectEqualStrings(source[300..], block.get("output").?.string);
}

test "session store block index stays consistent across lifecycle mutations and large streaming deltas" {
    const alloc = std.testing.allocator;
    var store = try test_store(alloc);
    defer store.deinit();
    try test_apply(&store, "block_added", "\"block\":{\"block_id\":\"b1\",\"kind\":\"assistant\",\"text\":\"\",\"streaming\":true}");
    try test_apply(&store, "block_added", "\"block\":{\"block_id\":\"b3\",\"kind\":\"assistant\",\"text\":\"tail\",\"streaming\":false}");
    try test_apply(&store, "block_added", "\"block\":{\"block_id\":\"b2\",\"kind\":\"assistant\",\"text\":\"\",\"thinking\":\"\",\"streaming\":true},\"after\":\"b1\"");
    try std.testing.expectEqual(@as(?usize, 0), store.block_indices.get("b1"));
    try std.testing.expectEqual(@as(?usize, 1), store.block_indices.get("b2"));
    try std.testing.expectEqual(@as(?usize, 2), store.block_indices.get("b3"));
    try std.testing.expectEqualStrings("b2", store.block_by_id("b2").?.object.get("block_id").?.string);

    var expected_text: std.ArrayList(u8) = .empty;
    defer expected_text.deinit(alloc);
    var expected_thinking: std.ArrayList(u8) = .empty;
    defer expected_thinking.deinit(alloc);
    for (0..512) |i| {
        const chunk = "token-chunk-0123456789 ";
        try test_apply(&store, "block_text_delta", "\"block_id\":\"b2\",\"field\":\"text\",\"delta\":\"" ++ chunk ++ "\"");
        try expected_text.appendSlice(alloc, chunk);
        if (i % 4 == 0) {
            try test_apply(&store, "block_text_delta", "\"block_id\":\"b2\",\"field\":\"thinking\",\"delta\":\"think \"");
            try expected_thinking.appendSlice(alloc, "think ");
        }
    }
    const b2 = store.block_by_id("b2").?;
    try std.testing.expectEqualStrings(expected_text.items, b2.object.get("text").?.string);
    try std.testing.expectEqualStrings(expected_thinking.items, b2.object.get("thinking").?.string);
    try std.testing.expect(store.string_capacities.count() > 0);

    try test_apply(&store, "block_updated", "\"block\":{\"block_id\":\"b2\",\"kind\":\"assistant\",\"text\":\"final\",\"streaming\":false}");
    try std.testing.expectEqual(@as(u32, 0), store.string_capacities.count());
    try std.testing.expectEqualStrings("final", store.block_by_id("b2").?.object.get("text").?.string);

    try test_apply(&store, "block_removed", "\"block_id\":\"b1\"");
    try std.testing.expect(store.block_by_id("b1") == null);
    try std.testing.expectEqual(@as(?usize, 0), store.block_indices.get("b2"));
    try std.testing.expectEqual(@as(?usize, 1), store.block_indices.get("b3"));

    try test_apply(&store, "blocks_reset", "\"blocks\":[{\"block_id\":\"r1\",\"text\":\"one\"},{\"block_id\":\"r2\",\"text\":\"two\"}]");
    try std.testing.expectEqual(@as(u32, 2), store.block_indices.count());
    try std.testing.expectEqual(@as(?usize, 0), store.block_indices.get("r1"));
    try std.testing.expectEqual(@as(?usize, 1), store.block_indices.get("r2"));
    try test_apply(&store, "block_text_delta", "\"block_id\":\"r2\",\"field\":\"text\",\"delta\":\"+more\"");
    try std.testing.expectEqualStrings("two+more", store.block_by_id("r2").?.object.get("text").?.string);

    // Replacing the snapshot releases grown buffers and rebuilds block_indices cleanly.
    var fresh = try std.json.parseFromSlice(Value, alloc, test_snapshot_json, .{});
    defer fresh.deinit();
    try store.apply_snapshot(fresh.value);
    try std.testing.expectEqual(@as(u32, 0), store.block_indices.count());
    try std.testing.expectEqual(@as(u32, 0), store.string_capacities.count());
}

test "session store shrinks settled grown buffers and bounds cross-block command_output tails" {
    const alloc = std.testing.allocator;
    var store = try test_store(alloc);
    defer store.deinit();

    try test_apply(&store, "turn_started", "\"turn_id\":\"t1\",\"root\":\"foreground\"");
    try test_apply(&store, "block_added", "\"block\":{\"block_id\":\"a1\",\"turn_id\":\"t1\",\"kind\":\"assistant\",\"text\":\"\",\"thinking\":\"\",\"streaming\":true}");
    for (0..32) |_| {
        try test_apply(&store, "block_text_delta", "\"block_id\":\"a1\",\"field\":\"text\",\"delta\":\"0123456789abcdef\"");
        try test_apply(&store, "block_text_delta", "\"block_id\":\"a1\",\"field\":\"thinking\",\"delta\":\"thought-\"");
    }
    try std.testing.expect(store.string_capacities.count() > 0);
    try test_apply(&store, "turn_finished", "\"turn_id\":\"t1\",\"outcome\":\"completed\"");
    try std.testing.expectEqual(@as(u32, 0), store.string_capacities.count());

    // Add 5 settled 1 MiB command_output blocks plus 1 active streaming block:
    // oldest settled block is trimmed to keep settled total <= 4 MiB while live block is untouched.
    const payload = try alloc.alloc(u8, command_output_tail.max_bytes);
    defer alloc.free(payload);
    @memset(payload, 'x');
    for (0..5) |i| {
        const block_id = try std.fmt.allocPrint(alloc, "cmd-{d}", .{i});
        defer alloc.free(block_id);
        const event = try std.json.Stringify.valueAlloc(alloc, .{
            .session_id = "s",
            .seq = store.seq().? + 1,
            .type = "block_added",
            .block = .{
                .block_id = block_id,
                .kind = "command_output",
                .created_at_ms = 0,
                .command = "cat",
                .cwd = "/tmp",
                .output = payload,
                .elided_bytes = 0,
                .streaming = false,
            },
        }, .{});
        defer alloc.free(event);
        const parsed = try std.json.parseFromSlice(Value, alloc, event, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(ApplyOutcome.applied, try store.apply_event(parsed.value));
    }
    const live_event = try std.json.Stringify.valueAlloc(alloc, .{
        .session_id = "s",
        .seq = store.seq().? + 1,
        .type = "block_added",
        .block = .{
            .block_id = "cmd-live",
            .kind = "command_output",
            .created_at_ms = 0,
            .command = "tail -f",
            .cwd = "/tmp",
            .output = payload,
            .elided_bytes = 0,
            .streaming = true,
        },
    }, .{});
    defer alloc.free(live_event);
    const live_parsed = try std.json.parseFromSlice(Value, alloc, live_event, .{});
    defer live_parsed.deinit();
    try std.testing.expectEqual(ApplyOutcome.applied, try store.apply_event(live_parsed.value));

    const oldest = store.block_by_id("cmd-0").?.object;
    try std.testing.expectEqual(@as(usize, 0), oldest.get("output").?.string.len);
    try std.testing.expectEqual(@as(i64, @intCast(command_output_tail.max_bytes)), oldest.get("elided_bytes").?.integer);

    var settled_total: usize = 0;
    for (0..5) |i| {
        const block_id = try std.fmt.allocPrint(alloc, "cmd-{d}", .{i});
        defer alloc.free(block_id);
        settled_total += store.block_by_id(block_id).?.object.get("output").?.string.len;
    }
    try std.testing.expectEqual(max_total_command_output_bytes, settled_total);
    try std.testing.expectEqual(command_output_tail.max_bytes, store.block_by_id("cmd-live").?.object.get("output").?.string.len);
}
