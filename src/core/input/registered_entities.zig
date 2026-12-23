const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const display_width = @import("../shared/display_width.zig");
const entity_spans = @import("../shared/entity_spans.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const image_attachments = @import("../images/image_attachments.zig");
const paste_blocks = @import("pasted_blocks.zig");
const editor_state = @import("editor_state.zig");
const text_boundaries = @import("text_boundaries.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const SkillTokenSpan = struct {
    raw_start: usize,
    raw_end: usize,
    name: []const u8,
    path: []const u8,
    display_source: ?skill_contract.SkillSource = null,
    owns_trailing_separator: bool = false,
    /// Explicit execution binding from a duplicate-location menu pick. Display
    /// metadata alone never sets this authority marker.
    path_selected: bool = false,
    selection_order: ?usize = null,
};

/// A host-selected skill without an editable text span. These strings are owned
/// by the composer, independently of display token metadata.
pub const SkillSelection = struct {
    name: []const u8,
    path: ?[]const u8 = null,
    selection_order: ?usize = null,

    pub fn dupe(self: SkillSelection, alloc: Allocator) !SkillSelection {
        const name = try alloc.dupe(u8, self.name);
        errdefer alloc.free(name);
        return .{ .name = name, .path = if (self.path) |path| try alloc.dupe(u8, path) else null, .selection_order = self.selection_order };
    }

    pub fn deinit(self: SkillSelection, alloc: Allocator) void {
        alloc.free(self.name);
        if (self.path) |path| alloc.free(path);
    }
};

pub const Kind = enum {
    paste,
    image,
    skill,
};

pub const Entity = struct {
    kind: Kind,
    index: usize,
    id: usize = 0,
    span: entity_spans.Span,
};

const AutoSeparatorOwner = union(enum) {
    file,
    skill: usize,
};

const PendingAutoSeparator = struct {
    raw_offset: usize,
    owner: AutoSeparatorOwner,
};

pub const BindError = error{
    InvalidSkillTokenRange,
    OutOfMemory,
    Overflow,
};

/// Owns pasted block backing text and skill token strings. Image token records
/// are non-owning references to attachments held by the interactive runtime.
pub const State = struct {
    pasted_blocks: std.ArrayList(paste_blocks.PastedBlock) = .empty,
    image_tokens: std.ArrayList(entity_spans.ImageTokenSpan) = .empty,
    skill_tokens: std.ArrayList(SkillTokenSpan) = .empty,
    detached_skills: std.ArrayList(SkillSelection) = .empty,
    pending_auto_separator: ?PendingAutoSeparator = null,
    next_paste_id: usize = 1,

    pub fn deinit(self: *State, alloc: Allocator) void {
        paste_blocks.deinitBlocks(alloc, &self.pasted_blocks);
        self.image_tokens.deinit(alloc);
        self.clearSkillTokens(alloc);
        self.skill_tokens.deinit(alloc);
        self.clearDetachedSkills(alloc);
        self.detached_skills.deinit(alloc);
        self.* = .{};
    }

    pub fn clearImageAndSkillTokens(self: *State, alloc: Allocator) void {
        self.image_tokens.clearRetainingCapacity();
        self.clearSkillTokens(alloc);
        self.clearDetachedSkills(alloc);
    }

    pub fn clearDetachedSkills(self: *State, alloc: Allocator) void {
        for (self.detached_skills.items) |selection| selection.deinit(alloc);
        self.detached_skills.clearRetainingCapacity();
    }

    pub fn appendDetachedSkill(self: *State, alloc: Allocator, selection: SkillSelection) !void {
        for (self.detached_skills.items) |existing| {
            if (std.ascii.eqlIgnoreCase(existing.name, selection.name) and mem_utils.optionalEql(existing.path, selection.path)) return;
        }
        const order = selection.selection_order orelse try self.nextSelectionOrder();
        try self.detached_skills.ensureUnusedCapacity(alloc, 1);
        var owned = try selection.dupe(alloc);
        owned.selection_order = order;
        self.detached_skills.appendAssumeCapacity(owned);
    }

    pub fn promoteDetachedSkill(self: *State, alloc: Allocator, raw_start: usize) void {
        const index = self.skillTokenIndexStartingAt(raw_start) orelse unreachable;
        const token = &self.skill_tokens.items[index];
        var detached_index: usize = 0;
        while (detached_index < self.detached_skills.items.len) {
            const selected = self.detached_skills.items[detached_index];
            if (!std.ascii.eqlIgnoreCase(selected.name, token.name) or
                (if (selected.path) |path| !std.mem.eql(u8, path, token.path) else false))
            {
                detached_index += 1;
                continue;
            }
            if (selected.path != null) token.path_selected = true;
            if (selected.selection_order) |order| token.selection_order = @min(token.selection_order orelse order, order);
            selected.deinit(alloc);
            _ = self.detached_skills.orderedRemove(detached_index);
        }
    }

    pub fn nextSelectionOrder(self: *const State) error{Overflow}!usize {
        var next: usize = 0;
        for (self.skill_tokens.items) |token| {
            if (token.selection_order) |order| next = @max(next, try std.math.add(usize, order, 1));
        }
        for (self.detached_skills.items) |selection| {
            if (selection.selection_order) |order| next = @max(next, try std.math.add(usize, order, 1));
        }
        return next;
    }

    pub fn prependSelectionOrder(self: *State, count: usize) error{Overflow}!void {
        _ = try std.math.add(usize, try self.nextSelectionOrder(), count);
        for (self.skill_tokens.items) |*token| {
            if (token.selection_order) |*order| order.* += count;
        }
        for (self.detached_skills.items) |*selection| {
            if (selection.selection_order) |*order| order.* += count;
        }
    }

    pub fn resetForSession(self: *State, alloc: Allocator) void {
        self.clearImageAndSkillTokens(alloc);
        if (self.pasted_blocks.items.len > 0) {
            telemetry.log(
                .debug,
                "input",
                .{},
                "pasted blocks dropped count={d} reason=session_reset",
                .{self.pasted_blocks.items.len},
            );
        }
        paste_blocks.clearBlocks(alloc, &self.pasted_blocks);
        self.next_paste_id = 1;
    }

    pub fn discardPendingAutoSeparator(self: *State) void {
        self.pending_auto_separator = null;
    }

    pub fn registerPastedBlockAssumeCapacity(
        self: *State,
        block: paste_blocks.PastedBlock,
    ) void {
        var index: usize = 0;
        while (index < self.pasted_blocks.items.len and
            self.pasted_blocks.items[index].span.raw_start < block.span.raw_start) : (index += 1)
        {}
        self.pasted_blocks.insertAssumeCapacity(index, block);
    }

    pub fn registerImageTokenAssumeCapacity(
        self: *State,
        token: entity_spans.ImageTokenSpan,
    ) void {
        var index: usize = 0;
        while (index < self.image_tokens.items.len and
            self.image_tokens.items[index].span.raw_start < token.span.raw_start) : (index += 1)
        {}
        self.image_tokens.insertAssumeCapacity(index, token);
    }

    pub fn registerSkillTokenAssumeCapacity(
        self: *State,
        token: SkillTokenSpan,
    ) void {
        self.insertSkillTokenSortedAssumeCapacity(token);
    }

    pub fn markSkillPathSelected(self: *State, raw_start: usize) void {
        const index = self.skillTokenIndexStartingAt(raw_start) orelse unreachable;
        self.skill_tokens.items[index].path_selected = true;
    }

    pub fn isValidImageToken(
        self: *const State,
        input: []const u8,
        token: entity_spans.ImageTokenSpan,
    ) bool {
        _ = self;
        return validImageToken(input, token);
    }

    pub fn isValidSkillToken(
        self: *const State,
        input: []const u8,
        token: SkillTokenSpan,
    ) bool {
        _ = self;
        return validSkillToken(input, token);
    }

    pub fn canInsert(
        self: *const State,
        input: []const u8,
        inserted_len: usize,
        max_len: usize,
    ) bool {
        const current_len = paste_blocks.expandedLen(input, self.pasted_blocks.items) orelse return false;
        return editor_state.canInsert(current_len, inserted_len, max_len);
    }

    pub fn canReplaceRange(
        self: *const State,
        input: []const u8,
        replace_start: usize,
        replace_end: usize,
        inserted_len: usize,
        max_len: usize,
    ) bool {
        const current_len = paste_blocks.expandedLen(input, self.pasted_blocks.items) orelse return false;
        const replaced_len = paste_blocks.expandedRangeLen(
            input,
            self.pasted_blocks.items,
            replace_start,
            replace_end,
        ) orelse return false;
        return editor_state.canReplace(current_len, replaced_len, inserted_len, max_len);
    }

    /// Removes every entity overlapping the range and discards the image
    /// attachment backing a removed image token from `images`.
    pub fn removeOverlapping(
        self: *State,
        alloc: Allocator,
        raw_start: usize,
        raw_end: usize,
        images: ?*std.ArrayList(types.ImageAttachment),
    ) void {
        while (self.entityOverlapping(raw_start, raw_end)) |entity| {
            const image_id = self.remove(alloc, entity) orelse continue;
            const blocks = images orelse continue;
            for (blocks.items, 0..) |image, index| {
                if (image.id != image_id) continue;
                image_attachments.discardImageAttachment(alloc, blocks.orderedRemove(index));
                break;
            }
        }
    }

    /// Deletes `[start, end)` from the editor and shifts or drops the entities
    /// it affects. A no-op for an empty range.
    pub fn deleteTextRange(
        self: *State,
        alloc: Allocator,
        edit: *editor_state.State,
        start: usize,
        end: usize,
    ) void {
        if (start >= end) return;
        self.discardPendingAutoSeparator();
        self.adjustForDelete(alloc, start, end);
        std.debug.assert(edit.deleteTextRange(start, end));
    }

    /// Inserts at the cursor into already reserved capacity, converting a skill
    /// token split by the insertion and shifting the entities after it.
    pub fn insertSliceAssumeCapacity(
        self: *State,
        alloc: Allocator,
        edit: *editor_state.State,
        bytes: []const u8,
    ) void {
        if (bytes.len == 0) return;
        self.discardPendingAutoSeparator();
        const insert_start = edit.cursor;
        self.convertSkillTokenContaining(alloc, insert_start);
        edit.insertSliceAssumeCapacity(bytes);
        self.shiftForInsert(alloc, insert_start, bytes.len);
    }

    pub fn nextPasteIdAfter(
        self: *const State,
        blocks: []const paste_blocks.PastedBlock,
    ) error{Overflow}!usize {
        var next_id = self.next_paste_id;
        for (blocks) |block| {
            if (block.id >= next_id) {
                next_id = try std.math.add(usize, block.id, 1);
            }
        }
        return next_id;
    }

    pub fn replace(
        self: *State,
        alloc: Allocator,
        next_pasted_blocks: *std.ArrayList(paste_blocks.PastedBlock),
        next_image_tokens: *std.ArrayList(entity_spans.ImageTokenSpan),
        next_skill_tokens: *std.ArrayList(SkillTokenSpan),
        next_detached_skills: *std.ArrayList(SkillSelection),
    ) void {
        paste_blocks.deinitBlocks(alloc, &self.pasted_blocks);
        self.image_tokens.deinit(alloc);
        self.clearSkillTokens(alloc);
        self.skill_tokens.deinit(alloc);
        self.clearDetachedSkills(alloc);
        self.detached_skills.deinit(alloc);

        self.pasted_blocks = next_pasted_blocks.*;
        next_pasted_blocks.* = .empty;
        self.image_tokens = next_image_tokens.*;
        next_image_tokens.* = .empty;
        self.skill_tokens = next_skill_tokens.*;
        next_skill_tokens.* = .empty;
        self.detached_skills = next_detached_skills.*;
        next_detached_skills.* = .empty;
        self.pending_auto_separator = null;
    }

    pub fn entityStartingAt(
        self: *const State,
        input: []const u8,
        raw_start: usize,
    ) ?Entity {
        for (self.pasted_blocks.items, 0..) |block, index| {
            if (block.span.raw_start != raw_start) continue;
            const span = paste_blocks.registeredPlaceholderSpanStartingAt(
                input,
                raw_start,
                self.pasted_blocks.items,
            ) orelse return null;
            return .{
                .kind = .paste,
                .index = index,
                .id = block.id,
                .span = .{ .raw_start = span.start, .raw_end = span.end },
            };
        }
        for (self.image_tokens.items, 0..) |token, index| {
            if (token.span.raw_start != raw_start) continue;
            if (!validImageToken(input, token)) return null;
            return .{
                .kind = .image,
                .index = index,
                .id = token.id,
                .span = token.span,
            };
        }
        for (self.skill_tokens.items, 0..) |token, index| {
            if (token.raw_start != raw_start) continue;
            if (!validSkillToken(input, token)) return null;
            return .{
                .kind = .skill,
                .index = index,
                .span = .{ .raw_start = token.raw_start, .raw_end = token.raw_end },
            };
        }
        return null;
    }

    pub fn entityEndingAt(
        self: *const State,
        input: []const u8,
        raw_end: usize,
    ) ?Entity {
        for (self.pasted_blocks.items, 0..) |block, index| {
            if (block.span.raw_end != raw_end) continue;
            if (paste_blocks.registeredPlaceholderSpanStartingAt(
                input,
                block.span.raw_start,
                self.pasted_blocks.items,
            ) == null) return null;
            return .{ .kind = .paste, .index = index, .id = block.id, .span = block.span };
        }
        for (self.image_tokens.items, 0..) |token, index| {
            if (token.span.raw_end != raw_end) continue;
            if (!validImageToken(input, token)) return null;
            return .{ .kind = .image, .index = index, .id = token.id, .span = token.span };
        }
        for (self.skill_tokens.items, 0..) |token, index| {
            if (token.raw_end != raw_end) continue;
            if (!validSkillToken(input, token)) return null;
            return .{
                .kind = .skill,
                .index = index,
                .span = .{ .raw_start = token.raw_start, .raw_end = token.raw_end },
            };
        }
        return null;
    }

    pub fn entityContaining(
        self: *const State,
        input: []const u8,
        raw_offset: usize,
    ) ?Entity {
        for (self.pasted_blocks.items, 0..) |block, index| {
            if (!block.span.contains(raw_offset)) continue;
            if (paste_blocks.registeredPlaceholderSpanStartingAt(
                input,
                block.span.raw_start,
                self.pasted_blocks.items,
            ) == null) return null;
            return .{ .kind = .paste, .index = index, .id = block.id, .span = block.span };
        }
        for (self.image_tokens.items, 0..) |token, index| {
            if (!token.span.contains(raw_offset)) continue;
            if (!validImageToken(input, token)) return null;
            return .{ .kind = .image, .index = index, .id = token.id, .span = token.span };
        }
        for (self.skill_tokens.items, 0..) |token, index| {
            const span = entity_spans.Span{ .raw_start = token.raw_start, .raw_end = token.raw_end };
            if (!span.contains(raw_offset)) continue;
            if (!validSkillToken(input, token)) return null;
            return .{ .kind = .skill, .index = index, .span = span };
        }
        return null;
    }

    pub fn entityOverlapping(
        self: *const State,
        raw_start: usize,
        raw_end: usize,
    ) ?Entity {
        const edit_span = entity_spans.Span{ .raw_start = raw_start, .raw_end = raw_end };
        for (self.pasted_blocks.items, 0..) |block, index| {
            if (!entity_spans.overlaps(block.span, edit_span)) continue;
            return .{ .kind = .paste, .index = index, .id = block.id, .span = block.span };
        }
        for (self.image_tokens.items, 0..) |token, index| {
            if (!entity_spans.overlaps(token.span, edit_span)) continue;
            return .{ .kind = .image, .index = index, .id = token.id, .span = token.span };
        }
        for (self.skill_tokens.items, 0..) |token, index| {
            const span = entity_spans.Span{ .raw_start = token.raw_start, .raw_end = token.raw_end };
            if (!entity_spans.overlaps(span, edit_span)) continue;
            return .{ .kind = .skill, .index = index, .span = span };
        }
        return null;
    }

    pub fn entityEndingAtOrContaining(
        self: *const State,
        input: []const u8,
        raw_offset: usize,
    ) ?Entity {
        if (self.entityEndingAt(input, raw_offset)) |entity| return entity;
        return self.entityContaining(input, raw_offset);
    }

    pub fn entityStartingAtOrContaining(
        self: *const State,
        input: []const u8,
        raw_offset: usize,
    ) ?Entity {
        if (self.entityStartingAt(input, raw_offset)) |entity| return entity;
        return self.entityContaining(input, raw_offset);
    }

    pub fn remove(self: *State, alloc: Allocator, entity: Entity) ?usize {
        switch (entity.kind) {
            .paste => {
                const removed = self.pasted_blocks.orderedRemove(entity.index);
                telemetry.log(
                    .debug,
                    "input",
                    .{},
                    "placeholder backing dropped kind=paste id={d} backing_bytes={d} reason=atomic_entity_delete",
                    .{ removed.id, removed.text.len },
                );
                mem_utils.free(alloc, removed.text);
                return null;
            },
            .image => {
                _ = self.image_tokens.orderedRemove(entity.index);
                telemetry.log(
                    .debug,
                    "input",
                    .{},
                    "placeholder backing dropped kind=image id={d} reason=atomic_entity_delete",
                    .{entity.id},
                );
                return entity.id;
            },
            .skill => {
                self.removeSkillTokenAt(alloc, entity.index);
                return null;
            },
        }
    }

    pub fn convertSkillTokenContaining(
        self: *State,
        alloc: Allocator,
        raw_offset: usize,
    ) void {
        if (self.skillTokenIndexContaining(raw_offset)) |index| {
            self.removeSkillTokenAt(alloc, index);
        }
    }

    pub fn shiftForInsert(
        self: *State,
        alloc: Allocator,
        raw_offset: usize,
        byte_len: usize,
    ) void {
        if (byte_len == 0) return;

        var skill_index: usize = 0;
        while (skill_index < self.skill_tokens.items.len) {
            const token = &self.skill_tokens.items[skill_index];
            if (token.owns_trailing_separator and raw_offset == token.raw_end) {
                token.owns_trailing_separator = false;
            }
            const projected = entity_spans.afterInsert(.{
                .raw_start = token.raw_start,
                .raw_end = token.raw_end,
            }, raw_offset, byte_len) orelse {
                self.removeSkillTokenAt(alloc, skill_index);
                continue;
            };
            token.raw_start = projected.raw_start;
            token.raw_end = projected.raw_end;
            skill_index += 1;
        }

        var paste_index: usize = 0;
        while (paste_index < self.pasted_blocks.items.len) {
            const block = &self.pasted_blocks.items[paste_index];
            const projected = entity_spans.afterInsert(block.span, raw_offset, byte_len) orelse {
                telemetry.log(
                    .debug,
                    "input",
                    .{},
                    "placeholder backing dropped kind=paste id={d} backing_bytes={d} reason=interior_insert",
                    .{ block.id, block.text.len },
                );
                const removed = self.pasted_blocks.orderedRemove(paste_index);
                mem_utils.free(alloc, removed.text);
                continue;
            };
            block.span = projected;
            paste_index += 1;
        }

        var image_index: usize = 0;
        while (image_index < self.image_tokens.items.len) {
            const token = &self.image_tokens.items[image_index];
            const projected = entity_spans.afterInsert(token.span, raw_offset, byte_len) orelse {
                telemetry.log(
                    .debug,
                    "input",
                    .{},
                    "placeholder registration dropped kind=image id={d} reason=interior_insert",
                    .{token.id},
                );
                _ = self.image_tokens.orderedRemove(image_index);
                continue;
            };
            token.span = projected;
            image_index += 1;
        }
    }

    pub fn adjustForDelete(
        self: *State,
        alloc: Allocator,
        start: usize,
        end: usize,
    ) void {
        var skill_index: usize = 0;
        while (skill_index < self.skill_tokens.items.len) {
            const token = &self.skill_tokens.items[skill_index];
            if (token.owns_trailing_separator and start <= token.raw_end and end > token.raw_end) {
                token.owns_trailing_separator = false;
            }
            const projected = entity_spans.afterDelete(.{
                .raw_start = token.raw_start,
                .raw_end = token.raw_end,
            }, start, end) orelse {
                self.removeSkillTokenAt(alloc, skill_index);
                continue;
            };
            token.raw_start = projected.raw_start;
            token.raw_end = projected.raw_end;
            skill_index += 1;
        }

        var paste_index: usize = 0;
        while (paste_index < self.pasted_blocks.items.len) {
            const block = &self.pasted_blocks.items[paste_index];
            const projected = entity_spans.afterDelete(block.span, start, end) orelse {
                const removed = self.pasted_blocks.orderedRemove(paste_index);
                telemetry.log(
                    .debug,
                    "input",
                    .{},
                    "placeholder backing dropped kind=paste id={d} backing_bytes={d} reason=range_delete",
                    .{ removed.id, removed.text.len },
                );
                mem_utils.free(alloc, removed.text);
                continue;
            };
            block.span = projected;
            paste_index += 1;
        }

        var image_index: usize = 0;
        while (image_index < self.image_tokens.items.len) {
            const token = &self.image_tokens.items[image_index];
            const projected = entity_spans.afterDelete(token.span, start, end) orelse {
                telemetry.log(
                    .debug,
                    "input",
                    .{},
                    "placeholder registration dropped kind=image id={d} reason=range_delete",
                    .{token.id},
                );
                _ = self.image_tokens.orderedRemove(image_index);
                continue;
            };
            token.span = projected;
            image_index += 1;
        }
    }

    pub fn bindSkillToken(
        self: *State,
        alloc: Allocator,
        editor: *editor_state.State,
        replace_start: usize,
        replace_end: usize,
        name: []const u8,
        path: []const u8,
        display_source: ?skill_contract.SkillSource,
    ) BindError!void {
        if (replace_start > replace_end or replace_end > editor.input.items.len) {
            return error.InvalidSkillTokenRange;
        }
        const selection_order = try self.nextSelectionOrder();

        const append_separator = shouldAppendSkillTokenSeparator(
            editor.input.items,
            replace_end,
        );
        const token_len = try std.math.add(usize, 1, name.len);
        const inserted_len = try std.math.add(
            usize,
            token_len,
            @intFromBool(append_separator),
        );
        const retained_len = editor.input.items.len - (replace_end - replace_start);
        const final_len = try std.math.add(usize, retained_len, inserted_len);
        const raw = try std.fmt.allocPrint(
            alloc,
            "${s}{s}",
            .{ name, if (append_separator) " " else "" },
        );
        defer mem_utils.free(alloc, raw);

        const owned_name = try mem_utils.dupe(alloc, name);
        errdefer mem_utils.free(alloc, owned_name);
        const owned_path = try mem_utils.dupe(alloc, path);
        errdefer mem_utils.free(alloc, owned_path);
        try editor.input.ensureTotalCapacity(alloc, final_len);
        try self.skill_tokens.ensureTotalCapacity(
            alloc,
            try std.math.add(usize, self.skill_tokens.items.len, 1),
        );

        self.pending_auto_separator = null;
        if (replace_start < replace_end) {
            self.adjustForDelete(alloc, replace_start, replace_end);
            std.debug.assert(editor.deleteTextRange(replace_start, replace_end));
        }
        _ = editor.setCursor(replace_start);
        self.convertSkillTokenContaining(alloc, replace_start);
        editor.insertSliceAssumeCapacity(raw);
        self.shiftForInsert(alloc, replace_start, raw.len);
        self.insertSkillTokenSortedAssumeCapacity(.{
            .raw_start = replace_start,
            .raw_end = replace_start + token_len,
            .name = owned_name,
            .path = owned_path,
            .display_source = display_source,
            .owns_trailing_separator = append_separator,
            .selection_order = selection_order,
        });
        _ = editor.setCursor(replace_start + inserted_len);
        if (append_separator) {
            self.pending_auto_separator = .{
                .raw_offset = replace_start + token_len,
                .owner = .{ .skill = replace_start },
            };
        }
        self.promoteDetachedSkill(alloc, replace_start);
    }

    pub fn skillTokenInsertedLen(
        self: *const State,
        input: []const u8,
        replace_end: usize,
        name: []const u8,
    ) usize {
        _ = self;
        return 1 + name.len + @as(
            usize,
            if (shouldAppendSkillTokenSeparator(input, replace_end)) 1 else 0,
        );
    }

    pub fn markFileCompletionSeparator(
        self: *State,
        raw_offset: usize,
    ) void {
        self.pending_auto_separator = .{
            .raw_offset = raw_offset,
            .owner = .file,
        };
    }

    pub fn claimPendingAutoSeparator(
        self: *State,
        input: []const u8,
        cursor: usize,
        byte: u8,
    ) bool {
        const pending = self.pending_auto_separator orelse return false;
        if (byte != ' ' or
            pending.raw_offset >= input.len or
            input[pending.raw_offset] != ' ' or
            cursor != pending.raw_offset + 1)
        {
            self.pending_auto_separator = null;
            return false;
        }

        switch (pending.owner) {
            .file => {},
            .skill => |raw_start| {
                const index = self.skillTokenIndexStartingAt(raw_start) orelse {
                    self.pending_auto_separator = null;
                    return false;
                };
                const token = &self.skill_tokens.items[index];
                if (token.raw_end != pending.raw_offset or !token.owns_trailing_separator) {
                    self.pending_auto_separator = null;
                    return false;
                }
                token.owns_trailing_separator = false;
            },
        }

        self.pending_auto_separator = null;
        return true;
    }

    pub fn atomicForwardDeleteEnd(
        self: *const State,
        input: []const u8,
        cursor: usize,
        entity: Entity,
    ) usize {
        if (cursor != entity.span.raw_start or entity.kind != .skill) {
            return entity.span.raw_end;
        }
        const token = self.skill_tokens.items[entity.index];
        if (!token.owns_trailing_separator or
            token.raw_end >= input.len or
            input[token.raw_end] != ' ')
        {
            return entity.span.raw_end;
        }
        return token.raw_end + 1;
    }

    fn clearSkillTokens(self: *State, alloc: Allocator) void {
        for (self.skill_tokens.items) |token| {
            mem_utils.free(alloc, token.name);
            mem_utils.free(alloc, token.path);
        }
        self.skill_tokens.clearRetainingCapacity();
        self.pending_auto_separator = null;
    }

    fn insertSkillTokenSortedAssumeCapacity(
        self: *State,
        token: SkillTokenSpan,
    ) void {
        var index: usize = 0;
        while (index < self.skill_tokens.items.len and
            self.skill_tokens.items[index].raw_start < token.raw_start) : (index += 1)
        {}
        self.skill_tokens.insertAssumeCapacity(index, token);
    }

    fn removeSkillTokenAt(self: *State, alloc: Allocator, index: usize) void {
        const token = self.skill_tokens.orderedRemove(index);
        mem_utils.free(alloc, token.name);
        mem_utils.free(alloc, token.path);
    }

    fn skillTokenIndexStartingAt(self: *const State, raw_start: usize) ?usize {
        for (self.skill_tokens.items, 0..) |token, index| {
            if (token.raw_start == raw_start) return index;
            if (token.raw_start > raw_start) return null;
        }
        return null;
    }

    fn skillTokenIndexContaining(self: *const State, raw_offset: usize) ?usize {
        for (self.skill_tokens.items, 0..) |token, index| {
            if (token.raw_start < raw_offset and raw_offset < token.raw_end) return index;
            if (token.raw_start >= raw_offset) return null;
        }
        return null;
    }
};

fn validImageToken(input: []const u8, token: entity_spans.ImageTokenSpan) bool {
    if (!token.span.isValid(input.len)) return false;
    const match = image_attachments.matchImagePlaceholder(
        input,
        token.span.raw_start,
    ) orelse return false;
    return match.id == token.id and
        token.span.raw_start + match.length == token.span.raw_end;
}

fn validSkillToken(input: []const u8, token: SkillTokenSpan) bool {
    if (token.raw_start >= token.raw_end or token.raw_end > input.len) return false;
    const raw = input[token.raw_start..token.raw_end];
    return raw.len == token.name.len + 1 and
        raw[0] == '$' and
        std.mem.eql(u8, raw[1..], token.name);
}

fn shouldAppendSkillTokenSeparator(input: []const u8, replace_end: usize) bool {
    if (replace_end >= input.len) return true;
    const rune = display_width.decodeNextRune(input, replace_end);
    return text_boundaries.isWordCharacter(rune.codepoint);
}

test "registered entity lookup accepts only canonical registered bytes" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);

    const placeholder = "[Pasted text #1, 2 lines]";
    try state.pasted_blocks.append(alloc, .{
        .id = 1,
        .text = try alloc.dupe(u8, "first\nsecond"),
        .line_count = 2,
        .span = .{ .raw_start = 0, .raw_end = placeholder.len },
    });

    try std.testing.expectEqual(
        Kind.paste,
        state.entityStartingAt(placeholder, 0).?.kind,
    );
    try std.testing.expect(state.entityStartingAt("[Pasted text #1, 3 lines]", 0) == null);
}

test "registered entity projections shift external edits and drop interior edits" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);

    try state.skill_tokens.append(alloc, .{
        .raw_start = 4,
        .raw_end = 11,
        .name = try alloc.dupe(u8, "review"),
        .path = try alloc.dupe(u8, "/skills/review.md"),
    });

    state.shiftForInsert(alloc, 2, 3);
    try std.testing.expectEqual(@as(usize, 7), state.skill_tokens.items[0].raw_start);
    try std.testing.expectEqual(@as(usize, 14), state.skill_tokens.items[0].raw_end);

    state.adjustForDelete(alloc, 8, 9);
    try std.testing.expectEqual(@as(usize, 0), state.skill_tokens.items.len);
}

test "skill binding and separator claim form one atomic state transition" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);

    try editor.setText(alloc, "$rev");
    try state.bindSkillToken(
        alloc,
        &editor,
        0,
        editor.input.items.len,
        "review",
        "/skills/review.md",
        null,
    );
    try std.testing.expectEqualStrings("$review ", editor.input.items);
    try std.testing.expect(state.skill_tokens.items[0].owns_trailing_separator);
    try std.testing.expect(state.claimPendingAutoSeparator(
        editor.input.items,
        editor.cursor,
        ' ',
    ));
    try std.testing.expect(!state.skill_tokens.items[0].owns_trailing_separator);
    try std.testing.expectEqualStrings("$review ", editor.input.items);
}
