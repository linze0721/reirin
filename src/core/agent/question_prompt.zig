const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const otel = @import("../telemetry/telemetry.zig");
const edit_contract = @import("../input/editor_state.zig");
const text_boundaries = @import("../input/text_boundaries.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const ChoiceDirection = enum {
    previous,
    next,
};

pub const FreeformAction = enum {
    cursor_left,
    cursor_right,
    cursor_home,
    cursor_end,
    cursor_word_left,
    cursor_word_right,
    delete_next,
    delete_word_left,
    delete_whitespace_word_left,
    delete_word_right,
    delete_to_line_start,
    delete_to_line_end,
};

pub const Action = union(enum) {
    cancel,
    submit,
    next_entry,
    backspace,
    select_ordinal: usize,
    insert_ascii: u8,
    move_choice: ChoiceDirection,
    edit_freeform: FreeformAction,
};

pub const QuestionInputEvent = union(enum) {
    none,
    redraw,
    /// Answer stored, but at least one batch entry remains unanswered.
    decision: usize,
    /// Every batch entry has `answer != null`.
    all_decided,
    cancelled,
    limit_exceeded,
};

pub const FreeformInsertResult = edit_contract.InsertResult;

/// Always-on synthetic option appended to every entry by the prompt so the
/// user has a freeform escape hatch when none of the model's options fit.
/// The model never sees or chooses this slot.
pub const freeform_option_label = "Other";

pub const OwnedQuestionOption = struct {
    label: []const u8,
    description: ?[]const u8 = null,
    is_freeform_slot: bool = false,
};

pub const OwnedQuestionEntry = struct {
    question: []const u8,
    submission: @FieldType(types.QuestionBatchEntry, "submission") = .none,
    masked: bool = false,
    submission_buffer: ?[]u8 = null,
    options: std.ArrayList(OwnedQuestionOption) = .empty,
    choice_index: usize = 0,
    confirmed_choice_index: ?usize = null,
    /// Either borrowed from an option label or a slice into
    /// `confirmed_freeform_buffer.items`, or encoded in `submission_buffer`.
    /// Non-null once confirmed.
    answer: ?[]const u8 = null,
    freeform_buffer: std.ArrayList(u8) = .empty,
    confirmed_freeform_buffer: std.ArrayList(u8) = .empty,
    freeform_cursor: usize = 0,
    freeform_preferred_column: ?usize = null,

    pub fn deinit(self: *OwnedQuestionEntry, alloc: Allocator) void {
        if (self.masked) {
            if (self.submission_buffer) |buffer| wipe(buffer);
            wipe(self.freeform_buffer.allocatedSlice());
            wipe(self.confirmed_freeform_buffer.allocatedSlice());
        }
        if (self.submission_buffer) |buffer| mem_utils.free(alloc, buffer);
        mem_utils.free(alloc, self.question);
        for (self.options.items) |opt| {
            mem_utils.free(alloc, opt.label);
            if (opt.description) |desc| mem_utils.free(alloc, desc);
        }
        self.options.deinit(alloc);
        self.freeform_buffer.deinit(alloc);
        self.confirmed_freeform_buffer.deinit(alloc);
    }

    fn wipe(bytes: []u8) void {
        std.crypto.secureZero(u8, @volatileCast(bytes));
    }
};

/// Masked drafts reserve this much up front so typing never reallocates and
/// strands an unwiped copy of the secret.
const masked_reserve_bytes = 4096;

pub const EntryProjection = struct {
    question: []const u8,
    options: []const OwnedQuestionOption,
    choice_index: usize,
    freeform_buffer: []const u8,
    freeform_cursor: usize,
    /// Render the freeform buffer as bullets, never as its bytes.
    masked: bool = false,
};

pub const Projection = struct {
    root_turn_id: u64 = 0,
    request_id: u64 = 0,
    /// Only a background owner's question shows its turn/request attribution.
    background_owner: bool = false,
    current_entry: ?EntryProjection,
    current_index: usize,
    entry_count: usize,

    pub fn isFreeformSelected(self: Projection) bool {
        const entry = self.current_entry orelse return false;
        if (entry.options.len == 0) return false;
        const selected_index = @min(entry.choice_index, entry.options.len - 1);
        return entry.options[selected_index].is_freeform_slot;
    }
};

pub const QuestionPrompt = struct {
    active: bool = false,
    root_turn_id: u64 = 0,
    request_id: u64 = 0,
    background_owner: bool = false,
    entries: std.ArrayList(OwnedQuestionEntry) = .empty,
    current_index: usize = 0,
    /// Rebuilt request identity, independent of selection and freeform edits.
    request_generation: u64 = 0,

    pub fn deinit(self: *QuestionPrompt, alloc: Allocator) void {
        self.discard(alloc, "deinit");
        self.entries.deinit(alloc);
    }

    pub fn isActive(self: QuestionPrompt) bool {
        return self.active;
    }

    /// Returns a borrowed immutable view of the active prompt. Every slice in
    /// the projection remains valid only until the next prompt mutation.
    pub fn projection(self: *const QuestionPrompt) ?Projection {
        if (!self.active) return null;
        const current_index: usize = self.current_index;
        const current_entry: ?EntryProjection = if (current_index < self.entries.items.len) blk: {
            const entry = self.entries.items[current_index];
            break :blk .{
                .question = entry.question,
                .options = entry.options.items,
                .choice_index = entry.choice_index,
                .freeform_buffer = entry.freeform_buffer.items,
                .freeform_cursor = entry.freeform_cursor,
                .masked = entry.masked,
            };
        } else null;
        return .{
            .root_turn_id = self.root_turn_id,
            .request_id = self.request_id,
            .background_owner = self.background_owner,
            .current_entry = current_entry,
            .current_index = current_index,
            .entry_count = self.entries.items.len,
        };
    }

    pub fn discard(self: *QuestionPrompt, alloc: Allocator, reason: []const u8) void {
        self.request_generation +%= 1;
        self.active = false;
        self.root_turn_id = 0;
        self.request_id = 0;
        self.background_owner = false;
        self.current_index = 0;
        for (self.entries.items, 0..) |*entry, entry_index| {
            traceDraftDiscard(entry, entry_index, reason);
            entry.deinit(alloc);
        }
        self.entries.clearRetainingCapacity();
    }

    pub fn resetAfterSubmission(self: *QuestionPrompt, alloc: Allocator) void {
        self.request_generation +%= 1;
        self.active = false;
        self.root_turn_id = 0;
        self.request_id = 0;
        self.background_owner = false;
        self.current_index = 0;
        for (self.entries.items, 0..) |*entry, entry_index| {
            const confirmed_freeform = if (entry.confirmed_choice_index) |choice_index|
                choice_index < entry.options.items.len and
                    entry.options.items[choice_index].is_freeform_slot
            else
                false;
            if (confirmed_freeform) {
                if (!std.mem.eql(
                    u8,
                    entry.freeform_buffer.items,
                    entry.confirmed_freeform_buffer.items,
                )) {
                    traceDraftDiscardCount(
                        entry_index,
                        "accepted_submission_changed",
                        entry.freeform_buffer.items.len,
                    );
                }
            } else {
                traceDraftDiscard(entry, entry_index, "accepted_submission_unselected");
            }
            entry.deinit(alloc);
        }
        self.entries.clearRetainingCapacity();
    }

    /// Rebuild the prompt from a batch of entries. No-op when the
    /// incoming payload is byte-for-byte identical to the current one.
    pub fn syncFrom(
        self: *QuestionPrompt,
        alloc: Allocator,
        entries: []const types.QuestionBatchEntry,
    ) !void {
        return self.syncOwnedFrom(alloc, 0, 0, entries);
    }

    /// Preserve edits only for the same immutable request, never another root
    /// asking an identical question after a foreground switch.
    pub fn syncOwnedFrom(
        self: *QuestionPrompt,
        alloc: Allocator,
        root_turn_id: u64,
        request_id: u64,
        entries: []const types.QuestionBatchEntry,
    ) !void {
        if (self.root_turn_id != root_turn_id or self.request_id != request_id) {
            self.discard(alloc, "question_owner_changed");
        }
        try self.syncFromOptions(alloc, entries, true);
        self.root_turn_id = root_turn_id;
        self.request_id = request_id;
    }

    /// Rebuild the prompt without the synthetic freeform slot.
    pub fn syncChoicesFrom(
        self: *QuestionPrompt,
        alloc: Allocator,
        entries: []const types.QuestionBatchEntry,
    ) !void {
        if (self.root_turn_id != 0) self.discard(alloc, "local_question_started");
        return self.syncFromOptions(alloc, entries, false);
    }

    fn syncFromOptions(
        self: *QuestionPrompt,
        alloc: Allocator,
        entries: []const types.QuestionBatchEntry,
        append_freeform: bool,
    ) !void {
        if (self.active and self.matches(entries, append_freeform)) return;

        self.discard(alloc, "prompt_replaced");
        try self.entries.ensureTotalCapacity(alloc, entries.len);
        for (entries) |incoming| {
            const has_freeform = switch (incoming.submission) {
                .none => append_freeform,
                .input => true,
                .choice => false,
            };
            const q_copy = try mem_utils.dupe(alloc, incoming.question);
            errdefer mem_utils.free(alloc, q_copy);

            var opts: std.ArrayList(OwnedQuestionOption) = .empty;
            errdefer {
                for (opts.items) |opt| {
                    mem_utils.free(alloc, opt.label);
                    if (opt.description) |d| mem_utils.free(alloc, d);
                }
                opts.deinit(alloc);
            }

            try opts.ensureTotalCapacity(alloc, incoming.options.len + @intFromBool(has_freeform));
            for (incoming.options) |opt| {
                const label_copy = try mem_utils.dupe(alloc, opt.label);
                errdefer mem_utils.free(alloc, label_copy);
                const desc_copy: ?[]u8 = if (opt.description) |d|
                    try mem_utils.dupe(alloc, d)
                else
                    null;
                opts.appendAssumeCapacity(.{
                    .label = label_copy,
                    .description = desc_copy,
                });
            }

            if (has_freeform) {
                const freeform_label_copy = try mem_utils.dupe(alloc, if (incoming.submission == .input) "Submit value" else freeform_option_label);
                opts.appendAssumeCapacity(.{
                    .label = freeform_label_copy,
                    .description = null,
                    .is_freeform_slot = true,
                });
            }

            var entry: OwnedQuestionEntry = .{
                .question = q_copy,
                .options = opts,
                .submission = incoming.submission,
                .masked = incoming.masked,
                .choice_index = if (incoming.submission == .input) incoming.options.len else 0,
            };
            if (incoming.masked) {
                errdefer entry.freeform_buffer.deinit(alloc);
                try entry.freeform_buffer.ensureTotalCapacityPrecise(alloc, masked_reserve_bytes);
                try entry.confirmed_freeform_buffer.ensureTotalCapacityPrecise(alloc, masked_reserve_bytes);
            }
            self.entries.appendAssumeCapacity(entry);
        }
        self.active = true;
    }

    fn matches(self: QuestionPrompt, entries: []const types.QuestionBatchEntry, append_freeform: bool) bool {
        if (self.entries.items.len != entries.len) return false;
        for (self.entries.items, entries) |owned, incoming| {
            if (owned.submission != incoming.submission or owned.masked != incoming.masked) return false;
            const has_freeform = switch (incoming.submission) {
                .none => append_freeform,
                .input => true,
                .choice => false,
            };
            if (!std.mem.eql(u8, owned.question, incoming.question)) return false;
            const expected_len = incoming.options.len + @intFromBool(has_freeform);
            if (owned.options.items.len != expected_len) return false;
            for (incoming.options, 0..) |n, i| {
                const o = owned.options.items[i];
                if (!std.mem.eql(u8, o.label, n.label)) return false;
                const od: []const u8 = o.description orelse "";
                const nd: []const u8 = n.description orelse "";
                if (!std.mem.eql(u8, od, nd)) return false;
            }
        }
        return true;
    }

    pub fn apply(self: *QuestionPrompt, alloc: Allocator, action: Action) !QuestionInputEvent {
        return self.applyWithLimit(alloc, action, null);
    }

    pub fn applyBounded(
        self: *QuestionPrompt,
        alloc: Allocator,
        action: Action,
        max_len: usize,
    ) !QuestionInputEvent {
        return self.applyWithLimit(alloc, action, max_len);
    }

    fn applyWithLimit(
        self: *QuestionPrompt,
        alloc: Allocator,
        action: Action,
        max_len: ?usize,
    ) !QuestionInputEvent {
        return switch (action) {
            .cancel => .cancelled,
            .submit => self.advanceOnDecision(alloc),
            .next_entry => blk: {
                self.cycleQuestionPage();
                break :blk .redraw;
            },
            .backspace => blk: {
                if (!self.isFreeformSelected()) break :blk .none;
                self.freeformBackspace();
                break :blk .redraw;
            },
            .select_ordinal => |index| self.selectOrdinal(alloc, index),
            .insert_ascii => |byte| self.insertFreeformByte(alloc, byte, max_len),
            .move_choice => |direction| blk: {
                if (!self.hasCurrentOptions()) break :blk .none;
                self.moveChoice(direction);
                break :blk .redraw;
            },
            .edit_freeform => |edit| if (self.applyFreeformAction(edit))
                .redraw
            else
                .none,
        };
    }

    fn hasCurrentOptions(self: *const QuestionPrompt) bool {
        return self.active and
            self.current_index < self.entries.items.len and
            self.entries.items[self.current_index].options.items.len != 0;
    }

    fn applyFreeformAction(self: *QuestionPrompt, action: FreeformAction) bool {
        if (!self.isFreeformSelected()) return false;
        switch (action) {
            .cursor_left => self.freeformCursorLeft(),
            .cursor_right => self.freeformCursorRight(),
            .cursor_home => self.freeformCursorHome(),
            .cursor_end => self.freeformCursorEnd(),
            .cursor_word_left => self.freeformCursorWordLeft(),
            .cursor_word_right => self.freeformCursorWordRight(),
            .delete_next => self.freeformDeleteNext(),
            .delete_word_left => self.freeformDeleteWordLeft(),
            .delete_whitespace_word_left => self.freeformDeleteWhitespaceDelimitedWordLeft(),
            .delete_word_right => self.freeformDeleteWordRight(),
            .delete_to_line_start => self.freeformDeleteToLineStart(),
            .delete_to_line_end => self.freeformDeleteToLineEnd(),
        }
        return true;
    }

    fn insertFreeformByte(
        self: *QuestionPrompt,
        alloc: Allocator,
        byte: u8,
        max_len: ?usize,
    ) !QuestionInputEvent {
        if (!self.isFreeformSelected()) return .none;
        if (byte < 0x20 or byte > 0x7e) return .none;
        if (max_len) |limit| {
            return switch (try self.insertFreeformSlice(
                alloc,
                &.{byte},
                limit,
            )) {
                .inserted => .redraw,
                .inactive => .none,
                .limit_exceeded => .limit_exceeded,
            };
        }
        try self.freeformInsert(alloc, byte);
        return .redraw;
    }

    fn selectOrdinal(self: *QuestionPrompt, alloc: Allocator, index: usize) !QuestionInputEvent {
        if (!self.active or self.current_index >= self.entries.items.len) return .none;
        var entry = &self.entries.items[self.current_index];
        if (index >= entry.options.items.len) return .none;
        entry.freeform_preferred_column = null;
        entry.choice_index = index;
        if (entry.options.items[index].is_freeform_slot) return .redraw;
        return try self.advanceOnDecision(alloc);
    }

    pub fn isFreeformSelected(self: *const QuestionPrompt) bool {
        if (!self.active or self.current_index >= self.entries.items.len) return false;
        const entry = self.entries.items[self.current_index];
        if (entry.options.items.len == 0) return false;
        const idx: usize = @min(entry.choice_index, entry.options.items.len - 1);
        return entry.options.items[idx].is_freeform_slot;
    }

    pub fn freeformDraftLen(self: *const QuestionPrompt) usize {
        if (!self.isFreeformSelected()) return 0;
        return self.entries.items[self.current_index].freeform_buffer.items.len;
    }

    /// Empties the selected freeform slot in place; the field stays selected
    /// so the user can continue editing or cancel the batch.
    pub fn clearFreeformDraft(self: *QuestionPrompt, reason: []const u8) void {
        if (!self.isFreeformSelected()) return;
        var entry = &self.entries.items[self.current_index];
        traceDraftDiscard(entry, self.current_index, reason);
        entry.freeform_buffer.clearRetainingCapacity();
        entry.freeform_cursor = 0;
        entry.freeform_preferred_column = null;
    }

    fn freeformCursorLeft(self: *QuestionPrompt) void {
        var entry = &self.entries.items[self.current_index];
        entry.freeform_preferred_column = null;
        if (entry.freeform_cursor > 0) {
            entry.freeform_cursor = text_boundaries.previousCharacterStart(entry.freeform_buffer.items, entry.freeform_cursor);
        }
    }

    fn freeformCursorRight(self: *QuestionPrompt) void {
        var entry = &self.entries.items[self.current_index];
        entry.freeform_preferred_column = null;
        if (entry.freeform_cursor < entry.freeform_buffer.items.len) {
            entry.freeform_cursor = text_boundaries.nextCharacterEnd(entry.freeform_buffer.items, entry.freeform_cursor);
        }
    }

    fn freeformCursorHome(self: *QuestionPrompt) void {
        var entry = &self.entries.items[self.current_index];
        entry.freeform_preferred_column = null;
        entry.freeform_cursor = 0;
    }

    fn freeformCursorEnd(self: *QuestionPrompt) void {
        var entry = &self.entries.items[self.current_index];
        entry.freeform_preferred_column = null;
        entry.freeform_cursor = entry.freeform_buffer.items.len;
    }

    fn freeformCursorWordLeft(self: *QuestionPrompt) void {
        var entry = &self.entries.items[self.current_index];
        entry.freeform_preferred_column = null;
        entry.freeform_cursor = text_boundaries.previousWordStart(entry.freeform_buffer.items, entry.freeform_cursor);
    }

    fn freeformCursorWordRight(self: *QuestionPrompt) void {
        var entry = &self.entries.items[self.current_index];
        entry.freeform_preferred_column = null;
        entry.freeform_cursor = text_boundaries.nextWordEnd(entry.freeform_buffer.items, entry.freeform_cursor);
    }

    pub const FreeformCursorView = struct {
        buffer: []const u8,
        cursor: usize,
        preferred_column: ?usize,
        choice_index: usize,
    };

    /// The returned buffer is borrowed until the next prompt mutation.
    pub fn freeformCursorView(self: *const QuestionPrompt) ?FreeformCursorView {
        if (!self.isFreeformSelected()) return null;
        const entry = self.entries.items[self.current_index];
        return .{
            .buffer = entry.freeform_buffer.items,
            .cursor = entry.freeform_cursor,
            .preferred_column = entry.freeform_preferred_column,
            .choice_index = entry.choice_index,
        };
    }

    pub fn applyFreeformCursorMove(
        self: *QuestionPrompt,
        cursor: usize,
        preferred_column: usize,
    ) void {
        if (!self.isFreeformSelected()) return;
        var entry = &self.entries.items[self.current_index];
        std.debug.assert(cursor <= entry.freeform_buffer.items.len);
        entry.freeform_cursor = cursor;
        entry.freeform_preferred_column = preferred_column;
    }

    fn freeformDeleteNext(self: *QuestionPrompt) void {
        var entry = &self.entries.items[self.current_index];
        entry.freeform_preferred_column = null;
        if (entry.freeform_cursor >= entry.freeform_buffer.items.len) return;
        const end = text_boundaries.nextCharacterEnd(entry.freeform_buffer.items, entry.freeform_cursor);
        _ = edit_contract.deleteRange(&entry.freeform_buffer, &entry.freeform_cursor, entry.freeform_cursor, end);
    }

    fn freeformDeleteWordLeft(self: *QuestionPrompt) void {
        var entry = &self.entries.items[self.current_index];
        entry.freeform_preferred_column = null;
        const start = text_boundaries.previousWordStart(entry.freeform_buffer.items, entry.freeform_cursor);
        _ = edit_contract.deleteRange(&entry.freeform_buffer, &entry.freeform_cursor, start, entry.freeform_cursor);
    }

    fn freeformDeleteWhitespaceDelimitedWordLeft(self: *QuestionPrompt) void {
        var entry = &self.entries.items[self.current_index];
        entry.freeform_preferred_column = null;
        const line_start = text_boundaries.logicalLineStart(entry.freeform_buffer.items, entry.freeform_cursor);
        const start = text_boundaries.previousWhitespaceDelimitedTokenStart(
            entry.freeform_buffer.items,
            entry.freeform_cursor,
            line_start,
        );
        _ = edit_contract.deleteRange(&entry.freeform_buffer, &entry.freeform_cursor, start, entry.freeform_cursor);
    }

    fn freeformDeleteWordRight(self: *QuestionPrompt) void {
        var entry = &self.entries.items[self.current_index];
        entry.freeform_preferred_column = null;
        const end = text_boundaries.nextWordDeleteEnd(entry.freeform_buffer.items, entry.freeform_cursor);
        _ = edit_contract.deleteRange(&entry.freeform_buffer, &entry.freeform_cursor, entry.freeform_cursor, end);
    }

    fn freeformDeleteToLineStart(self: *QuestionPrompt) void {
        var entry = &self.entries.items[self.current_index];
        entry.freeform_preferred_column = null;
        const start = text_boundaries.logicalLineStart(entry.freeform_buffer.items, entry.freeform_cursor);
        _ = edit_contract.deleteRange(&entry.freeform_buffer, &entry.freeform_cursor, start, entry.freeform_cursor);
    }

    fn freeformDeleteToLineEnd(self: *QuestionPrompt) void {
        var entry = &self.entries.items[self.current_index];
        entry.freeform_preferred_column = null;
        const line_end = text_boundaries.logicalLineEnd(entry.freeform_buffer.items, entry.freeform_cursor);
        const end = if (entry.freeform_cursor == line_end and line_end < entry.freeform_buffer.items.len)
            line_end + 1
        else
            line_end;
        _ = edit_contract.deleteRange(&entry.freeform_buffer, &entry.freeform_cursor, entry.freeform_cursor, end);
    }

    /// Inserts a bracketed-paste payload at the active freeform cursor.
    pub fn insertFreeformSlice(self: *QuestionPrompt, alloc: Allocator, bytes: []const u8, max_len: usize) !FreeformInsertResult {
        if (!self.isFreeformSelected()) return .inactive;
        if (bytes.len == 0) return .inserted;
        std.debug.assert(std.unicode.utf8ValidateSlice(bytes));
        var entry = &self.entries.items[self.current_index];
        if (!edit_contract.canInsert(entry.freeform_buffer.items.len, bytes.len, max_len)) return .limit_exceeded;
        if (entry.masked and entry.freeform_buffer.items.len + bytes.len > masked_reserve_bytes) return .limit_exceeded;
        try entry.freeform_buffer.insertSlice(alloc, entry.freeform_cursor, bytes);
        entry.freeform_cursor += bytes.len;
        entry.freeform_preferred_column = null;
        return .inserted;
    }

    fn freeformInsert(self: *QuestionPrompt, alloc: Allocator, byte: u8) !void {
        var entry = &self.entries.items[self.current_index];
        if (entry.masked and entry.freeform_buffer.items.len >= masked_reserve_bytes) return;
        try entry.freeform_buffer.insert(alloc, entry.freeform_cursor, byte);
        entry.freeform_cursor += 1;
        entry.freeform_preferred_column = null;
    }

    fn freeformBackspace(self: *QuestionPrompt) void {
        var entry = &self.entries.items[self.current_index];
        entry.freeform_preferred_column = null;
        if (entry.freeform_cursor == 0) return;
        const start = text_boundaries.previousCharacterStart(entry.freeform_buffer.items, entry.freeform_cursor);
        const count = entry.freeform_cursor - start;
        std.mem.copyForwards(u8, entry.freeform_buffer.items[start..], entry.freeform_buffer.items[entry.freeform_cursor..]);
        entry.freeform_buffer.items.len -= count;
        entry.freeform_cursor = start;
    }

    /// Step back to the previous entry without touching its stored
    /// answer, so the user can revisit and submit it again.
    /// Returns `.none` when already on the first entry.
    pub fn retreatToPrevious(self: *QuestionPrompt) QuestionInputEvent {
        if (!self.active or self.current_index == 0) return .none;
        self.entries.items[self.current_index].freeform_preferred_column = null;
        self.current_index -= 1;
        self.entries.items[self.current_index].freeform_preferred_column = null;
        return .redraw;
    }

    /// Store the selected label (or freeform buffer contents) into
    /// `entries[current_index].answer`. Returns `.all_decided` once every
    /// entry has an answer; otherwise advances to the next unanswered entry
    /// and returns `.decision(answered_index)`.
    fn advanceOnDecision(self: *QuestionPrompt, alloc: Allocator) !QuestionInputEvent {
        const answered_index = self.current_index;
        if (answered_index >= self.entries.items.len) return .none;

        var entry = &self.entries.items[answered_index];
        if (entry.options.items.len == 0) return .none;
        const idx: usize = @min(entry.choice_index, entry.options.items.len - 1);
        const opt = entry.options.items[idx];
        const encoded = if (entry.submission != .none) blk: {
            if (opt.is_freeform_slot and entry.masked) {
                // Exact-size, single allocation: a growing writer would
                // strand reallocated copies of the secret.
                break :blk try encodeFixed(alloc, .{ .value = entry.freeform_buffer.items });
            }
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer mem_utils.deinitWriter(&out);
            if (opt.is_freeform_slot) {
                std.json.Stringify.value(.{ .value = entry.freeform_buffer.items }, .{}, &out.writer) catch return error.OutOfMemory;
            } else {
                std.json.Stringify.value(.{ .option = idx }, .{}, &out.writer) catch return error.OutOfMemory;
            }
            break :blk try out.toOwnedSlice();
        } else null;
        errdefer if (encoded) |buffer| {
            if (entry.masked) std.crypto.secureZero(u8, @volatileCast(buffer));
            mem_utils.free(alloc, buffer);
        };
        if (opt.is_freeform_slot) {
            try entry.confirmed_freeform_buffer.ensureTotalCapacity(alloc, entry.freeform_buffer.items.len);
            entry.confirmed_freeform_buffer.clearRetainingCapacity();
            entry.confirmed_freeform_buffer.appendSliceAssumeCapacity(entry.freeform_buffer.items);
            entry.answer = entry.confirmed_freeform_buffer.items;
        } else {
            entry.answer = opt.label;
        }
        if (encoded) |buffer| {
            if (entry.submission_buffer) |previous| {
                if (entry.masked) std.crypto.secureZero(u8, @volatileCast(previous));
                mem_utils.free(alloc, previous);
            }
            entry.submission_buffer = buffer;
            entry.answer = buffer;
        }
        entry.freeform_preferred_column = null;
        entry.confirmed_choice_index = entry.choice_index;

        var offset: usize = 1;
        while (offset < self.entries.items.len) : (offset += 1) {
            const candidate = (answered_index + offset) % self.entries.items.len;
            if (self.entries.items[candidate].answer == null) {
                self.current_index = candidate;
                self.entries.items[candidate].freeform_preferred_column = null;
                return .{ .decision = answered_index };
            }
        }
        self.current_index = self.entries.items.len;
        return .all_decided;
    }

    fn cycleQuestionPage(self: *QuestionPrompt) void {
        if (!self.active or self.entries.items.len == 0) return;
        self.entries.items[self.current_index].freeform_preferred_column = null;
        self.current_index = (self.current_index + 1) % self.entries.items.len;
        self.entries.items[self.current_index].freeform_preferred_column = null;
    }

    pub fn moveChoice(self: *QuestionPrompt, direction: ChoiceDirection) void {
        if (!self.active or self.current_index >= self.entries.items.len) return;
        var entry = &self.entries.items[self.current_index];
        const count = entry.options.items.len;
        if (count == 0) return;
        entry.freeform_preferred_column = null;
        entry.choice_index = switch (direction) {
            .previous => if (entry.choice_index == 0) count - 1 else entry.choice_index - 1,
            .next => if (entry.choice_index + 1 >= count) 0 else entry.choice_index + 1,
        };
    }

    fn traceDraftDiscard(
        entry: *const OwnedQuestionEntry,
        entry_index: usize,
        reason: []const u8,
    ) void {
        if (entry.freeform_buffer.items.len == 0) return;
        traceDraftDiscardCount(entry_index, reason, entry.freeform_buffer.items.len);
    }

    fn traceDraftDiscardCount(
        entry_index: usize,
        reason: []const u8,
        byte_count: usize,
    ) void {
        otel.log(
            .debug,
            "input",
            .{},
            "question draft discarded reason={s} entry={d} bytes={d}",
            .{ reason, entry_index, byte_count },
        );
    }
};

/// JSON-encodes `value` into one exact-size allocation.
fn encodeFixed(alloc: Allocator, value: anytype) error{OutOfMemory}![]u8 {
    var discard_buf: [64]u8 = undefined;
    var counter: std.Io.Writer.Discarding = .init(&discard_buf);
    std.json.Stringify.value(value, .{}, &counter.writer) catch unreachable;
    const out = try alloc.alloc(u8, @intCast(counter.fullCount()));
    var writer: std.Io.Writer = .fixed(out);
    std.json.Stringify.value(value, .{}, &writer) catch unreachable;
    return out;
}

test "masked input submits its value while projecting only the mask flag" {
    const alloc = std.testing.allocator;
    var prompt: QuestionPrompt = .{};
    defer prompt.deinit(alloc);
    try prompt.syncChoicesFrom(alloc, &.{.{ .question = "Key", .options = &.{}, .submission = .input, .masked = true }});
    const reserved = prompt.entries.items[0].freeform_buffer.allocatedSlice().ptr;
    for ("sk-\"secret\"") |byte| _ = try prompt.apply(alloc, .{ .insert_ascii = byte });
    // Typing within the reservation never moves (and strands) the buffer.
    try std.testing.expectEqual(reserved, prompt.entries.items[0].freeform_buffer.allocatedSlice().ptr);
    try std.testing.expect(prompt.projection().?.current_entry.?.masked);
    try std.testing.expectEqual(.all_decided, try prompt.apply(alloc, .submit));
    try std.testing.expectEqualStrings("{\"value\":\"sk-\\\"secret\\\"\"}", prompt.entries.items[0].answer.?);
    try std.testing.expectEqualStrings("sk-\"secret\"", prompt.entries.items[0].confirmed_freeform_buffer.items);
}

fn syncTestQuestion(prompt: *QuestionPrompt) !void {
    const opts = [_]types.QuestionOption{
        .{ .label = "Yes", .description = "go ahead" },
        .{ .label = "No", .description = null },
        .{ .label = "Maybe", .description = "decide later" },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Should we proceed?", .options = &opts },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);
}

fn currentChoiceIndex(prompt: *const QuestionPrompt) usize {
    return prompt.entries.items[prompt.current_index].choice_index;
}

fn checkQuestionPromptSyncAllocationFailures(alloc: Allocator) !void {
    var prompt = QuestionPrompt{};
    defer prompt.deinit(alloc);

    const options = [_]types.QuestionOption{
        .{ .label = "One", .description = "first" },
        .{ .label = "Two", .description = "second" },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Choose?", .options = &options },
    };
    try prompt.syncFrom(alloc, &entries);
}

test "question prompt frees partial owned-entry allocations" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkQuestionPromptSyncAllocationFailures,
        .{},
    );
}

test "question prompt freeform allocation failure preserves prompt state" {
    var prompt = QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncTestQuestion(&prompt);
    prompt.moveChoice(.previous);

    var failing = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = 0 },
    );
    try std.testing.expectError(
        error.OutOfMemory,
        prompt.apply(failing.allocator(), .{ .insert_ascii = 'x' }),
    );
    try std.testing.expect(prompt.isFreeformSelected());
    try std.testing.expectEqual(@as(usize, 0), prompt.entries.items[0].freeform_buffer.items.len);
    try std.testing.expectEqual(@as(usize, 0), prompt.entries.items[0].freeform_cursor);
}

test "question prompt submission allocation failure preserves the unanswered draft" {
    var prompt = QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncTestQuestion(&prompt);
    prompt.moveChoice(.previous);
    _ = try prompt.apply(std.testing.allocator, .{ .insert_ascii = 'x' });
    prompt.applyFreeformCursorMove(1, 7);

    var failing = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = 0 },
    );
    try std.testing.expectError(
        error.OutOfMemory,
        prompt.apply(failing.allocator(), .submit),
    );
    try std.testing.expect(prompt.entries.items[0].answer == null);
    try std.testing.expect(prompt.entries.items[0].confirmed_choice_index == null);
    try std.testing.expectEqualStrings("x", prompt.entries.items[0].freeform_buffer.items);
    try std.testing.expectEqual(@as(usize, 1), prompt.entries.items[0].freeform_cursor);
    try std.testing.expectEqual(
        @as(?usize, 7),
        prompt.entries.items[0].freeform_preferred_column,
    );

    // An input-only entry keeps its unanswered draft too.
    var input_prompt: QuestionPrompt = .{};
    defer input_prompt.deinit(std.testing.allocator);
    try input_prompt.syncFrom(std.testing.allocator, &.{.{ .question = "Input", .options = &.{}, .submission = .input }});
    _ = try input_prompt.apply(std.testing.allocator, .{ .insert_ascii = 'x' });
    var input_failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, input_prompt.apply(input_failing.allocator(), .submit));
    try std.testing.expect(input_prompt.entries.items[0].answer == null);
    try std.testing.expect(input_prompt.entries.items[0].confirmed_choice_index == null);
    try std.testing.expectEqualStrings("x", input_prompt.entries.items[0].freeform_buffer.items);
    try std.testing.expectEqual(.all_decided, try input_prompt.apply(std.testing.allocator, .submit));
    try std.testing.expectEqualStrings("{\"value\":\"x\"}", input_prompt.entries.items[0].answer.?);
}

test "question prompt answering out of order advances to the next unanswered entry" {
    var prompt = QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);

    const opts = [_]types.QuestionOption{
        .{ .label = "One", .description = null },
        .{ .label = "Two", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Q0?", .options = &opts },
        .{ .question = "Q1?", .options = &opts },
        .{ .question = "Q2?", .options = &opts },
    };
    try prompt.syncFrom(std.testing.allocator, &entries);

    _ = try prompt.apply(std.testing.allocator, .next_entry);
    _ = try prompt.apply(std.testing.allocator, .next_entry);
    switch (try prompt.apply(std.testing.allocator, .submit)) {
        .decision => |idx| try std.testing.expectEqual(@as(usize, 2), idx),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(usize, 0), prompt.current_index);
    try std.testing.expect(prompt.entries.items[0].answer == null);
    try std.testing.expect(prompt.entries.items[1].answer == null);
    try std.testing.expectEqualStrings("One", prompt.entries.items[2].answer.?);

    switch (try prompt.apply(std.testing.allocator, .submit)) {
        .decision => |idx| try std.testing.expectEqual(@as(usize, 0), idx),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(usize, 1), prompt.current_index);
    try std.testing.expectEqual(QuestionInputEvent.all_decided, try prompt.apply(std.testing.allocator, .submit));
}

test "question prompt ordinal action commits predefined option" {
    var prompt = QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncTestQuestion(&prompt);

    try std.testing.expectEqual(QuestionInputEvent.none, try prompt.apply(std.testing.allocator, .{ .select_ordinal = 9 }));
    try std.testing.expectEqual(QuestionInputEvent.none, try prompt.apply(std.testing.allocator, .{ .select_ordinal = 4 }));
    try std.testing.expectEqual(@as(usize, 0), currentChoiceIndex(&prompt));
    try std.testing.expect(prompt.entries.items[0].answer == null);

    try std.testing.expectEqual(QuestionInputEvent.all_decided, try prompt.apply(std.testing.allocator, .{ .select_ordinal = 1 }));
    try std.testing.expectEqual(@as(usize, 1), prompt.entries.items[0].choice_index);
    try std.testing.expectEqualStrings("No", prompt.entries.items[0].answer.?);
}

test "question prompt navigates and confirms more than 256 options" {
    const alloc = std.testing.allocator;
    var prompt: QuestionPrompt = .{};
    defer prompt.deinit(alloc);
    var labels: [257][16]u8 = undefined;
    var options: [257]types.QuestionOption = undefined;
    for (&options, &labels, 0..) |*option, *label, index| {
        option.* = .{ .label = try std.fmt.bufPrint(label, "Option {d}", .{index}) };
    }
    try prompt.syncChoicesFrom(alloc, &.{.{ .question = "Choose an option", .options = &options }});

    try std.testing.expectEqual(QuestionInputEvent.redraw, try prompt.apply(alloc, .{ .move_choice = .previous }));
    try std.testing.expectEqual(@as(usize, 256), prompt.projection().?.current_entry.?.choice_index);
    try std.testing.expectEqual(QuestionInputEvent.redraw, try prompt.apply(alloc, .{ .move_choice = .next }));
    try std.testing.expectEqual(@as(usize, 0), currentChoiceIndex(&prompt));
    for (1..options.len) |index| {
        try std.testing.expectEqual(QuestionInputEvent.redraw, try prompt.apply(alloc, .{ .move_choice = .next }));
        try std.testing.expectEqual(index, currentChoiceIndex(&prompt));
    }
    try std.testing.expectEqual(QuestionInputEvent.all_decided, try prompt.apply(alloc, .submit));
    try std.testing.expectEqual(@as(?usize, 256), prompt.entries.items[0].confirmed_choice_index);
    try std.testing.expectEqualStrings("Option 256", prompt.entries.items[0].answer.?);

    prompt.resetAfterSubmission(alloc);
    try prompt.syncChoicesFrom(alloc, &.{.{ .question = "Choose an action", .options = &options, .submission = .choice }});
    try std.testing.expectEqual(QuestionInputEvent.all_decided, try prompt.apply(alloc, .{ .select_ordinal = 256 }));
    try std.testing.expectEqual(@as(?usize, 256), prompt.entries.items[0].confirmed_choice_index);
    try std.testing.expectEqualStrings("{\"option\":256}", prompt.entries.items[0].answer.?);
}

test "question prompt freeform slot follows more than 256 options" {
    const alloc = std.testing.allocator;
    var prompt: QuestionPrompt = .{};
    defer prompt.deinit(alloc);
    const options = [_]types.QuestionOption{.{ .label = "Action" }} ** 257;
    const entry: types.QuestionBatchEntry = .{ .question = "Enter a value", .options = &options, .submission = .input };
    try prompt.syncChoicesFrom(alloc, &.{entry});
    try std.testing.expectEqual(@as(usize, options.len), prompt.freeformCursorView().?.choice_index);
    try std.testing.expectEqual(QuestionInputEvent.redraw, try prompt.apply(alloc, .{ .insert_ascii = 'x' }));
    try std.testing.expectEqual(QuestionInputEvent.all_decided, try prompt.apply(alloc, .submit));
    try std.testing.expectEqual(@as(?usize, options.len), prompt.entries.items[0].confirmed_choice_index);
    try std.testing.expectEqualStrings("{\"value\":\"x\"}", prompt.entries.items[0].answer.?);

    prompt.resetAfterSubmission(alloc);
    try prompt.syncFrom(alloc, &.{.{ .question = "Choose or enter a value", .options = &options }});
    try std.testing.expectEqual(QuestionInputEvent.redraw, try prompt.apply(alloc, .{ .move_choice = .previous }));
    try std.testing.expectEqual(@as(usize, options.len), prompt.freeformCursorView().?.choice_index);
    try std.testing.expectEqual(QuestionInputEvent.redraw, try prompt.apply(alloc, .{ .insert_ascii = 'y' }));
    try std.testing.expectEqual(QuestionInputEvent.all_decided, try prompt.apply(alloc, .submit));
    try std.testing.expectEqual(@as(?usize, options.len), prompt.entries.items[0].confirmed_choice_index);
    try std.testing.expectEqualStrings("y", prompt.entries.items[0].answer.?);
}

test "question prompt cycles revisits and answers more than 256 questions" {
    const alloc = std.testing.allocator;
    var prompt: QuestionPrompt = .{};
    defer prompt.deinit(alloc);
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Continue?", .options = &.{.{ .label = "Yes" }} }} ** 258;
    try prompt.syncChoicesFrom(alloc, &entries);
    try std.testing.expectEqual(entries.len, prompt.projection().?.entry_count);
    for (1..entries.len) |index| {
        try std.testing.expectEqual(QuestionInputEvent.redraw, try prompt.apply(alloc, .next_entry));
        try std.testing.expectEqual(index, prompt.current_index);
    }
    try std.testing.expectEqual(QuestionInputEvent.redraw, prompt.retreatToPrevious());
    try std.testing.expectEqual(@as(usize, 256), prompt.current_index);
    try std.testing.expectEqual(QuestionInputEvent.redraw, try prompt.apply(alloc, .next_entry));
    try std.testing.expectEqual(QuestionInputEvent.redraw, try prompt.apply(alloc, .next_entry));
    try std.testing.expectEqual(@as(usize, 0), prompt.current_index);

    for (0..entries.len) |index| {
        try std.testing.expectEqual(index, prompt.projection().?.current_index);
        const event = try prompt.apply(alloc, .submit);
        if (index + 1 < entries.len) {
            switch (event) {
                .decision => |answered_index| try std.testing.expectEqual(index, answered_index),
                else => return error.TestUnexpectedResult,
            }
            try std.testing.expectEqual(index + 1, prompt.current_index);
        } else {
            try std.testing.expectEqual(QuestionInputEvent.all_decided, event);
        }
        try std.testing.expectEqualStrings("Yes", prompt.entries.items[index].answer.?);
    }
    try std.testing.expectEqual(entries.len, prompt.current_index);
    try std.testing.expect(prompt.projection().?.current_entry == null);
}

test "question freeform applies word and logical line deletions" {
    var prompt = QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncTestQuestion(&prompt);
    prompt.moveChoice(.previous);

    try std.testing.expectEqual(
        FreeformInsertResult.inserted,
        try prompt.insertFreeformSlice(std.testing.allocator, "alpha beta", 64),
    );
    prompt.freeformDeleteWhitespaceDelimitedWordLeft();
    try std.testing.expectEqualStrings("alpha ", prompt.entries.items[0].freeform_buffer.items);
    try std.testing.expectEqual(@as(usize, 6), prompt.entries.items[0].freeform_cursor);

    prompt.freeformDeleteWordLeft();
    try std.testing.expectEqualStrings("", prompt.entries.items[0].freeform_buffer.items);
    try std.testing.expectEqual(@as(usize, 0), prompt.entries.items[0].freeform_cursor);

    try std.testing.expectEqual(
        FreeformInsertResult.inserted,
        try prompt.insertFreeformSlice(std.testing.allocator, "one two\nthree four", 64),
    );
    prompt.freeformCursorHome();
    prompt.freeformDeleteWordRight();
    try std.testing.expectEqualStrings("two\nthree four", prompt.entries.items[0].freeform_buffer.items);

    prompt.freeformCursorEnd();
    prompt.freeformCursorWordLeft();
    prompt.freeformDeleteToLineStart();
    try std.testing.expectEqualStrings("two\nfour", prompt.entries.items[0].freeform_buffer.items);
    try std.testing.expectEqual(@as(usize, "two\n".len), prompt.entries.items[0].freeform_cursor);

    prompt.freeformDeleteToLineEnd();
    try std.testing.expectEqualStrings("two\n", prompt.entries.items[0].freeform_buffer.items);

    prompt.clearFreeformDraft("test_cleanup");
    try std.testing.expectEqual(
        FreeformInsertResult.inserted,
        try prompt.insertFreeformSlice(std.testing.allocator, "alpha\nbeta", 64),
    );
    prompt.freeformCursorHome();
    prompt.freeformCursorWordRight();
    prompt.freeformDeleteToLineEnd();
    try std.testing.expectEqualStrings("alphabeta", prompt.entries.items[0].freeform_buffer.items);
    try std.testing.expectEqual(@as(usize, "alpha".len), prompt.entries.items[0].freeform_cursor);

    prompt.clearFreeformDraft("test_cleanup");
    try std.testing.expectEqual(
        FreeformInsertResult.inserted,
        try prompt.insertFreeformSlice(std.testing.allocator, "one e\u{301}lan 🙂", 64),
    );
    prompt.freeformDeleteWordLeft();
    try std.testing.expectEqualStrings("one e\u{301}lan ", prompt.entries.items[0].freeform_buffer.items);
    prompt.freeformDeleteWordLeft();
    try std.testing.expectEqualStrings("one ", prompt.entries.items[0].freeform_buffer.items);
}

test "question freeform edits graphemes with cursor actions" {
    var prompt = QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncTestQuestion(&prompt);

    prompt.entries.items[0].choice_index = prompt.entries.items[0].options.items.len - 1;
    try std.testing.expectEqual(FreeformInsertResult.inserted, try prompt.insertFreeformSlice(std.testing.allocator, "A🙂B", 64));
    prompt.freeformCursorLeft();
    prompt.freeformCursorLeft();
    try std.testing.expectEqual(@as(usize, 1), prompt.entries.items[0].freeform_cursor);
    prompt.freeformCursorRight();
    try std.testing.expectEqual(@as(usize, 5), prompt.entries.items[0].freeform_cursor);
    try std.testing.expectEqual(QuestionInputEvent.redraw, try prompt.apply(std.testing.allocator, .backspace));
    try std.testing.expectEqualStrings("AB", prompt.entries.items[0].freeform_buffer.items);
    try std.testing.expectEqual(@as(usize, 1), prompt.entries.items[0].freeform_cursor);

    prompt.entries.items[0].freeform_buffer.clearRetainingCapacity();
    prompt.entries.items[0].freeform_cursor = 0;
    try std.testing.expectEqual(
        FreeformInsertResult.inserted,
        try prompt.insertFreeformSlice(std.testing.allocator, "alpha beta 👨‍👩‍👧‍👦", 128),
    );
    prompt.freeformCursorWordLeft();
    try std.testing.expectEqual(@as(usize, "alpha beta ".len), prompt.entries.items[0].freeform_cursor);
    prompt.freeformDeleteNext();
    try std.testing.expectEqualStrings("alpha beta ", prompt.entries.items[0].freeform_buffer.items);
    prompt.freeformCursorHome();
    try std.testing.expectEqual(@as(usize, 0), prompt.entries.items[0].freeform_cursor);
    prompt.freeformCursorWordRight();
    try std.testing.expectEqual(@as(usize, "alpha".len), prompt.entries.items[0].freeform_cursor);
    prompt.freeformCursorEnd();
    try std.testing.expectEqual(prompt.entries.items[0].freeform_buffer.items.len, prompt.entries.items[0].freeform_cursor);
}

test "question freeform rejects non-printable and over-limit input without changing its draft" {
    var prompt = QuestionPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try syncTestQuestion(&prompt);

    prompt.moveChoice(.previous);
    try std.testing.expectEqual(
        QuestionInputEvent.none,
        try prompt.apply(std.testing.allocator, .{ .insert_ascii = 0x1f }),
    );
    try std.testing.expectEqual(
        QuestionInputEvent.none,
        try prompt.apply(std.testing.allocator, .{ .insert_ascii = 0x7f }),
    );
    try std.testing.expectEqualStrings("", prompt.entries.items[0].freeform_buffer.items);
    try std.testing.expectEqual(
        QuestionInputEvent.redraw,
        try prompt.applyBounded(std.testing.allocator, .{ .insert_ascii = 'a' }, 1),
    );
    try std.testing.expectEqual(
        QuestionInputEvent.limit_exceeded,
        try prompt.applyBounded(std.testing.allocator, .{ .insert_ascii = 'b' }, 1),
    );
    try std.testing.expectEqual(
        FreeformInsertResult.limit_exceeded,
        try prompt.insertFreeformSlice(std.testing.allocator, "é", 2),
    );
    try std.testing.expectEqualStrings("a", prompt.entries.items[0].freeform_buffer.items);
    try std.testing.expectEqual(@as(usize, 1), prompt.entries.items[0].freeform_cursor);
    try std.testing.expect(prompt.isFreeformSelected());
}

test "compact submission keeps input distinct from actions and choice prompts closed" {
    const alloc = std.testing.allocator;
    var prompt: QuestionPrompt = .{};
    defer prompt.deinit(alloc);
    const actions = [_]types.QuestionOption{ .{ .label = "Decline" }, .{ .label = "Cancel" } };
    const entry = types.QuestionBatchEntry{ .question = "Enter submits", .options = &actions, .submission = .input };
    try prompt.syncFrom(alloc, &.{entry});
    try std.testing.expect(prompt.isFreeformSelected());
    for ("Decline") |byte| _ = try prompt.apply(alloc, .{ .insert_ascii = byte });
    // Refresh must preserve the draft and its submission contract.
    try prompt.syncFrom(alloc, &.{entry});
    try std.testing.expectEqual(.all_decided, try prompt.apply(alloc, .submit));
    try std.testing.expectEqualStrings("{\"value\":\"Decline\"}", prompt.entries.items[0].answer.?);
    prompt.resetAfterSubmission(alloc);
    try prompt.syncFrom(alloc, &.{entry});
    prompt.moveChoice(.next);
    try std.testing.expectEqual(.all_decided, try prompt.apply(alloc, .submit));
    try std.testing.expectEqualStrings("{\"option\":0}", prompt.entries.items[0].answer.?);
    prompt.resetAfterSubmission(alloc);
    try prompt.syncFrom(alloc, &.{.{ .question = "Choose", .options = &actions, .submission = .choice }});
    try std.testing.expectEqual(@as(usize, 2), prompt.entries.items[0].options.items.len);
    try std.testing.expect(!prompt.isFreeformSelected());
    try std.testing.expectEqual(.all_decided, try prompt.apply(alloc, .submit));
    try std.testing.expectEqualStrings("{\"option\":0}", prompt.entries.items[0].answer.?);
}
