const std = @import("std");

pub const Event = enum {
    toggle,
    left,
    right,
};

pub const Depth = enum {
    inline_mode,
    full,

    pub fn transition(self: Depth, event: Event) Depth {
        return switch (event) {
            .toggle => if (self == .inline_mode) .full else .inline_mode,
            .left, .right => if (self.active()) .full else .inline_mode,
        };
    }

    pub fn active(self: Depth) bool {
        return self != .inline_mode;
    }
};

const ScrollDirection = enum {
    up,
    down,
};

pub const ItemRow = struct {
    entry_id: u32,
    row: u32,
    /// Durable background turn the row's entry describes; lets the viewer
    /// scroll to a selected background turn without parsing row bytes.
    background_turn_id: ?u64 = null,
};

pub const Snapshot = struct {
    depth: Depth,
    scroll_rows: u32,
    follow_tail: bool,
    anchor_entry_id: ?u32,
    anchor_pending: bool,
    bookmark_entry_id: ?u32,
    bookmark_intra_row: u32,
    bookmark_pending: bool,
    projection_cols: ?u16,
};

const OffsetSelection = struct {
    state: State,
    offset: u32,
};

pub const State = struct {
    depth: Depth = .inline_mode,
    scroll_rows: u32 = 0,
    follow_tail: bool = true,
    anchor_entry_id: ?u32 = null,
    anchor_pending: bool = false,
    bookmark_entry_id: ?u32 = null,
    bookmark_intra_row: u32 = 0,
    bookmark_pending: bool = false,
    projection_cols: ?u16 = null,

    pub fn with_depth(self: State, requested: Depth) State {
        if (self.depth == requested) return self;

        var next = self;
        next = switch (requested) {
            .inline_mode => next.closed(),
            .full => next.open_full(),
        };
        return next;
    }

    pub fn closed(self: State) State {
        var next = self.reset_viewport().clear_anchor();
        next.depth = .inline_mode;
        return next;
    }

    pub fn clear_anchor(self: State) State {
        var next = self;
        next.anchor_entry_id = null;
        next.anchor_pending = false;
        next.bookmark_entry_id = null;
        next.bookmark_intra_row = 0;
        next.bookmark_pending = false;
        next.projection_cols = null;
        return next;
    }

    pub fn capture_anchor(self: State, entry_id: ?u32) State {
        var next = self;
        next.anchor_entry_id = entry_id;
        next.anchor_pending = entry_id != null;
        return next;
    }

    pub fn retarget_anchor(self: State, entry_id: u32) State {
        var next = self;
        next.anchor_entry_id = entry_id;
        return next;
    }

    pub fn select_page_boundary(self: State, entry_id: u32) State {
        var next = self;
        next.scroll_rows = 0;
        next.follow_tail = false;
        next.anchor_pending = false;
        next.bookmark_entry_id = entry_id;
        next.bookmark_intra_row = 0;
        next.bookmark_pending = true;
        return next;
    }

    /// Follows the tail, where trailing summary rows are listed.
    pub fn select_tail(self: State) State {
        var next = self.reset_viewport();
        next.anchor_pending = false;
        next.bookmark_entry_id = null;
        next.bookmark_intra_row = 0;
        next.bookmark_pending = false;
        return next;
    }

    pub fn prepare_projection(self: State, cols: u16) State {
        var next = self;
        if (next.projection_cols) |previous_cols| {
            if (previous_cols != cols) next = next.queue_bookmark();
        }
        next.projection_cols = cols;
        return next;
    }

    pub fn defer_full_open(self: State) State {
        var next = self;
        next.bookmark_pending = !next.follow_tail;
        next.bookmark_entry_id = null;
        next.bookmark_intra_row = 0;
        next.depth = .inline_mode;
        return next;
    }

    pub fn scroll(self: State, direction: ScrollDirection, rows: u32) State {
        var next = self;
        next.follow_tail = false;
        next.bookmark_pending = false;
        // The next selection takes this offset as is, then bookmarks it again.
        next.bookmark_entry_id = null;
        next.bookmark_intra_row = 0;
        switch (direction) {
            .up => next.scroll_rows -|= rows,
            .down => next.scroll_rows +|= rows,
        }
        return next;
    }

    pub fn select_visual_offset(
        self: State,
        total_rows: u32,
        visible_rows: u16,
        item_rows: []const ItemRow,
    ) OffsetSelection {
        var next = self;
        const max_offset = total_rows -| visible_rows;
        const anchor_rows = resolve_bookmark_row(item_rows, next.anchor_entry_id);
        const offset = if (next.bookmark_pending) blk: {
            next.bookmark_pending = false;
            next.follow_tail = false;
            const item_row = resolve_bookmark_row(
                item_rows,
                next.bookmark_entry_id,
            ) orelse break :blk @min(next.scroll_rows, max_offset);
            const item_end = next_bookmark_item_row(item_rows, item_row) orelse
                total_rows;
            const max_intra_row = item_end -| item_row -| 1;
            break :blk @min(
                item_row +| @min(next.bookmark_intra_row, max_intra_row),
                max_offset,
            );
        } else if (next.anchor_pending and anchor_rows != null) blk: {
            next.anchor_pending = false;
            next.follow_tail = false;
            break :blk @min(anchor_rows.?, max_offset);
        } else if (next.follow_tail)
            max_offset
        else if (resolve_bookmark_row(item_rows, next.bookmark_entry_id)) |item_row| blk: {
            // Keep the bookmarked entry even if its streamed content shrinks.
            const item_end = next_bookmark_item_row(item_rows, item_row) orelse total_rows;
            const max_intra_row = item_end -| item_row -| 1;
            break :blk @min(item_row +| @min(next.bookmark_intra_row, max_intra_row), max_offset);
        } else @min(next.scroll_rows, max_offset);

        next.scroll_rows = offset;
        next.follow_tail = offset == max_offset;
        next = next.refresh_bookmark(item_rows, offset);
        return .{ .state = next, .offset = offset };
    }

    pub fn snapshot(self: State) Snapshot {
        return .{
            .depth = self.depth,
            .scroll_rows = self.scroll_rows,
            .follow_tail = self.follow_tail,
            .anchor_entry_id = self.anchor_entry_id,
            .anchor_pending = self.anchor_pending,
            .bookmark_entry_id = self.bookmark_entry_id,
            .bookmark_intra_row = self.bookmark_intra_row,
            .bookmark_pending = self.bookmark_pending,
            .projection_cols = self.projection_cols,
        };
    }

    pub fn from_snapshot(saved: Snapshot) State {
        return .{
            .depth = saved.depth,
            .scroll_rows = saved.scroll_rows,
            .follow_tail = saved.follow_tail,
            .anchor_entry_id = saved.anchor_entry_id,
            .anchor_pending = saved.anchor_pending,
            .bookmark_entry_id = saved.bookmark_entry_id,
            .bookmark_intra_row = saved.bookmark_intra_row,
            .bookmark_pending = saved.bookmark_pending,
            .projection_cols = saved.projection_cols,
        };
    }

    fn open_full(self: State) State {
        var next = if (self.bookmark_pending) self else self.reset_viewport();
        next.depth = .full;
        // The identity remains available for retention retargeting, but a
        // normal open starts at the tail instead of consuming the old anchor.
        next.anchor_pending = false;
        return next;
    }

    fn reset_viewport(self: State) State {
        var next = self;
        next.scroll_rows = 0;
        next.follow_tail = true;
        return next;
    }

    fn queue_bookmark(self: State) State {
        var next = self;
        next.bookmark_pending = !next.follow_tail and next.bookmark_entry_id != null;
        return next;
    }

    fn refresh_bookmark(
        self: State,
        item_rows: []const ItemRow,
        offset: u32,
    ) State {
        var selected: ?ItemRow = null;
        for (item_rows) |item| {
            if (item.row > offset) break;
            // Synthetic full-detail records share the never-issued id 0 and
            // are not addressable restore anchors.
            if (item.entry_id == 0) continue;
            selected = item;
        }
        var next = self;
        next.bookmark_entry_id = if (selected) |item| item.entry_id else null;
        next.bookmark_intra_row = if (selected) |item| offset -| item.row else 0;
        return next;
    }
};

fn resolve_bookmark_row(item_rows: []const ItemRow, entry_id: ?u32) ?u32 {
    const target = entry_id orelse return null;
    if (target == 0) return null;
    var preceding: ?ItemRow = null;
    var following: ?ItemRow = null;
    for (item_rows) |item| {
        if (item.entry_id == 0) continue;
        if (item.entry_id == target) return item.row;
        if (item.entry_id < target) {
            if (preceding == null or item.entry_id > preceding.?.entry_id) {
                preceding = item;
            }
        } else if (following == null or item.entry_id < following.?.entry_id) {
            following = item;
        }
    }
    return if (preceding) |item|
        item.row
    else if (following) |item|
        item.row
    else
        null;
}

fn next_bookmark_item_row(item_rows: []const ItemRow, current_row: u32) ?u32 {
    for (item_rows) |item| {
        // Synthetic full-detail rows are not another addressable entry.
        if (item.entry_id == 0) continue;
        if (item.row > current_row) return item.row;
    }
    return null;
}

test "transcript presentation deferred full open retains its exact offset" {
    const deferred = (State{
        .depth = .full,
        .scroll_rows = 47,
        .follow_tail = false,
        .bookmark_entry_id = 2,
        .bookmark_intra_row = 7,
    }).defer_full_open();
    try std.testing.expectEqual(Depth.inline_mode, deferred.depth);
    try std.testing.expect(deferred.bookmark_pending);
    try std.testing.expectEqual(@as(?u32, null), deferred.bookmark_entry_id);

    const reopened = deferred.with_depth(.full).select_visual_offset(
        100,
        10,
        &.{},
    );
    try std.testing.expectEqual(@as(u32, 47), reopened.offset);
    try std.testing.expect(!reopened.state.follow_tail);
}

test "transcript presentation clamps bookmarks inside their entry and selects the retained neighbor" {
    const item_rows = [_]ItemRow{
        .{ .entry_id = 10, .row = 1 },
        .{ .entry_id = 30, .row = 8 },
    };
    const clamped = (State{
        .scroll_rows = 4,
        .follow_tail = false,
        .bookmark_entry_id = 10,
        .bookmark_intra_row = 99,
        .bookmark_pending = true,
    }).select_visual_offset(14, 4, &item_rows);
    try std.testing.expectEqual(@as(u32, 7), clamped.offset);

    // A live bookmark stays inside its entry when that entry's rows shrink.
    const shrunk_rows = [_]ItemRow{
        .{ .entry_id = 10, .row = 0 },
        .{ .entry_id = 20, .row = 3 },
        .{ .entry_id = 30, .row = 20 },
    };
    const shrunk = (State{
        .depth = .full,
        .scroll_rows = 7,
        .follow_tail = false,
        .bookmark_entry_id = 10,
        .bookmark_intra_row = 7,
    }).select_visual_offset(40, 10, &shrunk_rows);
    try std.testing.expectEqual(@as(u32, 2), shrunk.offset);
    try std.testing.expectEqual(@as(?u32, 10), shrunk.state.bookmark_entry_id);
    try std.testing.expectEqual(@as(u32, 2), shrunk.state.bookmark_intra_row);
    try std.testing.expect(!shrunk.state.follow_tail);

    const neighbor = (State{
        .scroll_rows = 4,
        .follow_tail = false,
        .bookmark_entry_id = 20,
        .bookmark_pending = true,
    }).select_visual_offset(14, 4, &item_rows);
    try std.testing.expectEqual(@as(u32, 1), neighbor.offset);
    try std.testing.expectEqual(@as(?u32, 10), neighbor.state.bookmark_entry_id);

    const following = (State{
        .scroll_rows = 4,
        .follow_tail = false,
        .bookmark_entry_id = 5,
        .bookmark_intra_row = 1,
        .bookmark_pending = true,
    }).select_visual_offset(14, 4, &item_rows);
    try std.testing.expectEqual(@as(u32, 2), following.offset);
    try std.testing.expectEqual(@as(?u32, 10), following.state.bookmark_entry_id);
}

test "transcript presentation keeps a scrolled reader on its text when rows land above" {
    const before = [_]ItemRow{
        .{ .entry_id = 10, .row = 0 },
        .{ .entry_id = 30, .row = 20 },
    };
    const scrolled = (State{ .depth = .full }).scroll(.down, 25);
    const reading = scrolled.select_visual_offset(100, 10, &before);
    try std.testing.expectEqual(@as(u32, 25), reading.offset);
    try std.testing.expectEqual(@as(?u32, 30), reading.state.bookmark_entry_id);
    try std.testing.expectEqual(@as(u32, 5), reading.state.bookmark_intra_row);

    // A 5-row entry is inserted above the reader; its text moves 5 rows down.
    const after = [_]ItemRow{
        .{ .entry_id = 10, .row = 0 },
        .{ .entry_id = 20, .row = 15 },
        .{ .entry_id = 30, .row = 25 },
    };
    const settled = reading.state.select_visual_offset(105, 10, &after);
    try std.testing.expectEqual(@as(u32, 30), settled.offset);
    try std.testing.expect(!settled.state.follow_tail);

    // An explicit scroll still moves by exactly the requested rows.
    const moved = settled.state.scroll(.up, 3).select_visual_offset(105, 10, &after);
    try std.testing.expectEqual(@as(u32, 27), moved.offset);
}

test "transcript presentation never bookmarks synthetic id-0 full-detail records" {
    // Capturing a bookmark skips synthetic rows and finds the next real entry.
    const item_rows = [_]ItemRow{
        .{ .entry_id = 0, .row = 1 },
        .{ .entry_id = 0, .row = 4 },
        .{ .entry_id = 10, .row = 8 },
    };
    const selected = (State{}).select_visual_offset(14, 4, &item_rows);
    try std.testing.expectEqual(@as(?u32, 10), selected.state.bookmark_entry_id);

    const records_only = [_]ItemRow{.{ .entry_id = 0, .row = 1 }};
    const degenerate = (State{}).select_visual_offset(8, 4, &records_only);
    try std.testing.expectEqual(@as(?u32, null), degenerate.state.bookmark_entry_id);

    // Offsets before the first addressable entry survive repaints unchanged.
    const leading_rows = [_]ItemRow{
        .{ .entry_id = 0, .row = 1 },
        .{ .entry_id = 0, .row = 9 },
        .{ .entry_id = 10, .row = 120 },
    };
    const moved = (State{ .depth = .full }).scroll(.down, 29).select_visual_offset(300, 28, &leading_rows);
    try std.testing.expectEqual(@as(u32, 29), moved.offset);
    try std.testing.expectEqual(@as(?u32, null), moved.state.bookmark_entry_id);
    const repainted = moved.state.select_visual_offset(300, 28, &leading_rows);
    try std.testing.expectEqual(moved.offset, repainted.offset);
    try std.testing.expectEqual(@as(?u32, null), repainted.state.bookmark_entry_id);

    // A pending bookmark on a vanished entry falls back to a real neighbor, never a synthetic row.
    const neighbor_rows = [_]ItemRow{
        .{ .entry_id = 0, .row = 1 },
        .{ .entry_id = 10, .row = 8 },
        .{ .entry_id = 30, .row = 40 },
    };
    const restored = (State{
        .depth = .full,
        .follow_tail = false,
        .bookmark_entry_id = 5,
        .bookmark_pending = true,
    }).select_visual_offset(100, 10, &neighbor_rows);
    try std.testing.expectEqual(@as(u32, 8), restored.offset);
    try std.testing.expectEqual(@as(?u32, 10), restored.state.bookmark_entry_id);
}

test "transcript presentation scrolls through synthetic detail rows without snapping back" {
    const item_rows = [_]ItemRow{
        .{ .entry_id = 1, .row = 0 },
        .{ .entry_id = 0, .row = 1 },
        .{ .entry_id = 0, .row = 9 },
        .{ .entry_id = 0, .row = 17 },
        .{ .entry_id = 10, .row = 120 },
    };
    var state = State{
        .depth = .full,
        .scroll_rows = 1,
        .follow_tail = false,
        .projection_cols = 80,
    };
    for (1..5) |page| {
        const expected: u32 = 1 + @as(u32, @intCast(page)) * 28;
        const moved = state.scroll(.down, 28).select_visual_offset(300, 28, &item_rows);
        try std.testing.expectEqual(expected, moved.offset);
        const repainted = moved.state.select_visual_offset(300, 28, &item_rows);
        try std.testing.expectEqual(expected, repainted.offset);
        try std.testing.expectEqual(@as(?u32, 1), repainted.state.bookmark_entry_id);
        const reflowed = repainted.state.prepare_projection(@intCast(80 + page)).select_visual_offset(300, 28, &item_rows);
        try std.testing.expectEqual(expected, reflowed.offset);
        state = reflowed.state;
    }
    const reached = state.scroll(.down, 28).select_visual_offset(300, 28, &item_rows);
    try std.testing.expectEqual(@as(u32, 141), reached.offset);
    try std.testing.expectEqual(@as(?u32, 10), reached.state.bookmark_entry_id);
}
