const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const list_window = @import("../shared/list_window.zig");
const checkpoints = @import("../workspace/workspace_checkpoints.zig");
const io_mod = @import("../shared/io.zig");
const workspace_coordination = @import("../workspace/workspace_coordination.zig");

const Allocator = std.mem.Allocator;

pub const Mode = enum { fork, tree, recover };
pub const Filter = enum { conversation, users, labeled, all };
pub const Phase = enum { browse, choose_restore, attest_writers, confirm_restore };
pub const EntryKind = enum { user, assistant, tool, checkpoint, completed, summary, backup };

/// All strings belong to State; the UI only borrows entries.
pub const Entry = struct {
    id: u64,
    parent_id: ?u64 = null,
    depth: usize = 0,
    kind: EntryKind,
    text: []const u8,
    label: ?[]const u8 = null,
    active: bool = false,
    navigable: bool = true,
    checkpoint_available: bool = false,
    backup_id: ?[]const u8 = null,
    journal_name: ?[]const u8 = null,
    collapsed: bool = false,
    hidden: bool = false,

    fn deinit(self: *Entry, alloc: Allocator) void {
        mem_utils.free(alloc, self.text);
        if (self.label) |label| mem_utils.free(alloc, label);
        if (self.backup_id) |id| mem_utils.free(alloc, id);
        if (self.journal_name) |name| mem_utils.free(alloc, name);
        self.* = undefined;
    }
};

pub const Selection = struct {
    id: u64,
    mode: Mode,
    restore_files: bool,
};

pub const State = struct {
    active: bool = false,
    mode: Mode = .tree,
    phase: Phase = .browse,
    filter: Filter = .conversation,
    head_id: u64 = 0,
    entries: std.ArrayList(Entry) = .empty,
    selected: usize = 0,
    window_start: usize = 0,
    target_id: ?u64 = null,
    restore_choice: bool = false,
    external_writers_stopped: bool = false,
    query: std.ArrayList(u8) = .empty,
    feedback: ?[]u8 = null,
    restore_plan: ?checkpoints.PreparedRestore = null,
    restore_lock: ?workspace_coordination.Lease = null,
    restore_directory: ?io_mod.VerifiedDir = null,

    pub fn clear_restore(self: *State) void {
        if (self.restore_plan) |*plan| plan.deinit();
        if (self.restore_lock) |*lock| lock.release();
        if (self.restore_directory) |*directory| directory.close();
        self.restore_plan = null;
        self.restore_lock = null;
        self.restore_directory = null;
    }

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.clear_restore();
        for (self.entries.items) |*entry| entry.deinit(alloc);
        self.entries.deinit(alloc);
        self.query.deinit(alloc);
        if (self.feedback) |feedback| mem_utils.free(alloc, feedback);
        self.* = .{};
    }

    pub fn append(self: *State, alloc: Allocator, entry: Entry) !void {
        const text = try mem_utils.dupe(alloc, entry.text);
        errdefer mem_utils.free(alloc, text);
        const label = if (entry.label) |value| try mem_utils.dupe(alloc, value) else null;
        errdefer if (label) |value| mem_utils.free(alloc, value);
        var owned = entry;
        owned.text = text;
        owned.label = label;
        const backup = if (entry.backup_id) |id| try mem_utils.dupe(alloc, id) else null;
        errdefer if (backup) |id| mem_utils.free(alloc, id);
        owned.backup_id = backup;
        const journal = if (entry.journal_name) |name| try mem_utils.dupe(alloc, name) else null;
        errdefer if (journal) |name| mem_utils.free(alloc, name);
        owned.journal_name = journal;
        try self.entries.append(alloc, owned);
    }

    /// Snapshot IDs are contiguous and parent IDs precede their children. Move
    /// owned entries into depth-first display order without recursive traversal.
    pub fn order_preorder(self: *State, alloc: Allocator) !void {
        const total = self.entries.items.len;
        if (total == 0) return;
        const first = try alloc.alloc(usize, total + 1);
        defer mem_utils.free(alloc, first);
        const next = try alloc.alloc(usize, total + 1);
        defer mem_utils.free(alloc, next);
        @memset(first, 0);
        @memset(next, 0);
        var index = total;
        while (index > 0) {
            const entry = self.entries.items[index - 1];
            const parent = entry.parent_id orelse 0;
            if (entry.id != index or parent >= index) return error.InvalidSessionTree;
            next[index] = first[@intCast(parent)];
            first[@intCast(parent)] = index;
            index -= 1;
        }
        var ordered: std.ArrayList(Entry) = .empty;
        errdefer ordered.deinit(alloc);
        try ordered.ensureTotalCapacity(alloc, total);
        var current = first[0];
        while (current != 0) {
            ordered.appendAssumeCapacity(self.entries.items[current - 1]);
            if (first[current] != 0) {
                current = first[current];
                continue;
            }
            while (current != 0 and next[current] == 0) current = @intCast(self.entries.items[current - 1].parent_id orelse 0);
            if (current != 0) current = next[current];
        }
        self.entries.deinit(alloc);
        self.entries = ordered;
    }

    pub fn fold(self: *State, collapsed: bool) void {
        if (self.phase != .browse or self.mode != .tree) return;
        const id = (self.selected_entry() orelse return).id;
        for (self.entries.items) |*entry| if (entry.id == id) {
            entry.collapsed = collapsed;
            break;
        };
        var hidden_depth: ?usize = null;
        for (self.entries.items) |*entry| {
            if (hidden_depth) |depth| if (entry.depth <= depth) {
                hidden_depth = null;
            };
            entry.hidden = hidden_depth != null;
            if (!entry.hidden and entry.collapsed) hidden_depth = entry.depth;
        }
        self.selected = @min(self.selected, self.count() -| 1);
    }

    pub fn set_feedback(self: *State, alloc: Allocator, text: []const u8) !void {
        const owned = try mem_utils.dupe(alloc, text);
        if (self.feedback) |previous| mem_utils.free(alloc, previous);
        self.feedback = owned;
    }

    pub fn set_query(self: *State, alloc: Allocator, query: []const u8) !void {
        if (std.mem.eql(u8, self.query.items, query)) return;
        try self.query.ensureTotalCapacity(alloc, query.len);
        self.query.clearRetainingCapacity();
        self.query.appendSliceAssumeCapacity(query);
        self.selected = 0;
        self.window_start = 0;
    }

    fn matches(self: *const State, entry: Entry) bool {
        if (entry.hidden and self.query.items.len == 0) return false;
        if (self.mode == .fork and entry.kind != .user) return false;
        switch (self.filter) {
            .conversation => if (entry.kind == .tool or entry.kind == .checkpoint) return false,
            .users => if (entry.kind != .user) return false,
            .labeled => if (entry.label == null) return false,
            .all => {},
        }
        return self.query.items.len == 0 or
            std.ascii.indexOfIgnoreCase(entry.text, self.query.items) != null or
            (if (entry.label) |label| std.ascii.indexOfIgnoreCase(label, self.query.items) != null else false);
    }

    pub fn count(self: *const State) usize {
        var result: usize = 0;
        for (self.entries.items) |entry| if (self.matches(entry)) {
            result += 1;
        };
        return result;
    }

    pub fn entry_at(self: *const State, index: usize) ?*const Entry {
        var remaining = index;
        for (self.entries.items) |*entry| {
            if (!self.matches(entry.*)) continue;
            if (remaining == 0) return entry;
            remaining -= 1;
        }
        return null;
    }

    pub fn selected_entry(self: *const State) ?*const Entry {
        return self.entry_at(self.selected);
    }

    pub fn target(self: *const State) ?*const Entry {
        const id = self.target_id orelse return null;
        for (self.entries.items) |*entry| if (entry.id == id) return entry;
        return null;
    }

    pub fn select_id(self: *State, id: u64) bool {
        self.filter = .all;
        self.query.clearRetainingCapacity();
        var index: usize = 0;
        for (self.entries.items) |entry| {
            if (!self.matches(entry)) continue;
            if (entry.id == id) {
                self.selected = index;
                return true;
            }
            index += 1;
        }
        return false;
    }

    pub fn move(self: *State, delta: i32, visible_items: u16) void {
        if (self.phase == .confirm_restore or self.phase == .attest_writers) return;
        if (self.phase == .choose_restore) {
            if (self.target()) |entry| self.restore_choice = delta > 0 and entry.checkpoint_available;
            return;
        }
        const total = self.count();
        if (total == 0) return;
        const next = @as(i64, @intCast(self.selected)) + delta;
        self.selected = @intCast(std.math.clamp(next, 0, @as(i64, @intCast(total - 1))));
        self.window_start = list_window.updateEdgeStart(self.window_start, total, self.selected, @max(visible_items, 1));
    }

    pub fn cycle_filter(self: *State) void {
        if (self.phase != .browse or self.mode != .tree) return;
        self.filter = switch (self.filter) {
            .conversation => .users,
            .users => .labeled,
            .labeled => .all,
            .all => .conversation,
        };
        self.selected = 0;
        self.window_start = 0;
    }

    /// Selection in browse mode never restores files. A second choice and an
    /// exact typed confirmation are both required before restore_files is true.
    pub fn submit(self: *State, confirmation: []const u8) ?Selection {
        if (!self.active) return null;
        switch (self.phase) {
            .browse => {
                const entry = self.selected_entry() orelse return null;
                if (!entry.navigable) return null;
                self.target_id = entry.id;
                if (self.mode == .fork) return .{ .id = entry.id, .mode = .fork, .restore_files = false };
                if (self.mode == .recover) {
                    self.phase = .attest_writers;
                    return null;
                }
                self.phase = .choose_restore;
                self.restore_choice = false;
                return null;
            },
            .choose_restore => {
                const entry = self.target() orelse return null;
                if (self.restore_choice) {
                    if (!entry.checkpoint_available) return null;
                    self.phase = .attest_writers;
                    return null;
                }
                return .{ .id = entry.id, .mode = .tree, .restore_files = false };
            },
            .attest_writers => {
                if (!std.mem.eql(u8, confirmation, "STOPPED")) return null;
                self.external_writers_stopped = true;
                self.phase = .confirm_restore;
                return null;
            },
            .confirm_restore => {
                if (!self.external_writers_stopped or !std.mem.eql(u8, confirmation, "RESTORE")) return null;
                const entry = self.target() orelse return null;
                if (!entry.checkpoint_available) return null;
                return .{ .id = entry.id, .mode = self.mode, .restore_files = true };
            },
        }
    }

    /// Escape backs out of destructive intent before it closes the browser.
    pub fn cancel(self: *State) void {
        self.clear_restore();
        self.external_writers_stopped = false;
        if (self.phase != .browse) {
            self.phase = .browse;
            self.target_id = null;
            self.restore_choice = false;
        } else self.active = false;
    }
};

pub const Command = union(enum) {
    browse,
    select: u64,
    label: struct { id: u64, text: []const u8 },
    unlabel: u64,
    recover: ?[]const u8,
};

pub fn parse_command(mode: Mode, raw: []const u8) !Command {
    const text = std.mem.trim(u8, raw, " \t");
    if (text.len == 0) return .browse;
    var words = std.mem.tokenizeAny(u8, text, " \t");
    const first = words.next().?;
    if (mode == .tree and std.mem.eql(u8, first, "recover")) {
        const id = words.next();
        if (words.next() != null) return error.InvalidNavigationCommand;
        if (id) |value| {
            if (value.len != 64) return error.InvalidNavigationCommand;
            for (value) |byte| if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return error.InvalidNavigationCommand;
        }
        return .{ .recover = id };
    }
    if (mode == .tree and std.mem.eql(u8, first, "label")) {
        const id = try parse_id(words.next() orelse return error.InvalidNavigationCommand);
        const label = std.mem.trim(u8, words.rest(), " \t");
        if (label.len == 0 or label.len > 256 or !std.unicode.utf8ValidateSlice(label)) return error.InvalidNavigationCommand;
        for (label) |byte| if (byte < 32 or byte == 127) return error.InvalidNavigationCommand;
        return .{ .label = .{ .id = id, .text = label } };
    }
    if (mode == .tree and std.mem.eql(u8, first, "unlabel")) {
        const id = try parse_id(words.next() orelse return error.InvalidNavigationCommand);
        if (words.next() != null) return error.InvalidNavigationCommand;
        return .{ .unlabel = id };
    }
    const id = try parse_id(first);
    if (words.next() != null) return error.InvalidNavigationCommand;
    return .{ .select = id };
}

fn parse_id(text: []const u8) !u64 {
    if (text.len == 0) return error.InvalidNavigationCommand;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidNavigationCommand;
    const id = std.fmt.parseInt(u64, text, 10) catch return error.InvalidNavigationCommand;
    if (id == 0) return error.InvalidNavigationCommand;
    return id;
}

test "session navigation restore requires selection choice and typed confirmation" {
    const alloc = std.testing.allocator;
    for ([_]EntryKind{ .user, .completed }) |kind| {
        var state: State = .{ .active = true };
        defer state.deinit(alloc);
        try state.append(alloc, .{ .id = 1, .kind = kind, .text = "restorable boundary", .checkpoint_available = true });
        try std.testing.expectEqual(@as(usize, 1), state.count());
        try std.testing.expect(state.submit("RESTORE") == null);
        try std.testing.expectEqual(Phase.choose_restore, state.phase);
        state.move(1, 10);
        try std.testing.expect(state.restore_choice);
        try std.testing.expect(state.submit("RESTORE") == null);
        try std.testing.expectEqual(Phase.attest_writers, state.phase);
        try std.testing.expect(state.restore_plan == null);
        try std.testing.expect(!state.external_writers_stopped);
        try std.testing.expect(state.submit("RESTORE") == null);
        try std.testing.expectEqual(Phase.attest_writers, state.phase);
        try std.testing.expect(state.submit("STOPPED") == null);
        try std.testing.expect(state.external_writers_stopped);
        try std.testing.expectEqual(Phase.confirm_restore, state.phase);
        try std.testing.expect(state.submit("restore") == null);
        try std.testing.expect(state.submit("") == null);
        try std.testing.expect(state.submit("RESTORE").?.restore_files);
        state.cancel();
        try std.testing.expectEqual(Phase.browse, state.phase);
        try std.testing.expect(state.target_id == null);
        try std.testing.expect(!state.restore_choice);
        try std.testing.expect(!state.external_writers_stopped);
    }
}

test "session navigation preview and conversation selection do not restore files" {
    const alloc = std.testing.allocator;
    var state: State = .{ .active = true };
    defer state.deinit(alloc);
    try state.append(alloc, .{ .id = 2, .kind = .assistant, .text = "answer" });
    try std.testing.expect(state.submit("") == null);
    state.move(1, 10);
    try std.testing.expect(!state.restore_choice);
    const selected = state.submit("").?;
    try std.testing.expectEqual(@as(u64, 2), selected.id);
    try std.testing.expect(!selected.restore_files);
}

test "session tree navigation preorder folding and search preserve siblings" {
    const alloc = std.testing.allocator;
    var state: State = .{ .active = true };
    defer state.deinit(alloc);
    try state.append(alloc, .{ .id = 1, .kind = .user, .text = "root" });
    try state.append(alloc, .{ .id = 2, .parent_id = 1, .depth = 1, .kind = .assistant, .text = "left" });
    try state.append(alloc, .{ .id = 3, .parent_id = 1, .depth = 1, .kind = .assistant, .text = "right" });
    try state.append(alloc, .{ .id = 4, .parent_id = 2, .depth = 2, .kind = .user, .text = "left child" });
    try state.order_preorder(alloc);
    for ([_]u64{ 1, 2, 4, 3 }, 0..) |id, index| try std.testing.expectEqual(id, state.entries.items[index].id);
    state.selected = 1;
    state.fold(true);
    try std.testing.expectEqual(@as(usize, 3), state.count());
    try std.testing.expectEqual(@as(u64, 3), state.entry_at(2).?.id);
    try state.set_query(alloc, "left child");
    try std.testing.expectEqual(@as(u64, 4), state.entry_at(0).?.id);
    try state.set_query(alloc, "");
    state.selected = 1;
    state.fold(false);
    try std.testing.expectEqual(@as(usize, 4), state.count());
}

test "session navigation recovery uses attestation then confirmation and never selects a conversation" {
    const alloc = std.testing.allocator;
    const backup = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    try std.testing.expect((try parse_command(.tree, "recover")).recover == null);
    try std.testing.expectEqualStrings(backup, (try parse_command(.tree, "recover " ++ backup)).recover.?);
    try std.testing.expectError(error.InvalidNavigationCommand, parse_command(.tree, "recover ../backup"));
    try std.testing.expectError(error.InvalidNavigationCommand, parse_command(.fork, "recover"));
    var state: State = .{ .active = true, .mode = .recover };
    defer state.deinit(alloc);
    try state.append(alloc, .{ .id = 1, .kind = .backup, .text = "pending backup", .backup_id = backup, .journal_name = "journal", .checkpoint_available = true });
    try std.testing.expect(state.submit("RESTORE") == null);
    try std.testing.expectEqual(Phase.attest_writers, state.phase);
    try std.testing.expect(state.submit("RESTORE") == null);
    try std.testing.expect(state.submit("STOPPED") == null);
    const selection = state.submit("RESTORE").?;
    try std.testing.expectEqual(Mode.recover, selection.mode);
    try std.testing.expect(selection.restore_files);
}

test "session navigation command parsing rejects ambiguous or destructive payloads" {
    try std.testing.expectEqual(Command.browse, try parse_command(.tree, ""));
    try std.testing.expectEqual(@as(u64, 42), (try parse_command(.fork, "42")).select);
    try std.testing.expectEqualStrings("a useful label", (try parse_command(.tree, "label 42 a useful label")).label.text);
    for ([_]struct { mode: Mode, text: []const u8 }{
        .{ .mode = .fork, .text = "label 42 name" },
        .{ .mode = .tree, .text = "42 --restore" },
        .{ .mode = .tree, .text = "0" },
        .{ .mode = .tree, .text = "18446744073709551616" },
        .{ .mode = .tree, .text = "label 1 bad\x1b" },
        .{ .mode = .tree, .text = "label 1 \xff" },
        .{ .mode = .tree, .text = "label 1 " ++ "a" ** 257 },
        .{ .mode = .tree, .text = "unlabel 1 extra" },
    }) |case| try std.testing.expectError(error.InvalidNavigationCommand, parse_command(case.mode, case.text));
    try std.testing.expectEqualStrings("a" ** 256, (try parse_command(.tree, "label 1 " ++ "a" ** 256)).label.text);
}

test "session tree navigation rejects noncontiguous and forward parent identities" {
    const alloc = std.testing.allocator;
    for ([_]Entry{
        .{ .id = 2, .kind = .user, .text = "missing first node" },
        .{ .id = 1, .parent_id = 1, .kind = .user, .text = "self parent" },
        .{ .id = 1, .parent_id = 2, .kind = .user, .text = "forward parent" },
    }) |entry| {
        var state: State = .{ .active = true };
        defer state.deinit(alloc);
        try state.append(alloc, entry);
        try std.testing.expectError(error.InvalidSessionTree, state.order_preorder(alloc));
        try std.testing.expectEqual(entry.id, state.entries.items[0].id);
    }
}
