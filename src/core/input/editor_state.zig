const std = @import("std");

const Allocator = std.mem.Allocator;
const max_retained_input_capacity: usize = 64 * 1024;

pub const InsertResult = enum {
    inserted,
    inactive,
    limit_exceeded,
};

pub const ByteResult = enum {
    consumed,
    ignored,
    limit_exceeded,
};

pub const SelectionRange = struct {
    start: usize,
    end: usize,
};

const SelectionEdge = enum {
    start,
    end,
};

/// Owns the composer text allocation and its layout-independent edit state.
/// Call `deinit` with the allocator used by fallible edit methods.
pub const State = struct {
    input: std.ArrayList(u8) = .empty,
    input_alloc: ?Allocator = null,
    cursor: usize = 0,
    selection_anchor: ?usize = null,

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.input.deinit(alloc);
        self.* = .{};
    }

    pub fn setText(self: *State, alloc: Allocator, text: []const u8) Allocator.Error!void {
        if (self.input.capacity > max_retained_input_capacity and text.len <= max_retained_input_capacity) {
            self.input.clearAndFree(alloc);
            self.input_alloc = null;
        } else {
            self.input.clearRetainingCapacity();
        }
        self.cursor = 0;
        self.selection_anchor = null;
        try self.input.appendSlice(alloc, text);
        if (self.input.capacity > 0) self.input_alloc = alloc;
        self.cursor = self.input.items.len;
    }

    pub fn clearRetainingCapacity(self: *State) void {
        if (self.input.capacity > max_retained_input_capacity) {
            if (self.input_alloc) |alloc| {
                self.input.clearAndFree(alloc);
                self.input_alloc = null;
            } else {
                self.input.clearRetainingCapacity();
            }
        } else {
            self.input.clearRetainingCapacity();
        }
        self.cursor = 0;
        self.selection_anchor = null;
    }

    /// Exchanges owned text storage with `other` and resets transient edit state.
    pub fn swapInput(self: *State, other: *std.ArrayList(u8)) void {
        std.mem.swap(std.ArrayList(u8), &self.input, other);
        self.cursor = self.input.items.len;
        self.selection_anchor = null;
    }

    pub fn beginSelection(self: *State, raw_offset: usize) bool {
        const offset = @min(raw_offset, self.input.items.len);
        const changed = self.selection_anchor != offset or self.cursor != offset;
        self.selection_anchor = offset;
        self.cursor = offset;
        return changed;
    }

    pub fn extendSelection(self: *State, raw_offset: usize) bool {
        if (self.selection_anchor == null) return false;
        const offset = @min(raw_offset, self.input.items.len);
        if (self.cursor == offset) return false;
        self.cursor = offset;
        return true;
    }

    pub fn clearSelection(self: *State) bool {
        if (self.selection_anchor == null) return false;
        self.selection_anchor = null;
        return true;
    }

    pub fn selectionRange(self: *const State) ?SelectionRange {
        const anchor = self.selection_anchor orelse return null;
        if (anchor == self.cursor) return null;
        return .{
            .start = @min(anchor, self.cursor),
            .end = @max(anchor, self.cursor),
        };
    }

    pub fn selectedText(self: *const State) ?[]const u8 {
        const selection = self.selectionRange() orelse return null;
        return self.input.items[selection.start..selection.end];
    }

    pub fn discardSelection(self: *State) ?usize {
        const dropped_bytes = if (self.selectionRange()) |selection|
            selection.end - selection.start
        else
            null;
        self.selection_anchor = null;
        return dropped_bytes;
    }

    pub fn collapseSelection(self: *State, edge: SelectionEdge) bool {
        const selection = self.selectionRange() orelse {
            self.selection_anchor = null;
            return false;
        };
        self.cursor = switch (edge) {
            .start => selection.start,
            .end => selection.end,
        };
        self.selection_anchor = null;
        return true;
    }

    pub fn setCursor(self: *State, raw_offset: usize) bool {
        const offset = @min(raw_offset, self.input.items.len);
        const changed = self.cursor != offset or self.selection_anchor != null;
        self.cursor = offset;
        self.selection_anchor = null;
        return changed;
    }

    pub fn moveCursorTo(self: *State, raw_offset: usize, extend_selection: bool) bool {
        if (!extend_selection) return self.setCursor(raw_offset);
        const offset = @min(raw_offset, self.input.items.len);
        if (self.selection_anchor == null) self.selection_anchor = self.cursor;
        if (self.cursor == offset) return false;
        self.cursor = offset;
        return true;
    }

    pub fn selectAll(self: *State) bool {
        if (self.input.items.len == 0) return self.clearSelection();
        const changed = self.selection_anchor != 0 or self.cursor != self.input.items.len;
        self.selection_anchor = 0;
        self.cursor = self.input.items.len;
        return changed;
    }

    pub fn insertSliceAssumeCapacity(self: *State, bytes: []const u8) void {
        if (bytes.len == 0) return;
        self.input.insertSliceAssumeCapacity(self.cursor, bytes);
        self.cursor += bytes.len;
        self.selection_anchor = null;
    }

    pub fn insertSlice(self: *State, alloc: Allocator, bytes: []const u8) Allocator.Error!void {
        if (bytes.len == 0) return;
        try self.input.insertSlice(alloc, self.cursor, bytes);
        if (self.input.capacity > 0) self.input_alloc = alloc;
        self.cursor += bytes.len;
        self.selection_anchor = null;
    }

    pub fn deleteTextRange(self: *State, start: usize, end: usize) bool {
        const clamped_start = @min(start, self.input.items.len);
        const clamped_end = @min(@max(end, clamped_start), self.input.items.len);
        if (clamped_start == clamped_end) return false;

        if (self.selection_anchor) |anchor| {
            self.selection_anchor = offsetAfterDelete(anchor, clamped_start, clamped_end);
        }
        return deleteRange(&self.input, &self.cursor, clamped_start, clamped_end);
    }
};

fn offsetAfterDelete(offset: usize, start: usize, end: usize) usize {
    if (offset >= end) return offset - (end - start);
    if (offset > start) return start;
    return offset;
}

pub fn canInsert(current_len: usize, inserted_len: usize, max_len: usize) bool {
    if (current_len > max_len) return false;
    return inserted_len <= max_len - current_len;
}

pub fn canReplace(current_len: usize, replaced_len: usize, inserted_len: usize, max_len: usize) bool {
    std.debug.assert(replaced_len <= current_len);
    return canInsert(current_len - replaced_len, inserted_len, max_len);
}

pub fn deleteRange(
    buffer: *std.ArrayList(u8),
    cursor: *usize,
    start: usize,
    end: usize,
) bool {
    if (start == end) return false;
    const count = end - start;
    std.mem.copyForwards(u8, buffer.items[start..], buffer.items[end..]);
    buffer.items.len -= count;
    if (cursor.* >= end) {
        cursor.* -= count;
    } else if (cursor.* > start) {
        cursor.* = start;
    }
    return true;
}

test "bounded edit admission and range deletion preserve limits and cursor position" {
    try std.testing.expect(canInsert(4095, 1, 4096));
    try std.testing.expect(!canInsert(4095, 2, 4096));
    try std.testing.expect(!canInsert(5000, 0, 4096));
    try std.testing.expect(canReplace(4094, 8, 10, 4096));
    try std.testing.expect(!canReplace(4094, 8, 11, 4096));

    const alloc = std.testing.allocator;
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(alloc);
    try buffer.appendSlice(alloc, "alpha beta");

    var cursor: usize = buffer.items.len;
    try std.testing.expect(deleteRange(&buffer, &cursor, 5, 6));
    try std.testing.expectEqualStrings("alphabeta", buffer.items);
    try std.testing.expectEqual(@as(usize, 9), cursor);

    cursor = 3;
    try std.testing.expect(deleteRange(&buffer, &cursor, 1, 5));
    try std.testing.expectEqualStrings("abeta", buffer.items);
    try std.testing.expectEqual(@as(usize, 1), cursor);
}
