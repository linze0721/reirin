//! Keyboard focus, scroll, and fold view state for the live progress panel.
//! The app owns one `State`; input routing drives it and rendering reads it.
//! Node identity is the graph's stable key, so the cursor and folds survive
//! snapshot churn. Everything resets when a new turn's graph arrives.
const std = @import("std");
const progress_graph = @import("../progress/progress_graph.zig");
const panel = @import("../../ui/footer/progress_panel_presentation.zig");
const footer_layout = @import("../../ui/render_engine/footer_layout.zig");
const footer_paint_plan = @import("../../ui/footer/paint_plan.zig");

const Snapshot = progress_graph.Snapshot;
/// Fold toggles kept per turn; further toggles are refused once full.
pub const max_toggles = 64;
const key_capacity = @typeInfo(@FieldType(progress_graph.Node, "key_buf")).array.len;

/// Ctrl+G toggles focus between the composer and the panel.
pub const toggle_byte: u8 = 7;

const Key = struct {
    buf: [key_capacity]u8 = undefined,
    len: u8 = 0,

    fn set(self: *Key, raw: []const u8) void {
        @memcpy(self.buf[0..raw.len], raw);
        self.len = @intCast(raw.len);
    }

    fn slice(self: *const Key) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Panel keys after terminal decoding; `other` is any input the panel does
/// not handle (it releases focus and continues to the composer).
pub const Input = enum {
    toggle,
    up,
    down,
    page_up,
    page_down,
    home,
    end,
    activate,
    escape,
    other,
};

pub const Outcome = enum {
    /// Not the panel's input; route normally.
    ignored,
    /// The panel handled the input.
    consumed,
    /// Focus returned to the composer; route the input normally.
    released,
};

pub const State = struct {
    focused: bool = false,
    turn_id: u64 = 0,
    cursor: u16 = 0,
    scroll: u16 = 0,
    cursor_key: Key = .{},
    toggled: [max_toggles]Key = undefined,
    toggled_len: u8 = 0,
    /// The last observed panel; its changes start the panel's motion.
    tracker: panel.Tracker = .{},

    /// Adopts the current snapshot: resets on a new turn and drops focus once
    /// the panel is gone or has no rows below its root (planning with no
    /// delegation yet). Returns true when the focus state changed.
    pub fn sync(self: *State, snapshot: *const Snapshot) bool {
        const was_focused = self.focused;
        // Empty snapshots carry no turn id; keep state until the next turn shows up.
        if (snapshot.items().len > 0 and snapshot.turn_id != self.turn_id) {
            self.* = .{ .turn_id = snapshot.turn_id };
        }
        if (self.rowTotal(snapshot) == 0) self.focused = false;
        if (self.focused) self.anchorCursor(snapshot);
        return was_focused != self.focused;
    }

    /// Presentation view; `buf` backs the toggled key slices.
    pub fn view(self: *const State, buf: *[max_toggles][]const u8) panel.View {
        for (self.toggled[0..self.toggled_len], 0..) |*key, index| buf[index] = key.slice();
        return .{
            .focus = if (self.focused) .{ .cursor = self.cursor, .scroll = self.scroll } else null,
            .toggled = buf[0..self.toggled_len],
        };
    }

    pub fn route(self: *State, snapshot: *const Snapshot, input: Input, terminal_rows: u16) Outcome {
        _ = self.sync(snapshot);
        if (!self.focused) {
            if (input != .toggle or self.rowTotal(snapshot) == 0) return .ignored;
            self.focused = true;
            self.cursor = self.defaultCursor(snapshot);
        } else {
            const last = self.rowTotal(snapshot) -| 1;
            const page = panel.focusBodyRows(rowBudget(self, snapshot, terminal_rows));
            switch (input) {
                .toggle, .escape => {
                    self.focused = false;
                    return .consumed;
                },
                .other => {
                    self.focused = false;
                    return .released;
                },
                .up => self.cursor -|= 1,
                .down => self.cursor = @min(self.cursor + 1, last),
                .page_up => self.cursor -|= page,
                .page_down => self.cursor = @min(self.cursor +| page, last),
                .home => self.cursor = 0,
                .end => self.cursor = last,
                .activate => self.toggleAtCursor(snapshot),
            }
        }
        self.rememberCursor(snapshot);
        self.follow(snapshot, terminal_rows);
        return .consumed;
    }

    fn rowTotal(self: *const State, snapshot: *const Snapshot) u16 {
        var buf: [max_toggles][]const u8 = undefined;
        return panel.focusRowTotal(snapshot, self.view(&buf).toggled);
    }

    /// Focus lands on the first running row so the live step is in view.
    fn defaultCursor(self: *const State, snapshot: *const Snapshot) u16 {
        var buf: [max_toggles][]const u8 = undefined;
        const toggled = self.view(&buf).toggled;
        var row: u16 = 0;
        while (panel.focusRowNode(snapshot, toggled, row)) |index| : (row += 1) {
            if (snapshot.items()[index].state == .active) return row;
        }
        return 0;
    }

    fn rememberCursor(self: *State, snapshot: *const Snapshot) void {
        var buf: [max_toggles][]const u8 = undefined;
        const index = panel.focusRowNode(snapshot, self.view(&buf).toggled, self.cursor) orelse {
            self.cursor_key.len = 0;
            return;
        };
        self.cursor_key.set(snapshot.items()[index].key());
    }

    /// Keeps the cursor on its node while rows above it appear or fold.
    fn anchorCursor(self: *State, snapshot: *const Snapshot) void {
        var buf: [max_toggles][]const u8 = undefined;
        const toggled = self.view(&buf).toggled;
        if (panel.focusRowOfKey(snapshot, toggled, self.cursor_key.slice())) |row| {
            self.cursor = row;
        } else {
            self.cursor = @min(self.cursor, panel.focusRowTotal(snapshot, toggled) -| 1);
        }
    }

    fn follow(self: *State, snapshot: *const Snapshot, terminal_rows: u16) void {
        const body = panel.focusBodyRows(rowBudget(self, snapshot, terminal_rows));
        self.scroll = panel.followCursor(self.scroll, self.cursor, body, self.rowTotal(snapshot));
    }

    fn toggleAtCursor(self: *State, snapshot: *const Snapshot) void {
        var buf: [max_toggles][]const u8 = undefined;
        const index = panel.focusRowNode(snapshot, self.view(&buf).toggled, self.cursor) orelse return;
        if (!panel.foldable(snapshot, index)) return;
        const key = snapshot.items()[index].key();
        for (self.toggled[0..self.toggled_len], 0..) |*existing, slot| {
            if (!std.mem.eql(u8, existing.slice(), key)) continue;
            self.toggled[slot] = self.toggled[self.toggled_len - 1];
            self.toggled_len -= 1;
            return;
        }
        if (self.toggled_len == self.toggled.len) return;
        self.toggled[self.toggled_len].set(key);
        self.toggled_len += 1;
    }
};

/// Panel height cap: the compact cap, or up to 60% of the terminal while
/// focused, never more than the rows the tree needs and always leaving the
/// composer, its chrome, and the gap row.
pub fn rowBudget(state: *const State, snapshot: *const Snapshot, terminal_rows: u16) u16 {
    const reserve = footer_layout.reservedBaseRows(true, footer_paint_plan.composerTopChromeRows()) +| 2;
    const room = terminal_rows -| reserve;
    if (!state.focused) return @min(panel.rowBudget(terminal_rows), room);
    const needed = state.rowTotal(snapshot) +| 2;
    return @min(@min(panel.focusRowBudget(terminal_rows), needed), room);
}

// ---------------------------------------------------------------- tests

fn testNode(snapshot: *Snapshot, kind: progress_graph.NodeKind, state: progress_graph.NodeState, parent: ?u16, key: []const u8) !void {
    var node: progress_graph.Node = .{ .kind = kind, .state = state, .parent = parent, .depth = 0, .started_ms = 0 };
    if (parent) |p| node.depth = snapshot.items()[p].depth + 1;
    @memcpy(node.label_buf[0..3], "row");
    node.label_len = 3;
    @memcpy(node.key_buf[0..key.len], key);
    node.key_len = @intCast(key.len);
    try snapshot.append(std.testing.allocator, node);
}

/// Caller owns the result and deinits it with `std.testing.allocator`.
fn testSnapshot(delegations: usize) !Snapshot {
    var snapshot: Snapshot = .empty;
    errdefer snapshot.deinit(std.testing.allocator);
    snapshot.generation = 1;
    snapshot.turn_id = 3;
    snapshot.plan_status = .ready;
    try testNode(&snapshot, .turn, .active, null, "");
    try testNode(&snapshot, .intent, .done, 0, "a");
    try testNode(&snapshot, .subagent, .done, 1, "a1");
    try testNode(&snapshot, .subagent, .done, 1, "a2");
    try testNode(&snapshot, .intent, .active, 0, "b");
    var buf: [8]u8 = undefined;
    for (0..delegations) |i| try testNode(&snapshot, .subagent, .done, 4, std.fmt.bufPrint(&buf, "b{d}", .{i}) catch unreachable);
    return snapshot;
}

test "panel focus toggles, navigates, pages, and returns to the composer" {
    var state: State = .{};
    var snapshot = try testSnapshot(20);
    defer snapshot.deinit(std.testing.allocator);
    // Unfocused input is not the panel's.
    try std.testing.expectEqual(Outcome.ignored, state.route(&snapshot, .down, 18));
    try std.testing.expectEqual(Outcome.ignored, state.route(&snapshot, .other, 18));

    try std.testing.expectEqual(Outcome.consumed, state.route(&snapshot, .toggle, 18));
    try std.testing.expect(state.focused);
    // Lands on the running intent (row 1: intent `a` folds its two delegations).
    try std.testing.expectEqual(@as(u16, 1), state.cursor);
    try std.testing.expectEqual(@as(u16, 22), state.rowTotal(&snapshot));
    // 18 rows: min(18*3/5, 22+2, 18-4) = 10 rows, 8 of them tree rows.
    try std.testing.expectEqual(@as(u16, 10), rowBudget(&state, &snapshot, 18));

    _ = state.route(&snapshot, .up, 18);
    _ = state.route(&snapshot, .up, 18);
    try std.testing.expectEqual(@as(u16, 0), state.cursor);
    _ = state.route(&snapshot, .page_down, 18);
    try std.testing.expectEqual(@as(u16, 8), state.cursor);
    try std.testing.expectEqual(@as(u16, 1), state.scroll);
    _ = state.route(&snapshot, .end, 18);
    try std.testing.expectEqual(@as(u16, 21), state.cursor);
    try std.testing.expectEqual(@as(u16, 14), state.scroll);
    _ = state.route(&snapshot, .page_up, 18);
    try std.testing.expectEqual(@as(u16, 13), state.cursor);
    _ = state.route(&snapshot, .home, 18);
    try std.testing.expectEqual(@as(u16, 0), state.scroll);

    // Enter expands the folded intent under the cursor, then folds it again.
    try std.testing.expectEqual(Outcome.consumed, state.route(&snapshot, .activate, 18));
    try std.testing.expectEqual(@as(u16, 24), state.rowTotal(&snapshot));
    _ = state.route(&snapshot, .activate, 18);
    try std.testing.expectEqual(@as(u16, 22), state.rowTotal(&snapshot));

    try std.testing.expectEqual(Outcome.consumed, state.route(&snapshot, .escape, 18));
    try std.testing.expect(!state.focused);
    try std.testing.expectEqual(@as(u16, 6), rowBudget(&state, &snapshot, 18));

    // A typed key while focused releases focus so the composer receives it.
    _ = state.route(&snapshot, .toggle, 18);
    try std.testing.expectEqual(Outcome.released, state.route(&snapshot, .other, 18));
    try std.testing.expect(!state.focused);
    _ = state.route(&snapshot, .toggle, 18);
    try std.testing.expectEqual(Outcome.consumed, state.route(&snapshot, .toggle, 18));
    try std.testing.expect(!state.focused);
}

test "panel focus follows its node, exits when the panel empties, and resets per turn" {
    var state: State = .{};
    var snapshot = try testSnapshot(3);
    defer snapshot.deinit(std.testing.allocator);
    _ = state.route(&snapshot, .toggle, 30);
    _ = state.route(&snapshot, .end, 30);
    try std.testing.expectEqual(@as(u16, 4), state.cursor);
    _ = state.route(&snapshot, .home, 30);
    _ = state.route(&snapshot, .activate, 30);
    try std.testing.expectEqual(@as(u8, 1), state.toggled_len);
    _ = state.route(&snapshot, .down, 30);
    try std.testing.expectEqualStrings("a1", state.cursor_key.slice());

    // Rows inserted above keep the cursor on the same node.
    var grown: Snapshot = .empty;
    defer grown.deinit(std.testing.allocator);
    grown.generation = 2;
    grown.turn_id = 3;
    grown.plan_status = .ready;
    try testNode(&grown, .turn, .active, null, "");
    try testNode(&grown, .intent, .done, 0, "early");
    for (snapshot.items()[1..]) |node| {
        var copy = node;
        copy.parent = if (node.parent.? == 0) 0 else node.parent.? + 1;
        try grown.append(std.testing.allocator, copy);
    }
    try std.testing.expect(!state.sync(&grown));
    try std.testing.expectEqual(@as(u16, 2), state.cursor);

    // The panel disappearing drops focus but keeps this turn's folds.
    var finished: Snapshot = .empty;
    defer finished.deinit(std.testing.allocator);
    try finished.copyFrom(std.testing.allocator, &grown);
    finished.nodes.items[0].state = .done;
    try std.testing.expect(state.sync(&finished));
    try std.testing.expect(!state.focused);
    try std.testing.expectEqual(Outcome.ignored, state.route(&finished, .toggle, 30));

    // A new turn clears folds and cursor.
    var next = try testSnapshot(1);
    defer next.deinit(std.testing.allocator);
    next.turn_id = 4;
    _ = state.sync(&next);
    try std.testing.expectEqual(@as(u8, 0), state.toggled_len);
    try std.testing.expectEqual(@as(u64, 4), state.turn_id);
}
