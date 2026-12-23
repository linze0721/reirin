const std = @import("std");
const editor_state = @import("editor_state.zig");
const input_limit_rejection = @import("input_limit_rejection.zig");
const kill_ring = @import("kill_ring.zig");
const paste_blocks = @import("pasted_blocks.zig");
const picker_state = @import("picker_state.zig");
const registered_entities = @import("registered_entities.zig");
const vertical_navigation = @import("vertical_navigation.zig");
const image_attachments = @import("../images/image_attachments.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const entity_spans = @import("../shared/entity_spans.zig");
const types = @import("../shared/types.zig");
const mem_utils = @import("../shared/mem_utils.zig");

const Allocator = std.mem.Allocator;

pub const NavigationResult = union(enum) {
    unchanged,
    limit_exceeded: usize,
    moved: usize,
};

const EntryView = struct {
    text: []const u8,
    pasted_blocks: []const paste_blocks.PastedBlock,
    images: []const types.ImageAttachment,
    image_tokens: []const entity_spans.ImageTokenSpan,
    skill_tokens: []const registered_entities.SkillTokenSpan,
    detached_skills: []const registered_entities.SkillSelection = &.{},
};

const ActiveComposer = kill_ring.ActiveComposer;

const NavigationTarget = union(enum) {
    unchanged,
    entry: usize,
    draft,
};

fn navigationTarget(position: ?u64, first_sequence: u64, entry_count: usize, delta: i32) NavigationTarget {
    if (position) |current| {
        // A recalled entry can be retired while its composer is stashed. Its
        // logical position remains before the first surviving (or new) entry.
        if (current < first_sequence) {
            if (delta < 0) return .unchanged;
            return if (entry_count == 0) .draft else .{ .entry = 0 };
        }
        const offset = current - first_sequence;
        const index: usize = @intCast(offset);
        if (delta < 0) {
            return if (index == 0) .unchanged else .{ .entry = index - 1 };
        }
        return if (index + 1 < entry_count) .{ .entry = index + 1 } else .draft;
    }
    if (delta < 0 and entry_count > 0) return .{ .entry = entry_count - 1 };
    return .unchanged;
}

const Snapshot = struct {
    text: std.ArrayList(u8) = .empty,
    pasted_blocks: std.ArrayList(paste_blocks.PastedBlock) = .empty,
    images: std.ArrayList(types.ImageAttachment) = .empty,
    image_tokens: std.ArrayList(entity_spans.ImageTokenSpan) = .empty,
    skill_tokens: std.ArrayList(registered_entities.SkillTokenSpan) = .empty,
    detached_skills: std.ArrayList(registered_entities.SkillSelection) = .empty,
    owns_image_snapshots: bool = false,

    fn view(self: *const Snapshot) EntryView {
        return .{
            .text = self.text.items,
            .pasted_blocks = self.pasted_blocks.items,
            .images = self.images.items,
            .image_tokens = self.image_tokens.items,
            .skill_tokens = self.skill_tokens.items,
            .detached_skills = self.detached_skills.items,
        };
    }

    fn initCopy(
        alloc: Allocator,
        text: []const u8,
        pasted: []const paste_blocks.PastedBlock,
        images: []const types.ImageAttachment,
        image_tokens: []const entity_spans.ImageTokenSpan,
        skill_tokens: []const registered_entities.SkillTokenSpan,
        detached_skills: []const registered_entities.SkillSelection,
    ) !Snapshot {
        var snapshot: Snapshot = .{};
        errdefer snapshot.deinit(alloc);

        try snapshot.text.appendSlice(alloc, text);
        try snapshot.pasted_blocks.ensureTotalCapacity(alloc, pasted.len);
        for (pasted) |block| {
            snapshot.pasted_blocks.appendAssumeCapacity(.{
                .id = block.id,
                .text = try mem_utils.dupe(alloc, block.text),
                .line_count = block.line_count,
                .span = block.span,
            });
        }

        const image_copy = try types.dupeImageAttachmentSlice(alloc, images);
        snapshot.images = std.ArrayList(types.ImageAttachment).fromOwnedSlice(image_copy);
        try snapshot.image_tokens.appendSlice(alloc, image_tokens);

        try snapshot.skill_tokens.ensureTotalCapacity(alloc, skill_tokens.len);
        for (skill_tokens) |token| {
            const name = try mem_utils.dupe(alloc, token.name);
            errdefer mem_utils.free(alloc, name);
            const path = try mem_utils.dupe(alloc, token.path);
            snapshot.skill_tokens.appendAssumeCapacity(.{
                .raw_start = token.raw_start,
                .raw_end = token.raw_end,
                .name = name,
                .path = path,
                .display_source = token.display_source,
                .owns_trailing_separator = token.owns_trailing_separator,
                .path_selected = token.path_selected,
                .selection_order = token.selection_order,
            });
        }
        try snapshot.detached_skills.ensureTotalCapacity(alloc, detached_skills.len);
        for (detached_skills) |selection| snapshot.detached_skills.appendAssumeCapacity(try selection.dupe(alloc));
        return snapshot;
    }

    fn deinit(self: *Snapshot, alloc: Allocator) void {
        self.text.deinit(alloc);
        paste_blocks.deinitBlocks(alloc, &self.pasted_blocks);
        for (self.images.items) |image| {
            if (self.owns_image_snapshots) {
                image_attachments.discardImageAttachment(alloc, image);
            } else {
                types.freeImageAttachment(alloc, image);
            }
        }
        self.images.deinit(alloc);
        self.image_tokens.deinit(alloc);
        for (self.skill_tokens.items) |token| {
            mem_utils.free(alloc, token.name);
            mem_utils.free(alloc, token.path);
        }
        self.skill_tokens.deinit(alloc);
        for (self.detached_skills.items) |selection| selection.deinit(alloc);
        self.detached_skills.deinit(alloc);
        self.* = .{};
    }

    fn eql(a: *const Snapshot, b: *const Snapshot) bool {
        if (!std.mem.eql(u8, a.text.items, b.text.items) or
            a.pasted_blocks.items.len != b.pasted_blocks.items.len or
            a.images.items.len != b.images.items.len or
            a.image_tokens.items.len != b.image_tokens.items.len or
            a.skill_tokens.items.len != b.skill_tokens.items.len or
            a.detached_skills.items.len != b.detached_skills.items.len)
        {
            return false;
        }
        for (a.pasted_blocks.items, b.pasted_blocks.items) |left, right| {
            if (left.id != right.id or
                left.line_count != right.line_count or
                !std.meta.eql(left.span, right.span) or
                !std.mem.eql(u8, left.text, right.text))
            {
                return false;
            }
        }
        for (a.images.items, b.images.items) |left, right| {
            if (left.id != right.id or
                !std.mem.eql(u8, left.path, right.path) or
                !std.mem.eql(u8, left.media_type, right.media_type) or
                !mem_utils.optionalEql(left.snapshot_path, right.snapshot_path) or
                !mem_utils.optionalEql(left.snapshot_sha256, right.snapshot_sha256))
            {
                return false;
            }
        }
        for (a.image_tokens.items, b.image_tokens.items) |left, right| {
            if (left.id != right.id or !std.meta.eql(left.span, right.span)) {
                return false;
            }
        }
        for (a.skill_tokens.items, b.skill_tokens.items) |left, right| {
            if (left.raw_start != right.raw_start or
                left.raw_end != right.raw_end or
                !std.mem.eql(u8, left.name, right.name) or
                !std.mem.eql(u8, left.path, right.path) or
                left.display_source != right.display_source or
                left.path_selected != right.path_selected or
                left.selection_order != right.selection_order or
                left.owns_trailing_separator != right.owns_trailing_separator)
            {
                return false;
            }
        }
        for (a.detached_skills.items, b.detached_skills.items) |left, right| {
            if (!std.mem.eql(u8, left.name, right.name) or !mem_utils.optionalEql(left.path, right.path) or left.selection_order != right.selection_order) return false;
        }
        return true;
    }

    fn prepareRecall(
        self: *const Snapshot,
        alloc: Allocator,
        first_image_id: usize,
    ) !Snapshot {
        if (self.images.items.len == 0) {
            return initCopy(
                alloc,
                self.text.items,
                self.pasted_blocks.items,
                &.{},
                self.image_tokens.items,
                self.skill_tokens.items,
                self.detached_skills.items,
            );
        }
        if (self.images.items.len != self.image_tokens.items.len) {
            return error.InvalidPromptHistorySnapshot;
        }
        _ = try std.math.add(usize, first_image_id, self.images.items.len);

        var prepared = Snapshot{ .owns_image_snapshots = true };
        errdefer prepared.deinit(alloc);
        try prepared.detached_skills.ensureTotalCapacity(alloc, self.detached_skills.items.len);
        for (self.detached_skills.items) |selection| prepared.detached_skills.appendAssumeCapacity(try selection.dupe(alloc));

        var source_offset: usize = 0;
        for (self.image_tokens.items, 0..) |token, image_index| {
            if (!token.span.isValid(self.text.items.len) or
                token.span.raw_start < source_offset)
            {
                return error.InvalidPromptHistorySnapshot;
            }
            const match = image_attachments.matchImagePlaceholder(
                self.text.items,
                token.span.raw_start,
            ) orelse return error.InvalidPromptHistorySnapshot;
            if (match.id != token.id or
                token.span.raw_start + match.length != token.span.raw_end)
            {
                return error.InvalidPromptHistorySnapshot;
            }
            const attachment = image_attachments.findById(
                self.images.items,
                token.id,
            ) orelse return error.InvalidPromptHistorySnapshot;

            try prepared.text.appendSlice(
                alloc,
                self.text.items[source_offset..token.span.raw_start],
            );
            const target_start = prepared.text.items.len;
            const target_id = try std.math.add(usize, first_image_id, image_index);
            var placeholder_buf: [64]u8 = undefined;
            const placeholder = try image_attachments.formatImagePlaceholder(
                &placeholder_buf,
                target_id,
            );
            try prepared.text.appendSlice(alloc, placeholder);
            try prepared.image_tokens.append(alloc, .{
                .id = target_id,
                .span = .{
                    .raw_start = target_start,
                    .raw_end = target_start + placeholder.len,
                },
            });
            const cloned = try image_attachments.cloneVerifiedImageAttachment(
                alloc,
                attachment,
                target_id,
            );
            var cloned_owned = true;
            errdefer if (cloned_owned) {
                image_attachments.discardImageAttachment(alloc, cloned);
            };
            try prepared.images.append(alloc, cloned);
            cloned_owned = false;
            source_offset = token.span.raw_end;
        }
        try prepared.text.appendSlice(alloc, self.text.items[source_offset..]);

        try prepared.pasted_blocks.ensureTotalCapacity(
            alloc,
            self.pasted_blocks.items.len,
        );
        for (self.pasted_blocks.items) |block| {
            const raw_start = image_attachments.projectOffsetThroughPlaceholderRewrite(
                self.image_tokens.items,
                prepared.image_tokens.items,
                self.text.items.len,
                block.span.raw_start,
            ) orelse return error.InvalidPromptHistorySnapshot;
            const raw_end = image_attachments.projectOffsetThroughPlaceholderRewrite(
                self.image_tokens.items,
                prepared.image_tokens.items,
                self.text.items.len,
                block.span.raw_end,
            ) orelse return error.InvalidPromptHistorySnapshot;
            prepared.pasted_blocks.appendAssumeCapacity(.{
                .id = block.id,
                .text = try mem_utils.dupe(alloc, block.text),
                .line_count = block.line_count,
                .span = .{ .raw_start = raw_start, .raw_end = raw_end },
            });
        }

        try prepared.skill_tokens.ensureTotalCapacity(
            alloc,
            self.skill_tokens.items.len,
        );
        for (self.skill_tokens.items) |token| {
            const raw_start = image_attachments.projectOffsetThroughPlaceholderRewrite(
                self.image_tokens.items,
                prepared.image_tokens.items,
                self.text.items.len,
                token.raw_start,
            ) orelse return error.InvalidPromptHistorySnapshot;
            const raw_end = image_attachments.projectOffsetThroughPlaceholderRewrite(
                self.image_tokens.items,
                prepared.image_tokens.items,
                self.text.items.len,
                token.raw_end,
            ) orelse return error.InvalidPromptHistorySnapshot;
            const name = try mem_utils.dupe(alloc, token.name);
            errdefer mem_utils.free(alloc, name);
            const path = try mem_utils.dupe(alloc, token.path);
            prepared.skill_tokens.appendAssumeCapacity(.{
                .raw_start = raw_start,
                .raw_end = raw_end,
                .name = name,
                .path = path,
                .display_source = token.display_source,
                .owns_trailing_separator = token.owns_trailing_separator,
                .path_selected = token.path_selected,
                .selection_order = token.selection_order,
            });
        }
        return prepared;
    }
};

pub const State = struct {
    entries: std.ArrayList(Snapshot) = .empty,
    draft: ?Snapshot = null,
    // Entries have contiguous lifetime sequence numbers, including across
    // pruning and replacement. Navigation owns only an ordinal, never a view
    // into an entry that can be freed while the composer is stashed.
    first_sequence: u64 = 0,
    position: ?u64 = null,

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.clear(alloc);
        self.entries.deinit(alloc);
    }

    pub fn count(self: *const State) usize {
        return self.entries.items.len;
    }

    /// Null only outside a recall episode. An evicted recalled entry reports
    /// zero (the oldest boundary), but navigation still remembers that it is
    /// before that entry rather than on it, even when no entries remain.
    pub fn activeIndex(self: *const State) ?usize {
        const position = self.position orelse return null;
        if (position < self.first_sequence) return 0;
        return @intCast(position - self.first_sequence);
    }

    pub fn draftText(self: *const State) ?[]const u8 {
        return (self.draftView() orelse return null).text;
    }

    pub fn entryText(self: *const State, entry_index: usize) ?[]const u8 {
        return (self.viewEntry(entry_index) orelse return null).text;
    }

    pub fn viewEntry(self: *const State, entry_index: usize) ?EntryView {
        if (entry_index >= self.entries.items.len) return null;
        return self.entries.items[entry_index].view();
    }

    pub fn draftView(self: *const State) ?EntryView {
        const draft = self.draft orelse return null;
        return draft.view();
    }

    pub fn record(
        self: *State,
        alloc: Allocator,
        max_entries: usize,
        text: []const u8,
        pasted: []const paste_blocks.PastedBlock,
        images: []const types.ImageAttachment,
        image_tokens: []const entity_spans.ImageTokenSpan,
        skill_tokens: []const registered_entities.SkillTokenSpan,
        detached_skills: []const registered_entities.SkillSelection,
    ) !void {
        var entry = try Snapshot.initCopy(
            alloc,
            text,
            pasted,
            images,
            image_tokens,
            skill_tokens,
            detached_skills,
        );
        errdefer entry.deinit(alloc);
        if (self.entries.items.len > 0 and
            self.entries.items[self.entries.items.len - 1].eql(&entry))
        {
            entry.deinit(alloc);
            return;
        }

        try self.entries.append(alloc, entry);
        entry = .{};
        while (self.entries.items.len > max_entries) {
            var oldest = self.entries.orderedRemove(0);
            oldest.deinit(alloc);
            self.first_sequence += 1;
        }
    }

    /// Transfers ownership of the latest entry's image snapshot files when it
    /// describes the same accepted image set. Metadata remains independently
    /// owned by the history entry.
    pub fn claimLatestImageSnapshots(
        self: *State,
        expected: []const types.ImageAttachment,
    ) bool {
        if (expected.len == 0 or self.entries.items.len == 0) return false;
        const latest = &self.entries.items[self.entries.items.len - 1];
        if (latest.images.items.len != expected.len) return false;
        for (latest.images.items, expected) |recorded, pending| {
            if (recorded.id != pending.id or
                !std.mem.eql(u8, recorded.path, pending.path) or
                !std.mem.eql(u8, recorded.media_type, pending.media_type) or
                !mem_utils.optionalEql(recorded.snapshot_path, pending.snapshot_path) or
                !mem_utils.optionalEql(recorded.snapshot_sha256, pending.snapshot_sha256))
            {
                return false;
            }
        }
        latest.owns_image_snapshots = true;
        return true;
    }

    pub fn installTextEntries(
        self: *State,
        alloc: Allocator,
        entries: []const []const u8,
    ) !void {
        var installed: std.ArrayList(Snapshot) = .empty;
        errdefer {
            for (installed.items) |*entry| entry.deinit(alloc);
            installed.deinit(alloc);
        }
        try installed.ensureTotalCapacity(alloc, entries.len);
        for (entries) |entry| {
            installed.appendAssumeCapacity(try Snapshot.initCopy(
                alloc,
                entry,
                &.{},
                &.{},
                &.{},
                &.{},
                &.{},
            ));
        }

        self.clear(alloc);
        self.entries.deinit(alloc);
        self.entries = installed;
    }

    pub fn resetNavigation(self: *State, alloc: Allocator) void {
        self.position = null;
        if (self.draft) |*draft| {
            draft.deinit(alloc);
            self.draft = null;
        }
    }

    /// Owned history-navigation position moved out of the history, leaving no
    /// navigation in progress. Entries stay with the history; their pruning or
    /// replacement cannot change the recalled entry's logical position.
    pub const NavigationSnapshot = struct {
        draft: ?Snapshot = null,
        position: ?u64 = null,

        pub fn deinit(self: *NavigationSnapshot, alloc: Allocator) void {
            if (self.draft) |*draft| draft.deinit(alloc);
            self.* = .{};
        }
    };

    pub fn takeNavigation(self: *State) NavigationSnapshot {
        const nav: NavigationSnapshot = .{ .draft = self.draft, .position = self.position };
        self.draft = null;
        self.position = null;
        return nav;
    }

    /// Restores navigation to this history, dropping any state accumulated
    /// since. A retired recall remains before newer entries; with none left,
    /// the next Down returns to the original scratch draft.
    pub fn restoreNavigation(self: *State, alloc: Allocator, nav: *NavigationSnapshot) void {
        self.resetNavigation(alloc);
        self.draft = nav.draft;
        self.position = nav.position;
        nav.* = .{};
    }

    pub fn clear(self: *State, alloc: Allocator) void {
        for (self.entries.items) |*entry| entry.deinit(alloc);
        self.first_sequence += @intCast(self.entries.items.len);
        self.entries.clearRetainingCapacity();
        self.resetNavigation(alloc);
    }

    pub fn navigate(
        self: *State,
        alloc: Allocator,
        delta: i32,
        active: ActiveComposer,
        first_image_id: usize,
        max_len: usize,
    ) !NavigationResult {
        const target = navigationTarget(self.position, self.first_sequence, self.entries.items.len, delta);
        if (target == .unchanged) return .unchanged;

        const entering_history = self.position == null;
        const restoring_draft = target == .draft;
        var prepared = switch (target) {
            .unchanged => unreachable,
            .entry => |entry_index| try self.entries.items[entry_index].prepareRecall(
                alloc,
                first_image_id,
            ),
            .draft => blk: {
                const draft = self.draft.?;
                break :blk try Snapshot.initCopy(
                    alloc,
                    draft.text.items,
                    draft.pasted_blocks.items,
                    draft.images.items,
                    draft.image_tokens.items,
                    draft.skill_tokens.items,
                    draft.detached_skills.items,
                );
            },
        };
        defer prepared.deinit(alloc);

        const expanded_len = paste_blocks.expandedLen(
            prepared.text.items,
            prepared.pasted_blocks.items,
        ) orelse std.math.maxInt(usize);
        if (expanded_len > max_len) {
            return .{ .limit_exceeded = expanded_len };
        }
        if (prepared.images.items.len > 0 and active.images == null) {
            return error.MissingImageAttachmentOwner;
        }
        if (entering_history and active.entities.image_tokens.items.len > 0 and active.images == null) {
            return error.MissingImageAttachmentOwner;
        }
        const recalled_image_count = if (restoring_draft)
            0
        else
            prepared.images.items.len;
        const next_paste_id = try active.entities.nextPasteIdAfter(
            prepared.pasted_blocks.items,
        );

        var captured_draft: ?Snapshot = null;
        errdefer if (captured_draft) |*draft| draft.deinit(alloc);
        if (entering_history) {
            const draft_images = if (active.images) |images| images.items else &.{};
            captured_draft = try Snapshot.initCopy(
                alloc,
                active.edit.input.items,
                active.entities.pasted_blocks.items,
                draft_images,
                active.entities.image_tokens.items,
                active.entities.skill_tokens.items,
                active.entities.detached_skills.items,
            );
        }

        replaceActiveComposer(alloc, active, &prepared);
        if (restoring_draft) {
            active.picker.resetInlinePickerEpisode();
        } else {
            active.picker.resetInlinePickerForHistoryRecall(active.edit);
        }
        if (active.images) |images| {
            if (entering_history) {
                for (images.items) |image| types.freeImageAttachment(alloc, image);
                captured_draft.?.owns_image_snapshots = true;
            } else {
                for (images.items) |image| {
                    image_attachments.discardImageAttachment(alloc, image);
                }
            }
            images.deinit(alloc);
            images.* = prepared.images;
            prepared.images = .empty;
            prepared.owns_image_snapshots = false;
        }
        active.entities.next_paste_id = next_paste_id;

        if (entering_history) {
            self.draft = captured_draft.?;
            captured_draft = null;
        }
        if (restoring_draft) {
            self.position = null;
            self.draft.?.owns_image_snapshots = false;
            self.draft.?.deinit(alloc);
            self.draft = null;
            return .{ .moved = 0 };
        }
        self.position = self.first_sequence + @as(u64, @intCast(switch (target) {
            .entry => |entry_index| entry_index,
            .unchanged, .draft => unreachable,
        }));
        return .{ .moved = recalled_image_count };
    }
};

fn replaceActiveComposer(
    alloc: Allocator,
    active: ActiveComposer,
    prepared: *Snapshot,
) void {
    active.vertical_navigation.reset();
    if (active.edit.discardSelection()) |dropped_bytes| {
        telemetry.log(
            .debug,
            "input",
            .{},
            "selection dropped bytes={d} reason=prompt_history_recall",
            .{dropped_bytes},
        );
    }
    active.picker.clearModelPickerFlow();
    active.picker.clearProviderPickerFlow();

    var previous_text: std.ArrayList(u8) = .empty;
    active.edit.swapInput(&previous_text);
    active.edit.swapInput(&prepared.text);
    active.entities.replace(
        alloc,
        &prepared.pasted_blocks,
        &prepared.image_tokens,
        &prepared.skill_tokens,
        &prepared.detached_skills,
    );
    previous_text.deinit(alloc);

    active.picker.resetFilePickerIndex();
    active.input_limit_rejection.* = input_limit_rejection.clear();
}

const Fixture = struct {
    edit: editor_state.State = .{},
    entities: registered_entities.State = .{},
    picker: picker_state.State = .{},
    vertical: vertical_navigation.State = .{},
    rejection: input_limit_rejection.State = .{},

    fn deinit(self: *Fixture, alloc: Allocator) void {
        self.edit.deinit(alloc);
        self.entities.deinit(alloc);
        self.picker.deinit(alloc);
    }

    fn active(self: *Fixture) ActiveComposer {
        return .{
            .edit = &self.edit,
            .entities = &self.entities,
            .picker = &self.picker,
            .vertical_navigation = &self.vertical,
            .input_limit_rejection = &self.rejection,
            .images = null,
        };
    }
};

test "navigation snapshot rebases retained and retired recall across history changes" {
    const alloc = std.testing.allocator;
    const Case = struct {
        initial: []const []const u8,
        up_count: usize,
        cap: usize,
        records: []const []const u8 = &.{},
        clear: bool = false,
        replacement: ?[]const []const u8 = null,
        older: ?[]const u8 = null,
        newer: []const []const u8,
    };
    const cases = [_]Case{
        .{ .initial = &.{ "A", "B" }, .up_count = 2, .cap = 2, .records = &.{"annotation"}, .newer = &.{ "B", "annotation" } },
        .{ .initial = &.{ "A", "B" }, .up_count = 1, .cap = 2, .records = &.{"annotation"}, .newer = &.{"annotation"} },
        .{ .initial = &.{ "A", "B", "C" }, .up_count = 2, .cap = 3, .records = &.{"D"}, .newer = &.{ "C", "D" } },
        .{ .initial = &.{ "A", "B", "C", "D" }, .up_count = 2, .cap = 4, .records = &.{"E"}, .older = "B", .newer = &.{ "D", "E" } },
        .{ .initial = &.{ "A", "B", "C" }, .up_count = 2, .cap = 4, .records = &.{"D"}, .older = "A", .newer = &.{ "C", "D" } },
        .{ .initial = &.{ "A", "B" }, .up_count = 2, .cap = 3, .records = &.{"annotation"}, .newer = &.{ "B", "annotation" } },
        .{ .initial = &.{ "A", "B" }, .up_count = 2, .cap = 2, .records = &.{ "B", "B" }, .newer = &.{"B"} },
        .{ .initial = &.{ "A", "B" }, .up_count = 2, .cap = 2, .records = &.{"A"}, .newer = &.{ "B", "A" } },
        .{ .initial = &.{ "A", "B" }, .up_count = 2, .cap = 2, .records = &.{ "C", "D", "E" }, .newer = &.{ "D", "E" } },
        .{ .initial = &.{ "A", "B" }, .up_count = 2, .cap = 0, .records = &.{"annotation"}, .newer = &.{} },
        .{ .initial = &.{ "A", "B" }, .up_count = 2, .cap = 2, .clear = true, .newer = &.{} },
        .{ .initial = &.{ "A", "B" }, .up_count = 2, .cap = 2, .replacement = &.{}, .newer = &.{} },
        .{ .initial = &.{ "A", "B" }, .up_count = 1, .cap = 2, .replacement = &.{ "A", "B" }, .newer = &.{ "A", "B" } },
        .{ .initial = &.{ "A", "B" }, .up_count = 2, .cap = 2, .records = &.{ "C", "D" }, .replacement = &.{ "X", "Y" }, .newer = &.{ "X", "Y" } },
    };
    for (cases) |case| {
        var state: State = .{};
        defer state.deinit(alloc);
        try state.installTextEntries(alloc, case.initial);
        var fixture: Fixture = .{};
        defer fixture.deinit(alloc);
        try fixture.edit.setText(alloc, "/he");
        const active = fixture.active();
        for (0..case.up_count) |_| {
            _ = try state.navigate(alloc, -1, active, 1, 4096);
        }
        const recalled = case.initial[case.initial.len - case.up_count];
        try std.testing.expectEqualStrings(recalled, fixture.edit.input.items);
        const draft_ptr = state.draftText().?.ptr;
        var nav = state.takeNavigation();
        defer nav.deinit(alloc);
        for (case.records) |text| {
            try state.record(alloc, case.cap, text, &.{}, &.{}, &.{}, &.{}, &.{});
        }
        if (case.clear) state.clear(alloc);
        if (case.replacement) |entries| try state.installTextEntries(alloc, entries);
        state.restoreNavigation(alloc, &nav);

        try std.testing.expect(state.activeIndex() != null);
        try std.testing.expectEqual(draft_ptr, state.draftText().?.ptr);
        if (case.older) |text| {
            try std.testing.expectEqual(NavigationResult{ .moved = 0 }, try state.navigate(alloc, -1, active, 1, 4096));
            try std.testing.expectEqualStrings(text, fixture.edit.input.items);
            _ = try state.navigate(alloc, 1, active, 1, 4096);
        } else {
            try std.testing.expectEqual(NavigationResult.unchanged, try state.navigate(alloc, -1, active, 1, 4096));
        }
        try std.testing.expectEqualStrings(recalled, fixture.edit.input.items);
        for (case.newer) |text| {
            try std.testing.expectEqual(NavigationResult{ .moved = 0 }, try state.navigate(alloc, 1, active, 1, 4096));
            try std.testing.expectEqualStrings(text, fixture.edit.input.items);
            // Plain recalled text has no picker trigger. Slash-command recall
            // is suppressed until edit; scratch-draft restoration clears it.
            try std.testing.expectEqual(std.mem.startsWith(u8, text, "/"), fixture.picker.isInlinePickerSuppressed(.slash));
        }
        try std.testing.expectEqual(NavigationResult{ .moved = 0 }, try state.navigate(alloc, 1, active, 1, 4096));
        try std.testing.expectEqualStrings("/he", fixture.edit.input.items);
        try std.testing.expect(state.activeIndex() == null);
        try std.testing.expect(state.draftText() == null);
        try std.testing.expect(!fixture.picker.isInlinePickerSuppressed(.slash));
    }
}

test "navigation snapshot without a recall does not create a history episode" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    var nav = state.takeNavigation();
    defer nav.deinit(alloc);
    try state.record(alloc, 2, "new entry", &.{}, &.{}, &.{}, &.{}, &.{});
    state.restoreNavigation(alloc, &nav);
    var fixture: Fixture = .{};
    defer fixture.deinit(alloc);
    try fixture.edit.setText(alloc, "draft");
    const active = fixture.active();
    try std.testing.expectEqual(NavigationResult.unchanged, try state.navigate(alloc, 1, active, 1, 4096));
    _ = try state.navigate(alloc, -1, active, 1, 4096);
    try std.testing.expectEqualStrings("new entry", fixture.edit.input.items);
    _ = try state.navigate(alloc, 1, active, 1, 4096);
    try std.testing.expectEqualStrings("draft", fixture.edit.input.items);
}

test "record pruning preserves the live history episode and draft" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    try state.installTextEntries(alloc, &.{ "A", "B" });
    var fixture: Fixture = .{};
    defer fixture.deinit(alloc);
    try fixture.edit.setText(alloc, "draft");
    const active = fixture.active();
    _ = try state.navigate(alloc, -1, active, 1, 4096);
    _ = try state.navigate(alloc, -1, active, 1, 4096);
    try state.record(alloc, 2, "annotation", &.{}, &.{}, &.{}, &.{}, &.{});
    _ = try state.navigate(alloc, 1, active, 1, 4096);
    try std.testing.expectEqualStrings("B", fixture.edit.input.items);
    try state.record(alloc, 0, "prune all", &.{}, &.{}, &.{}, &.{}, &.{});
    _ = try state.navigate(alloc, 1, active, 1, 4096);
    try std.testing.expectEqualStrings("draft", fixture.edit.input.items);
    try std.testing.expect(state.activeIndex() == null);
}

test "oversized recall leaves active composer and history position unchanged" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    try state.installTextEntries(alloc, &.{"oversized"});
    var fixture: Fixture = .{};
    defer fixture.deinit(alloc);
    try fixture.edit.setText(alloc, "draft");
    fixture.vertical.preferred_column = 2;

    try std.testing.expectEqual(
        NavigationResult{ .limit_exceeded = "oversized".len },
        try state.navigate(alloc, -1, fixture.active(), 1, 4),
    );
    try std.testing.expectEqualStrings("draft", fixture.edit.input.items);
    try std.testing.expectEqual(@as(?usize, null), state.activeIndex());
    try std.testing.expect(state.draftText() == null);
    try std.testing.expectEqual(@as(?usize, 2), fixture.vertical.preferredColumn());
}

test "prompt history cloning preserves mixed skill selection order and authority" {
    const alloc = std.testing.allocator;
    var snapshot = try Snapshot.initCopy(alloc, "$review ", &.{}, &.{}, &.{}, &.{.{
        .raw_start = 0,
        .raw_end = 7,
        .name = "review",
        .path = "/workspace/review/SKILL.md",
        .path_selected = true,
        .selection_order = 1,
    }}, &.{.{ .name = "detached", .selection_order = 0 }});
    defer snapshot.deinit(alloc);
    var recalled = try snapshot.prepareRecall(alloc, 1);
    defer recalled.deinit(alloc);
    try std.testing.expect(recalled.eql(&snapshot));
    try std.testing.expect(recalled.skill_tokens.items[0].path_selected);
    try std.testing.expectEqual(@as(?usize, 1), recalled.skill_tokens.items[0].selection_order);
    try std.testing.expectEqual(@as(?usize, 0), recalled.detached_skills.items[0].selection_order);
    try std.testing.expectEqualStrings("detached", recalled.detached_skills.items[0].name);
}
