const std = @import("std");
const edit_history = @import("edit_history.zig");
const editor_state = @import("editor_state.zig");
const picker_state = @import("picker_state.zig");
const registered_entities = @import("registered_entities.zig");
const vertical_navigation = @import("vertical_navigation.zig");

const Allocator = std.mem.Allocator;

fn backslashIndexBeforeCursor(input: []const u8, cursor: usize) ?usize {
    if (cursor == 0) return null;
    const index = cursor - 1;
    if (input[index] != '\\') return null;
    return index;
}

/// Borrows the Core state changed by one composer line-continuation edit.
/// The containing input runtime retains ownership of every pointer and allocation.
pub const State = struct {
    edit: *editor_state.State,
    history: *edit_history.State,
    picker: *picker_state.State,
    entities: *registered_entities.State,
    vertical_navigation: *vertical_navigation.State,

    pub fn replaceBackslashBeforeCursorWithNewline(
        self: State,
        alloc: Allocator,
    ) Allocator.Error!bool {
        self.vertical_navigation.reset();
        const index = backslashIndexBeforeCursor(
            self.edit.input.items,
            self.edit.cursor,
        ) orelse return false;

        var prepared = try self.history.prepare(alloc, index, "\\", "\n", self.edit.cursor, self.edit.cursor);
        defer prepared.deinit(alloc);

        self.edit.input.items[index] = '\n';
        self.edit.selection_anchor = null;

        self.picker.clearModelPickerFlow();
        self.entities.discardPendingAutoSeparator();
        self.picker.reconcileInlinePickerAfterEdit(self.edit);
        self.picker.resetActiveCompletionIndex();
        self.picker.resetFilePickerIndex();
        self.history.commit(alloc, &prepared);
        return true;
    }
};

const Fixture = struct {
    edit: editor_state.State = .{},
    history: edit_history.State = .{},
    picker: picker_state.State = .{},
    entities: registered_entities.State = .{},
    vertical_navigation: vertical_navigation.State = .{},

    fn deinit(self: *Fixture, alloc: Allocator) void {
        self.edit.deinit(alloc);
        self.history.deinit(alloc);
        self.picker.deinit(alloc);
        self.entities.deinit(alloc);
    }

    fn state(self: *Fixture) State {
        return .{
            .edit = &self.edit,
            .history = &self.history,
            .picker = &self.picker,
            .entities = &self.entities,
            .vertical_navigation = &self.vertical_navigation,
        };
    }
};

test "line continuation history allocation failure preserves the draft" {
    const alloc = std.testing.allocator;
    var fixture: Fixture = .{};
    defer fixture.deinit(alloc);

    try fixture.edit.setText(alloc, "draft\\");
    var first = try fixture.history.prepare(alloc, 0, "", "draft", 0, 5);
    defer first.deinit(alloc);
    fixture.history.commit(alloc, &first);
    try std.testing.expect(try fixture.history.prepareUndo(alloc));
    fixture.history.commitUndo();

    var failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    try std.testing.expectError(
        error.OutOfMemory,
        fixture.state().replaceBackslashBeforeCursorWithNewline(
            failing.allocator(),
        ),
    );

    try std.testing.expectEqualStrings("draft\\", fixture.edit.input.items);
    try std.testing.expect(fixture.history.peekUndo() == null);
    try std.testing.expect(fixture.history.peekRedo() != null);
}
