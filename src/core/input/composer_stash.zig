const std = @import("std");
const composer_history = @import("composer_history.zig");
const edit_history = @import("edit_history.zig");
const kill_ring = @import("kill_ring.zig");
const editor_state = @import("editor_state.zig");
const registered_entities = @import("registered_entities.zig");
const vertical_navigation = @import("vertical_navigation.zig");

const Allocator = std.mem.Allocator;

/// Composer state set aside while a picker or annotation flow borrows it.
/// `capture` moves the state out of the live composer, leaving it empty;
/// `restore` moves the buffers back verbatim, tearing down the borrowing flow's
/// state and restoring navigation against the canonical history's lineage.
/// Neither performs I/O, so the round trip cannot lose the draft to a partial
/// failure even if the borrowing flow records and prunes prompt history.
pub const State = struct {
    edit: editor_state.State = .{},
    entities: registered_entities.State = .{},
    edit_history: edit_history.State = .{},
    vertical_navigation: vertical_navigation.State = .{},
    history_nav: composer_history.State.NavigationSnapshot = .{},

    /// Non-owning view of the live composer state the stash moves in and out.
    /// Callers retain ownership of every referenced state value.
    pub const ComposerView = struct {
        edit: *editor_state.State,
        entities: *registered_entities.State,
        edit_history: *edit_history.State,
        vertical_navigation: *vertical_navigation.State,
        composer_history: *composer_history.State,
    };

    pub fn capture(view: ComposerView) State {
        const stash: State = .{
            .edit = view.edit.*,
            .entities = view.entities.*,
            .edit_history = view.edit_history.*,
            .vertical_navigation = view.vertical_navigation.*,
            .history_nav = view.composer_history.takeNavigation(),
        };
        view.edit.* = .{};
        view.entities.* = .{};
        view.edit_history.* = .{};
        view.vertical_navigation.* = .{};
        return stash;
    }

    /// Consumes the stash: the flow-era composer state is torn down and the
    /// stashed state moves back in, leaving the stash empty. History navigation
    /// retains the recalled entry's position even if that entry was pruned.
    pub fn restore(self: *State, alloc: Allocator, view: ComposerView) void {
        view.edit.deinit(alloc);
        view.entities.deinit(alloc);
        view.edit_history.deinit(alloc);
        view.edit.* = self.edit;
        view.entities.* = self.entities;
        view.edit_history.* = self.edit_history;
        view.vertical_navigation.* = self.vertical_navigation;
        view.composer_history.restoreNavigation(alloc, &self.history_nav);
        self.* = .{};
    }

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.edit.deinit(alloc);
        self.entities.deinit(alloc);
        self.edit_history.deinit(alloc);
        self.history_nav.deinit(alloc);
        self.* = .{};
    }
};

test "composer stash restores an evicted recall before its surviving successor" {
    const alloc = std.testing.allocator;
    var edit: editor_state.State = .{};
    defer edit.deinit(alloc);
    var entities: registered_entities.State = .{};
    defer entities.deinit(alloc);
    var history: edit_history.State = .{};
    defer history.deinit(alloc);
    var vertical: vertical_navigation.State = .{};
    var prompts: composer_history.State = .{};
    defer prompts.deinit(alloc);
    var picker: @import("picker_state.zig").State = .{};
    defer picker.deinit(alloc);
    var limit_rejection: @import("input_limit_rejection.zig").State = .{};
    const view = State.ComposerView{
        .edit = &edit,
        .entities = &entities,
        .edit_history = &history,
        .vertical_navigation = &vertical,
        .composer_history = &prompts,
    };
    const active = kill_ring.ActiveComposer{
        .edit = &edit,
        .entities = &entities,
        .picker = &picker,
        .vertical_navigation = &vertical,
        .input_limit_rejection = &limit_rejection,
        .images = null,
    };
    try prompts.record(alloc, 2, "A", &.{}, &.{}, &.{}, &.{}, &.{});
    try prompts.record(alloc, 2, "B", &.{}, &.{}, &.{}, &.{}, &.{});
    const draft = "[Pasted text #4, 1 line] $review";
    try edit.setText(alloc, draft);
    try entities.pasted_blocks.append(alloc, .{
        .id = 4,
        .text = try alloc.dupe(u8, "saved paste backing"),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = "[Pasted text #4, 1 line]".len },
    });
    try entities.skill_tokens.append(alloc, .{
        .raw_start = draft.len - "$review".len,
        .raw_end = draft.len,
        .name = try alloc.dupe(u8, "review"),
        .path = try alloc.dupe(u8, "/tmp/review/SKILL.md"),
    });
    _ = try prompts.navigate(alloc, -1, active, 1, 4096);
    _ = try prompts.navigate(alloc, -1, active, 1, 4096);
    try std.testing.expectEqualStrings("A", edit.input.items);
    edit.cursor = 1;
    edit.selection_anchor = 0;
    vertical.preferred_column = 3;
    const recalled_ptr = edit.input.items.ptr;
    const draft_ptr = prompts.draftText().?.ptr;
    var stash = State.capture(view);
    defer stash.deinit(alloc);
    try std.testing.expectEqual(recalled_ptr, stash.edit.input.items.ptr);
    try std.testing.expectEqual(draft_ptr, stash.history_nav.draft.?.text.items.ptr);

    // Annotation submission records into the same canonical history while the
    // original recall and its scratch draft remain owned by the stash.
    try edit.setText(alloc, "annotation");
    try prompts.record(alloc, 2, edit.input.items, &.{}, &.{}, &.{}, &.{}, &.{});
    _ = try prompts.navigate(alloc, -1, active, 1, 4096);
    try std.testing.expectEqualStrings("annotation", edit.input.items);
    stash.restore(alloc, view);

    try std.testing.expectEqualStrings("A", edit.input.items);
    try std.testing.expectEqual(recalled_ptr, edit.input.items.ptr);
    try std.testing.expectEqual(draft_ptr, prompts.draftText().?.ptr);
    try std.testing.expectEqual(@as(usize, 1), edit.cursor);
    try std.testing.expectEqual(@as(?usize, 0), edit.selection_anchor);
    try std.testing.expectEqual(@as(?usize, 3), vertical.preferred_column);
    try std.testing.expect(prompts.activeIndex() != null);
    try std.testing.expectEqualStrings("B", prompts.entryText(0).?);
    try std.testing.expectEqualStrings("annotation", prompts.entryText(1).?);
    try std.testing.expectEqual(composer_history.NavigationResult.unchanged, try prompts.navigate(alloc, -1, active, 1, 4096));
    _ = try prompts.navigate(alloc, 1, active, 1, 4096);
    try std.testing.expectEqualStrings("B", edit.input.items);
    _ = try prompts.navigate(alloc, 1, active, 1, 4096);
    try std.testing.expectEqualStrings("annotation", edit.input.items);
    _ = try prompts.navigate(alloc, 1, active, 1, 4096);
    try std.testing.expectEqualStrings(draft, edit.input.items);
    try std.testing.expectEqualStrings("saved paste backing", entities.pasted_blocks.items[0].text);
    try std.testing.expectEqualStrings("/tmp/review/SKILL.md", entities.skill_tokens.items[0].path);
    try std.testing.expect(prompts.activeIndex() == null);
    try std.testing.expect(prompts.draftText() == null);
}
