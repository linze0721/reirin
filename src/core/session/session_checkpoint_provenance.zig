//! Binds captured bytes only to the new turn that produced their provenance.
//! A selected historical head is an anchor, never a capture destination.
const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const tree = @import("session_tree.zig");
const Allocator = std.mem.Allocator;

pub const Binding = struct { user_id: u64, after_id: u64 };

pub const State = struct {
    session_id: ?[]u8 = null,
    parent_id: u64 = 0,
    last_id: u64 = 0,
    before_reference: ?[]u8 = null,
    /// After bytes are captured only once BOTH the turn durably committed (UI
    /// thread) and its owner released the writer lease after end hooks (worker
    /// thread). Either order is possible; whichever lands second captures.
    committed: bool = false,
    writer_released: bool = false,

    pub fn deinit(self: *State, alloc: Allocator) void {
        if (self.session_id) |id| mem_utils.free(alloc, id);
        if (self.before_reference) |id| mem_utils.free(alloc, id);
        self.* = .{};
    }

    pub fn begin(self: *State, alloc: Allocator, session_id: []const u8, parent_id: u64, last_id: u64) !void {
        const owned = try mem_utils.dupe(alloc, session_id);
        self.deinit(alloc);
        self.session_id = owned;
        self.parent_id = parent_id;
        self.last_id = last_id;
    }

    /// True only for a capture that began before a now-committed, now-quiescent turn.
    pub fn pending_after(self: *const State) bool {
        return self.session_id != null and self.committed and self.writer_released;
    }

    pub fn set_before_reference(self: *State, alloc: Allocator, reference: []const u8) !void {
        const owned = try mem_utils.dupe(alloc, reference);
        if (self.before_reference) |old| mem_utils.free(alloc, old);
        self.before_reference = owned;
    }

    pub fn resolve(self: *const State, session_id: []const u8, entries: []const tree.Entry, selected: u64) !?Binding {
        const owner = self.session_id orelse return null;
        if (!std.mem.eql(u8, owner, session_id)) return error.CheckpointCaptureSessionChanged;
        // This includes a historical branch head with no checkpoint. It must
        // remain unavailable even when current workspace bytes can be captured.
        if (selected <= self.last_id) return null;
        const terminal = try entry_at(entries, selected);
        if (terminal.kind != .turn_completed and terminal.kind != .interrupted) return null;
        var cursor = selected;
        var user: ?u64 = null;
        while (cursor > self.last_id) {
            const entry = try entry_at(entries, cursor);
            if (entry.kind == .user) {
                if (user != null) return error.CheckpointCaptureMultipleTurns;
                user = entry.id;
            }
            cursor = entry.parent_id;
        }
        if (cursor != self.parent_id) return error.CheckpointCaptureParentChanged;
        return if (user) |id| .{ .user_id = id, .after_id = selected } else null;
    }
};

fn entry_at(entries: []const tree.Entry, id: u64) !tree.Entry {
    if (id == 0 or id > entries.len) return error.InvalidCheckpointProvenance;
    const entry = entries[@intCast(id - 1)];
    if (entry.id != id or entry.parent_id >= id) return error.InvalidCheckpointProvenance;
    return entry;
}

fn fixture(id: u64, parent: u64, kind: @TypeOf(@as(tree.Entry, undefined).kind)) tree.Entry {
    return .{ .id = id, .parent_id = parent, .kind = kind, .timestamp_ms = 0, .text = "", .label = null, .checkpoint = null, .before_checkpoint = null, .selected = false };
}

test "session navigation capture binds only the new branch and rejects owner changes" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    const entries = [_]tree.Entry{
        fixture(1, 0, .user), fixture(2, 1, .assistant), fixture(3, 2, .turn_completed),
        fixture(4, 3, .user), fixture(5, 4, .assistant), fixture(6, 5, .turn_completed),
        fixture(7, 2, .user), fixture(8, 7, .assistant), fixture(9, 8, .turn_completed),
    };
    try state.begin(alloc, "session", 2, 6);
    try state.set_before_reference(alloc, "fileB");
    for ([_]u64{ 2, 3, 6, 8 }) |selected| {
        try std.testing.expect(try state.resolve("session", &entries, selected) == null);
    }
    const binding = (try state.resolve("session", &entries, 9)).?;
    try std.testing.expectEqual(@as(u64, 7), binding.user_id);
    try std.testing.expectEqual(@as(u64, 9), binding.after_id);
    try std.testing.expectEqualStrings("fileB", state.before_reference.?);
    try std.testing.expectError(error.CheckpointCaptureSessionChanged, state.resolve("fork", &entries, 9));
    state.parent_id = 3;
    try std.testing.expectError(error.CheckpointCaptureParentChanged, state.resolve("session", &entries, 9));
}

test "session navigation capture rejects malformed and multi-turn provenance" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    try state.begin(alloc, "session", 1, 1);
    const cases = [_]struct {
        entries: [4]tree.Entry,
        selected: u64,
        expected_error: anyerror,
    }{
        .{
            .entries = .{ fixture(1, 0, .user), fixture(2, 1, .user), fixture(3, 2, .user), fixture(4, 3, .turn_completed) },
            .selected = 4,
            .expected_error = error.CheckpointCaptureMultipleTurns,
        },
        .{
            .entries = .{ fixture(1, 0, .user), fixture(2, 1, .user), fixture(3, 2, .assistant), fixture(4, 4, .turn_completed) },
            .selected = 4,
            .expected_error = error.InvalidCheckpointProvenance,
        },
        .{
            .entries = .{ fixture(1, 0, .user), fixture(2, 1, .user), fixture(4, 2, .assistant), fixture(4, 3, .turn_completed) },
            .selected = 4,
            .expected_error = error.InvalidCheckpointProvenance,
        },
        .{
            .entries = .{ fixture(1, 0, .user), fixture(2, 1, .user), fixture(3, 2, .assistant), fixture(4, 3, .turn_completed) },
            .selected = 5,
            .expected_error = error.InvalidCheckpointProvenance,
        },
    };
    for (cases) |case| {
        try std.testing.expectError(case.expected_error, state.resolve("session", &case.entries, case.selected));
    }
}
