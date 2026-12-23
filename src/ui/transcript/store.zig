// Host contract:
// - fields: transcript, entries, next_entry_id, last_rendered_cols,
//   transcript_cache_origin_untrimmed,
//   max_transcript_bytes,
//   folded_command_blocks, command_output_blocks, command_output_display,
//   tool_details,
//   full_transcript, replaceable_last_line, replaceable_start,
//   replaceable_row, transcript_band_dirty, layout, cursor_row, cursor_col,
//   owned_top_row, viewport_top_row, pending_scroll_compact,
//   has_painted_transcript, last_viewport_selection,
//   last_visible_transcript_top_row, last_visible_transcript_start_line,
//   last_visible_transcript_partial_skip_rows, last_visible_transcript_split_active,
//   last_visible_transcript_split_prefix_lines,
//   last_visible_transcript_split_suffix_start_line
// - methods: assertCanMutateTranscript, advanceCursor, invalidateTranscriptAnchor,
//   recomputeCursorFromTranscript, writeTranscriptBytes,
//   writeTranscriptClassified

const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const telemetry = @import("../../core/telemetry/telemetry.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const io_mod = @import("../../core/shared/io.zig");
const types = @import("../../core/shared/types.zig");
const command_output_content = @import("../../core/tooling/command_output_content.zig");
const command_output_runtime = @import("command_output_runtime.zig");
const render_engine = @import("../render_engine.zig");
const assistant_wrap = @import("../render_engine/assistant_wrap.zig");
const source_preparation = @import("source_preparation.zig");
const build_checkpoint = @import("../render_engine/build_checkpoint.zig");
const user_message_card = @import("../assistant/user_message_card.zig");
const input_visual_layout = @import("../input/visual_layout.zig");
const motion = @import("../motion.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;
const transcript_blocks = render_engine.transcript_blocks;
const assistant_presentation = @import("../../core/agent/assistant_presentation.zig");

const AssistantTurnSegments = transcript_blocks.AssistantTurnSegments;
const RawEntryClass = transcript_blocks.RawEntryClass;
const Styles = transcript_blocks.Styles;
const ToolDetailRecord = transcript_blocks.ToolDetailRecord;
const TranscriptEntry = transcript_blocks.TranscriptEntry;
const SkillTokenSpan = input_visual_layout.SkillTokenSpan;

pub const TranscriptSourceRewriteMode = enum {
    strict,
    preserve_same_epoch,
};

pub const LifecycleEntryUpdate = struct {
    entry_id: u32,
    bytes: []const u8,
    /// Marks `bytes` as host lifecycle prose rather than the tool's own status.
    host_lifecycle_status: bool = false,
};

pub fn entryTurnMetadata(self: anytype) ?transcript_blocks.EntryTurnMetadata {
    return self.transcript_turn;
}

pub fn beginTranscriptTurn(self: anytype, turn_id: ?u64, started_at_ms: ?i64) void {
    if (turn_id) |id| {
        if (self.transcript_turn) |active| {
            if (active.turn_id == id) return;
        }
    }
    self.transcript_turn = .{
        .ordinal = self.next_transcript_turn_ordinal,
        .turn_id = turn_id,
        .first_entry_id = self.next_entry_id,
        .started_at_ms = if (started_at_ms) |timestamp| if (timestamp > 0) timestamp else null else null,
    };
    self.next_transcript_turn_ordinal +%= 1;
}

/// Closing metadata is scalar state, not a second copy of the checklist.
pub fn finishTranscriptTurn(self: anytype, checklist: ?types.TurnChecklist, duration_ms: ?u64) void {
    const active = self.transcript_turn orelse return;
    var completed = active;
    completed.duration_ms = duration_ms;
    if (checklist) |value| {
        var outcome: transcript_blocks.TurnChecklistOutcome = .{ .total = value.steps.len };
        for (value.steps) |step| switch (step.state) {
            .done => outcome.done += 1,
            .failed => outcome.failed += 1,
            .pending, .active => outcome.pending += 1,
        };
        completed.checklist = outcome;
    }
    var first_changed: ?u32 = null;
    for (self.entries.items) |*entry| {
        const metadata = entry.turnMetadata() orelse continue;
        if (metadata.ordinal != active.ordinal) continue;
        entry.setTurnMetadata(completed);
        if (first_changed == null) first_changed = entry.id();
    }
    if (first_changed) |entry_id| requestTranscriptPaintFrom(self, entry_id);
    self.transcript_turn = null;
}

test "failed turn entry admission does not lose first-entry completion metadata" {
    const alloc = std.testing.allocator;
    var runtime: @import("runtime.zig").TranscriptRuntime = .{ .stdout_file = std.Io.File.stdout() };
    defer runtime.deinit(alloc);
    runtime.beginTranscriptTurn(74, 300);
    var bytes: [0]u8 = .{};
    var failing = std.heap.FixedBufferAllocator.init(&bytes);
    try std.testing.expectError(error.OutOfMemory, runtime.appendAssistantTurnEntry(failing.allocator()));
    try std.testing.expectEqual(@as(u32, 1), runtime.next_entry_id);
    const first_id = try runtime.appendAssistantTurnEntry(alloc);
    runtime.finishTranscriptTurn(null, 500);
    const metadata = runtime.entries.items[0].turnMetadata().?;
    try std.testing.expectEqual(first_id, metadata.first_entry_id);
    try std.testing.expectEqual(@as(?u64, 500), metadata.duration_ms);
}

noinline fn requestTranscriptPaint(self: anytype) void {
    self.markTranscriptContentDirty();
}

noinline fn requestTranscriptPaintFrom(self: anytype, entry_id: u32) void {
    self.markTranscriptContentDirtyFrom(entry_id);
}

fn reconcileTranscriptAnchorAfterSourceChange(
    self: anytype,
    force_rebase: bool,
    reason: []const u8,
    mode: TranscriptSourceRewriteMode,
) void {
    reconcileTranscriptAnchorAfterSourceChangeUsingSource(
        self,
        self.transcript.items,
        force_rebase,
        reason,
        mode,
    );
}

fn reconcileTranscriptAnchorAfterSourceChangeUsingSource(
    self: anytype,
    reconciliation_source: []const u8,
    force_rebase: bool,
    reason: []const u8,
    mode: TranscriptSourceRewriteMode,
) void {
    self.reconcileTranscriptCommitSourceWithRewriteMode(
        reconciliation_source,
        force_rebase,
        reason,
        mode,
    );
}

/// Preserve an already committed prefix while an owner-level detached build
/// replaces the transcript state. The complete source is used only for
/// reconciliation; retained entries remain authoritative after publication.
pub fn reconcileDetachedInstallSource(
    self: anytype,
    source: []const u8,
) void {
    if (self.committedRetentionIdentity()) |identity| {
        if (identity.publication_entries.len > 0 or self.fullTranscriptActive()) self.resetTranscriptAnchor("resume_projection_install");
    }
    reconcileTranscriptAnchorAfterSourceChangeUsingSource(
        self,
        source,
        false,
        "resume_projection_install",
        .strict,
    );
}

pub fn initBacking(self: anytype, alloc: Allocator) !void {
    try self.transcript.ensureTotalCapacity(alloc, self.max_transcript_bytes);
}

pub fn ensurePaintReservation(self: anytype, alloc: Allocator) !void {
    try self.transcript.ensureTotalCapacity(alloc, self.max_transcript_bytes);
}

pub fn rebuildTranscriptFromRendered(self: anytype, alloc: Allocator, bytes: []const u8, label: []const u8) !void {
    const start = cappedTailStart(bytes, self.max_transcript_bytes);
    try self.transcript.ensureTotalCapacity(alloc, bytes.len - start);
    self.transcript_cache_origin_untrimmed = false;
    self.transcript.clearRetainingCapacity();
    if (start > 0) {
        telemetry.log(.debug, "transcript_cap", .{}, "{s} trimmed {d} leading bytes (bytes.len={d} cap={d})", .{ label, start, bytes.len, self.max_transcript_bytes });
    }
    self.transcript.appendSliceAssumeCapacity(bytes[start..]);
    self.transcript_cache_origin_untrimmed = start == 0;
    self.last_rendered_cols = if (self.layout.cols > 0) self.layout.cols else 80;
}

pub fn retainedStructuredBytes(self: anytype) usize {
    var total: usize = 0;
    for (self.entries.items) |entry| total += entryRetainedBytes(entry);
    for (self.folded_command_blocks.items) |block| total += command_output_runtime.foldedBlockRetainedBytes(block);
    for (self.command_output_blocks.items) |block| total += command_output_runtime.commandOutputBlockRetainedBytes(block);
    for (self.tool_details.items) |detail| total +|= toolDetailRetainedBytes(detail);
    return total;
}

/// Owned live-record payloads; snapshot accounting adds the record itself.
pub fn toolDetailRetainedBytes(detail: ToolDetailRecord) usize {
    return detail.retainedPayloadBytes();
}

fn entryRetainedBytes(entry: TranscriptEntry) usize {
    return switch (entry) {
        .raw_bytes => |e| e.bytes.len,
        .semantic_notice => |e| e.topic.len +| transcript_blocks.noticeBodyRetainedBytes(e.body),
        .user_turn => |e| blk: {
            var total = e.turn.text.len;
            if (e.turn.correction) |correction| total += types.promptCorrectionRetainedBytes(correction);
            for (e.turn.images) |img| {
                total += img.path.len;
                total += img.media_type.len;
            }
            for (e.skill_tokens) |token| {
                total += token.name.len;
                total += token.path.len;
            }
            break :blk total;
        },
        .assistant_turn => |e| e.segments.text.items.len,
        .assistant_table => |e| tableRetainedBytes(e.table),
        .assistant_code_block => |e| e.block.language.len + e.block.code.len,
        .assistant_thematic_rule => 0,
        .turn_outline => |e| blk: {
            var total = e.checklist.goal.len;
            for (e.checklist.steps) |step| total += step.key.len + step.label.len;
            break :blk total;
        },
        .visual_card => |e| e.block_json.len,
    };
}

pub fn entrySnapshotRetainedBytes(entry: TranscriptEntry) usize {
    return @sizeOf(TranscriptEntry) +| entryRetainedBytes(entry);
}

test "structured retention drops orphan tool payloads without evicting retained entries" {
    const alloc = std.testing.allocator;
    const Runtime = @import("runtime.zig").TranscriptRuntime;
    var runtime = Runtime{ .stdout_file = std.Io.File.stdout(), .layout = .{ .cols = 40, .rows = 12, .content_bottom = 8, .divider_top_row = 9, .input_row = 10, .divider_bottom_row = 11, .hint_row = 12 } };
    defer runtime.deinit(alloc);

    const text = "Retained answer\n";
    const entry_id = try runtime.appendRawTranscriptEntryClassified(alloc, text, .unknown_raw);
    try runtime.tool_details.ensureUnusedCapacity(alloc, 1);
    runtime.tool_details.appendAssumeCapacity(try cloneToolDetailForSnapshot(alloc, .{
        .entry_id = entry_id + 1,
        .tool_name = @constCast("read_file"),
        .result = @constCast("orphan result" ** 64),
    }));

    try std.testing.expect(try runtime.enforceStructuredRetentionAndReport(alloc, null));
    try std.testing.expectEqual(@as(usize, 1), runtime.entries.items.len);
    try std.testing.expectEqual(entry_id, runtime.entries.items[0].id());
    try std.testing.expectEqualStrings(text, runtime.entries.items[0].raw_bytes.bytes);
    try std.testing.expectEqual(@as(usize, 0), runtime.tool_details.items.len);
    try std.testing.expectEqual(text.len, retainedStructuredBytes(&runtime));
    try std.testing.expect(!try runtime.enforceStructuredRetentionAndReport(alloc, null));
}

test "cloneToolDetailForSnapshot preserves compressed payloads and retention never evicts large live entries" {
    const alloc = std.testing.allocator;
    const Runtime = @import("runtime.zig").TranscriptRuntime;
    var runtime = Runtime{ .stdout_file = std.Io.File.stdout(), .layout = .{ .cols = 80, .rows = 24, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 } };
    defer runtime.deinit(alloc);

    const first_entry_id = try runtime.appendRawTranscriptEntryClassified(alloc, "Compressed tool\n", .tool_status);
    const second_entry_id = try runtime.appendRawTranscriptEntryClassified(alloc, "Uncompressed large tool\n", .tool_status);

    const large_args = "argument line for lossless compression verification\n" ** 160;
    const large_result = "result line for lossless compression verification\n" ** 160;
    try std.testing.expect(large_args.len > 4 * 1024);
    try std.testing.expect(large_result.len > 4 * 1024);
    const large_command_output = "command output line for lossless compression verification\n" ** 160;
    try std.testing.expect(large_command_output.len > 4 * 1024);

    var source_detail: ToolDetailRecord = .{
        .entry_id = first_entry_id,
        .tool_name = try alloc.dupe(u8, "write_file"),
        .arguments_json = try alloc.dupe(u8, large_args),
        .result = try alloc.dupe(u8, large_result),
        .command_output_text = try alloc.dupe(u8, large_command_output),
    };
    defer source_detail.deinit(alloc);
    source_detail.compressColdPayloads(alloc);
    try std.testing.expect(source_detail.arguments_json == null);
    try std.testing.expect(source_detail.compressed_arguments != null);
    try std.testing.expect(source_detail.result == null);
    try std.testing.expect(source_detail.compressed_result != null);
    try std.testing.expect(source_detail.hasArguments());
    try std.testing.expect(source_detail.hasResult());
    try std.testing.expect(source_detail.command_output_text == null);
    try std.testing.expect(source_detail.compressed_command_output_text != null);
    try std.testing.expect(source_detail.hasCommandOutputText());
    try std.testing.expect(source_detail.retainedPayloadBytes() < 4 * 1024);

    const cloned_compressed = try cloneToolDetailForSnapshot(alloc, source_detail);
    try runtime.tool_details.append(alloc, cloned_compressed);
    const stored_compressed = runtime.toolDetailForEntry(first_entry_id).?;
    try std.testing.expect(stored_compressed.arguments_json == null);
    try std.testing.expect(stored_compressed.compressed_arguments != null);
    try std.testing.expect(stored_compressed.result == null);
    try std.testing.expect(stored_compressed.compressed_result != null);
    try std.testing.expect(stored_compressed.command_output_text == null);
    try std.testing.expect(stored_compressed.compressed_command_output_text != null);
    try std.testing.expectEqual(source_detail.retainedPayloadBytes(), toolDetailRetainedBytes(stored_compressed.*));

    const loaded_args = (try stored_compressed.loadArguments(alloc)).?;
    defer loaded_args.deinit(alloc);
    try std.testing.expect(loaded_args.owned);
    try std.testing.expectEqualStrings(large_args, loaded_args.bytes);

    const loaded_result = (try stored_compressed.loadResult(alloc)).?;
    defer loaded_result.deinit(alloc);
    try std.testing.expect(loaded_result.owned);
    try std.testing.expectEqualStrings(large_result, loaded_result.bytes);

    const loaded_cmd = (try stored_compressed.loadCommandOutputText(alloc)).?;
    defer loaded_cmd.deinit(alloc);
    try std.testing.expect(loaded_cmd.owned);
    try std.testing.expectEqualStrings(large_command_output, loaded_cmd.bytes);

    const uncompressed_large = try alloc.alloc(u8, 1024 * 1024 + 64);
    defer alloc.free(uncompressed_large);
    @memset(uncompressed_large, 'a');
    try runtime.tool_details.append(alloc, try cloneToolDetailForSnapshot(alloc, .{
        .entry_id = second_entry_id,
        .tool_name = @constCast("read_file"),
        .result = uncompressed_large,
    }));
    try std.testing.expect(retainedStructuredBytes(&runtime) > 1024 * 1024);

    try std.testing.expect(!try runtime.enforceStructuredRetentionAndReport(alloc, null));
    try std.testing.expectEqual(@as(usize, 2), runtime.entries.items.len);
    try std.testing.expectEqual(first_entry_id, runtime.entries.items[0].id());
    try std.testing.expectEqual(second_entry_id, runtime.entries.items[1].id());
    try std.testing.expectEqual(@as(usize, 2), runtime.tool_details.items.len);
    try std.testing.expect(runtime.toolDetailForEntry(first_entry_id) != null);
    try std.testing.expectEqualStrings(uncompressed_large, runtime.toolDetailForEntry(second_entry_id).?.result.?);
}

fn dupeSkillTokenSpans(alloc: Allocator, skill_tokens: []const SkillTokenSpan) ![]SkillTokenSpan {
    if (skill_tokens.len == 0) return &.{};
    const copy = try alloc.alloc(SkillTokenSpan, skill_tokens.len);
    var filled: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < filled) : (i += 1) {
            mem_utils.free(alloc, @constCast(copy[i].name));
            mem_utils.free(alloc, @constCast(copy[i].path));
        }
        mem_utils.free(alloc, copy);
    }
    while (filled < skill_tokens.len) : (filled += 1) {
        const name = try mem_utils.dupe(alloc, skill_tokens[filled].name);
        errdefer mem_utils.free(alloc, name);
        copy[filled] = .{
            .raw_start = skill_tokens[filled].raw_start,
            .raw_end = skill_tokens[filled].raw_end,
            .name = name,
            .path = try mem_utils.dupe(alloc, skill_tokens[filled].path),
            .display_source = skill_tokens[filled].display_source,
            .owns_trailing_separator = skill_tokens[filled].owns_trailing_separator,
            .path_selected = skill_tokens[filled].path_selected,
            .selection_order = skill_tokens[filled].selection_order,
        };
    }
    return copy;
}

fn freeSkillTokenSpans(alloc: Allocator, skill_tokens: []SkillTokenSpan) void {
    for (skill_tokens) |token| {
        mem_utils.free(alloc, @constCast(token.name));
        mem_utils.free(alloc, @constCast(token.path));
    }
    if (skill_tokens.len > 0) mem_utils.free(alloc, skill_tokens);
}

fn tableRetainedBytes(table: assistant_presentation.TablePayload) usize {
    var total: usize = table.alignments.len * @sizeOf(assistant_presentation.TableColumnAlign);
    for (table.rows) |row| {
        for (row.cells) |cell| total += cell.len;
    }
    return total;
}

pub fn replaceableEntryId(self: anytype) ?u32 {
    if (!self.replaceable_last_line or self.entries.items.len == 0) return null;
    const tail = self.entries.items[self.entries.items.len - 1];
    return switch (tail) {
        .raw_bytes => |e| e.id,
        else => null,
    };
}

pub fn isLifecyclePinned(self: anytype, entry_id: u32) bool {
    for (self.entries.items) |entry| {
        if (entry != .raw_bytes or entry.raw_bytes.id != entry_id) continue;
        return entry.raw_bytes.lifecycle_pinned;
    }
    return false;
}

pub fn toolStatusEntryLabel(self: anytype, entry_id: u32) ?[]const u8 {
    for (self.entries.items) |entry| {
        if (entry != .raw_bytes or entry.raw_bytes.id != entry_id) continue;
        return std.mem.trimEnd(u8, entry.raw_bytes.bytes, "\r\n");
    }
    return null;
}

pub fn lifecyclePinCount(self: anytype) usize {
    var count: usize = 0;
    for (self.entries.items) |entry| {
        if (entry == .raw_bytes and entry.raw_bytes.lifecycle_pinned) count += 1;
    }
    return count;
}

pub const EntryIdSet = std.AutoHashMapUnmanaged(u32, void);

fn rebuildEntryIdSet(self: anytype, alloc: Allocator, entry_ids: *EntryIdSet) !void {
    entry_ids.clearRetainingCapacity();
    for (self.entries.items) |entry| {
        try entry_ids.put(alloc, entry.id(), {});
    }
}

fn pruneOrphanedFoldedCommandBlocks(
    self: anytype,
    alloc: Allocator,
    entry_ids: *const EntryIdSet,
) bool {
    var changed = false;
    var write_index: usize = 0;
    const prev_open = self.command_output_display.open_block;
    var next_open: ?usize = prev_open;
    for (self.folded_command_blocks.items, 0..) |*block, read_index| {
        const orphaned = if (block.summary_entry_id) |id| !entry_ids.contains(id) else false;
        if (orphaned) {
            block.deinit(alloc);
            if (prev_open) |open| {
                if (open == read_index) next_open = null;
            }
            changed = true;
            continue;
        }
        if (prev_open) |open| {
            if (open == read_index) next_open = write_index;
        }
        if (write_index != read_index) {
            self.folded_command_blocks.items[write_index] = block.*;
        }
        write_index += 1;
    }
    self.folded_command_blocks.items.len = write_index;
    self.command_output_display.open_block = next_open;
    return changed;
}

fn firstExistingCommandOutputSourceEntryId(
    entry_ids: *const EntryIdSet,
    block: command_output_runtime.CommandOutputBlock,
) ?u32 {
    for (block.source_entry_ids.items) |entry_id| {
        if (entry_ids.contains(entry_id)) return entry_id;
    }
    return null;
}

fn retargetCommandOutputDetails(self: anytype, old_entry_id: u32, new_entry_id: u32) void {
    for (self.tool_details.items) |*detail| {
        if (detail.command_output_entry_id == old_entry_id) {
            detail.command_output_entry_id = new_entry_id;
        }
    }
}

fn pruneOrphanedCommandOutputBlocks(
    self: anytype,
    alloc: Allocator,
    entry_ids: *const EntryIdSet,
) bool {
    var changed = false;
    var write_index: usize = 0;
    const prev_open = self.command_output_display.open_command_block;
    var next_open: ?usize = prev_open;
    for (self.command_output_blocks.items, 0..) |*block, read_index| {
        const is_open = prev_open != null and prev_open.? == read_index;
        var keep = true;
        if (block.live_entry_ids.items.len == 0 and !is_open) {
            if (block.entry_id) |id| {
                if (!entry_ids.contains(id)) {
                    if (firstExistingCommandOutputSourceEntryId(entry_ids, block.*)) |replacement| {
                        block.entry_id = replacement;
                        retargetCommandOutputDetails(self, id, replacement);
                        changed = true;
                    } else {
                        keep = false;
                    }
                }
            } else {
                if (firstExistingCommandOutputSourceEntryId(entry_ids, block.*)) |replacement| {
                    block.entry_id = replacement;
                    changed = true;
                } else {
                    keep = false;
                }
            }
        }
        if (!keep) {
            block.deinit(alloc);
            changed = true;
            continue;
        }
        if (is_open) next_open = write_index;
        if (write_index != read_index) {
            self.command_output_blocks.items[write_index] = block.*;
        }
        write_index += 1;
    }
    self.command_output_blocks.items.len = write_index;
    self.command_output_display.open_command_block = next_open;
    return changed;
}

pub const RetentionPrefixTrim = struct {
    entry_id: u32,
    bytes: usize,
};

fn trimEntryRetainedBytes(alloc: Allocator, entry: *TranscriptEntry, target: usize) !?usize {
    switch (entry.*) {
        .raw_bytes => |*e| {
            if (e.bytes.len <= target) return null;
            const start = retainedTextStart(e.bytes, target);
            const retained = try mem_utils.dupe(alloc, e.bytes[start..]);
            mem_utils.free(alloc, e.bytes);
            e.bytes = retained;
            return start;
        },
        .assistant_turn => |*e| {
            if (e.segments.text.items.len <= target) return null;
            const start = retainedTextStart(e.segments.text.items, target);
            const remaining = e.segments.text.items.len - start;
            std.mem.copyForwards(u8, e.segments.text.items[0..remaining], e.segments.text.items[start..]);
            e.segments.text.items.len = remaining;
            return start;
        },
        .assistant_table, .assistant_code_block, .assistant_thematic_rule, .turn_outline, .visual_card => return null,
        .semantic_notice, .user_turn => return null,
    }
}

fn retainedTextStart(bytes: []const u8, target: usize) usize {
    var start = cappedTailStart(bytes, target);
    while (start < bytes.len and bytes[start] & 0xc0 == 0x80) : (start += 1) {}
    return start;
}

test "retention text cuts preserve UTF8 boundaries" {
    const text = "é界abc";
    for (0..text.len + 1) |target| {
        const start = retainedTextStart(text, target);
        try std.testing.expect(text.len - start <= target);
        try std.testing.expect(std.unicode.utf8ValidateSlice(text[start..]));
    }
    try std.testing.expectEqual(@as(usize, 5), retainedTextStart(text, 5));
    try std.testing.expectEqual(@as(usize, 4), retainedTextStart("abc\ndef", 5));
}

test "retention rebase maps a cut inside a wrapped assistant paragraph" {
    const alloc = std.testing.allocator;
    const Runtime = @import("runtime.zig").TranscriptRuntime;
    var runtime = Runtime{ .stdout_file = std.Io.File.stdout(), .layout = .{ .cols = 22, .rows = 12, .content_bottom = 8, .divider_top_row = 9, .input_row = 10, .divider_bottom_row = 11, .hint_row = 12 } };
    defer runtime.deinit(alloc);
    const entry_id = try runtime.appendAssistantTurnEntry(alloc);
    const text = "alpha 界 café repeated words repeated words repeated words repeated words repeated words repeated words repeated words";
    try runtime.lookupAssistantSegments(entry_id).?.text.appendSlice(alloc, text);
    var before = try source_preparation.prepareRetentionSource(&runtime, alloc);
    defer before.deinit(alloc);
    var retained = try cloneRecordedMutationState(&runtime, alloc);
    defer retained.deinit(alloc);
    const removed = (try trimEntryRetainedBytes(alloc, &retained.entries.items[0], text.len - 8)).?;
    var after = try source_preparation.prepareRetentionSource(&retained, alloc);
    defer after.deinit(alloc);
    const old_rows = try assistant_wrap.retentionSourceRows(alloc, text, 22);
    defer alloc.free(old_rows);
    const new_rows = try assistant_wrap.retentionSourceRows(alloc, retained.lookupAssistantSegments(entry_id).?.text.items, 22);
    defer alloc.free(new_rows);
    const entries = [_]source_preparation.RetentionEntryRows{.{ .entry_id = entry_id, .removed_bytes = removed, .before = old_rows, .retained = new_rows }};
    var mapping = try source_preparation.RetentionRebase.init(alloc, &before, &after, &entries);
    defer mapping.deinit(alloc);
    try std.testing.expect(old_rows.len > 4);
    const surviving_byte = old_rows[4] - removed;
    var expected: u32 = 0;
    for (new_rows, 0..) |source_byte, row| {
        if (source_byte > surviving_byte) break;
        expected = @intCast(row);
    }
    try std.testing.expectEqual(expected, mapping.visual(4));
    try std.testing.expectEqual(@as(usize, expected), mapping.line(4));
}

test "retention rebase assistant byte endpoint follows source within rewrapped row" {
    const alloc = std.testing.allocator;
    const Runtime = @import("runtime.zig").TranscriptRuntime;
    for ([_]struct { text: []const u8, marker: []const u8 }{
        .{ .text = "abcdefghijkl", .marker = "g" },
        .{ .text = "ab界cdefghijkl", .marker = "e" },
        .{ .text = "ab\x1b[31mcdefghijkl\x1b[0m", .marker = "g" },
    }) |case| {
        var runtime = Runtime{ .stdout_file = std.Io.File.stdout(), .layout = .{ .cols = 8, .rows = 12, .content_bottom = 8, .divider_top_row = 9, .input_row = 10, .divider_bottom_row = 11, .hint_row = 12 } };
        defer runtime.deinit(alloc);
        const entry_id = try runtime.appendAssistantTurnEntry(alloc);
        try runtime.lookupAssistantSegments(entry_id).?.text.appendSlice(alloc, case.text);
        var before = try source_preparation.prepareRetentionSource(&runtime, alloc);
        defer before.deinit(alloc);
        var retained = try cloneRecordedMutationState(&runtime, alloc);
        defer retained.deinit(alloc);
        const removed = (try trimEntryRetainedBytes(alloc, &retained.entries.items[0], case.text.len - 2)).?;
        var after = try source_preparation.prepareRetentionSource(&retained, alloc);
        defer after.deinit(alloc);
        var old_map = try assistant_wrap.retentionSourceMap(alloc, case.text, 8, true);
        defer old_map.deinit(alloc);
        var new_map = try assistant_wrap.retentionSourceMap(alloc, retained.lookupAssistantSegments(entry_id).?.text.items, 8, true);
        defer new_map.deinit(alloc);
        const entries = [_]source_preparation.RetentionEntryRows{.{ .entry_id = entry_id, .removed_bytes = removed, .before = old_map.rows.items, .retained = new_map.rows.items, .assistant_before = old_map, .assistant_retained = new_map }};
        var mapping = try source_preparation.RetentionRebase.init(alloc, &before, &after, &entries);
        defer mapping.deinit(alloc);
        const old_point = std.mem.find(u8, before.bytes, case.marker).?;
        const new_point = std.mem.find(u8, after.bytes, case.marker).?;
        try std.testing.expectEqual(new_point, mapping.byte(old_point));
        try std.testing.expectEqual(new_point + 1, mapping.byte(old_point + 1));
    }
}

test "retention rebase compact group cutoff follows surviving rows" {
    const alloc = std.testing.allocator;
    const Runtime = @import("runtime.zig").TranscriptRuntime;
    for ([_]usize{ 0, 1 }) |removed_index| {
        var runtime = Runtime{ .stdout_file = std.Io.File.stdout(), .layout = .{ .cols = 60, .rows = 12, .content_bottom = 8, .divider_top_row = 9, .input_row = 10, .divider_bottom_row = 11, .hint_row = 12 } };
        defer runtime.deinit(alloc);
        for ([_][]const u8{ "● first-child\n", "● second-child\n", "● third-child\n" }) |text| {
            _ = try runtime.appendRawTranscriptEntryClassified(alloc, text, .tool_status);
        }
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, "retained context\n", .unknown_raw);
        var before = try source_preparation.prepareRetentionSource(&runtime, alloc);
        defer before.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, before.bytes, "Used 3 other tools") != null);
        var retained = try cloneRecordedMutationState(&runtime, alloc);
        defer retained.deinit(alloc);
        var removed = retained.entries.orderedRemove(removed_index);
        removed.deinit(alloc);
        var after = try source_preparation.prepareRetentionSource(&retained, alloc);
        defer after.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, after.bytes, "Used 2 other tools") != null);
        var mapping = try source_preparation.RetentionRebase.init(alloc, &before, &after, &.{});
        defer mapping.deinit(alloc);
        const old_cut = std.mem.find(u8, before.bytes, "retained context").?;
        const new_cut = std.mem.find(u8, after.bytes, "retained context").?;
        try std.testing.expectEqual(new_cut, mapping.byte(old_cut));
        const old_line = std.mem.count(u8, before.bytes[0..old_cut], "\n");
        const new_line = std.mem.count(u8, after.bytes[0..new_cut], "\n");
        try std.testing.expectEqual(new_line, mapping.line(old_line));
        try std.testing.expectEqual(@as(u32, @intCast(new_line)), mapping.visual(@intCast(old_line)));

        // The folded header belongs to the first call. If that call was
        // pruned, the next visible old identity is the retained context.
        const expected_line = if (removed_index == 0) new_line else 0;
        try std.testing.expectEqual(expected_line, mapping.line(0));
        try std.testing.expectEqual(after.hard_line_starts[expected_line], mapping.byte(0));
        try std.testing.expectEqual(@as(u32, @intCast(expected_line)), mapping.visual(0));
    }
}

pub fn refreshFoldedCommandSummaryIndices(self: anytype, alloc: Allocator) !void {
    const cols: u16 = if (self.layout.cols > 0) self.layout.cols else 80;
    const summary_entry_ids = try alloc.alloc(?u32, self.folded_command_blocks.items.len);
    defer mem_utils.free(alloc, summary_entry_ids);
    for (self.folded_command_blocks.items, summary_entry_ids) |block, *entry_id| {
        entry_id.* = block.summary_entry_id;
    }

    var prepared = try transcript_blocks.renderEntriesForPreparation(
        alloc,
        self.entries.items,
        cols,
        self.command_output_render.styles,
        .{ .folded_summary_entry_ids = summary_entry_ids },
    );
    defer prepared.deinit(alloc);
    for (self.folded_command_blocks.items, prepared.folded_summary_indices) |*block, index| {
        block.summary_transcript_index = index;
        block.compressFoldedLines(alloc);
    }
}

fn refreshReplaceableStateAfterEntriesRebuild(self: anytype) void {
    if (!self.replaceable_last_line) return;
    if (self.entries.items.len == 0) {
        self.replaceable_last_line = false;
        self.replaceable_start = 0;
        return;
    }

    const tail = self.entries.items[self.entries.items.len - 1];
    switch (tail) {
        .raw_bytes => |e| {
            if (e.bytes.len <= self.transcript.items.len) {
                self.replaceable_start = self.transcript.items.len - e.bytes.len;
            } else {
                telemetry.log(.debug, "transcript.replaceable_flip", .{}, "retention: tail_bytes>transcript, tail={d} transcript={d}", .{ e.bytes.len, self.transcript.items.len });
                self.replaceable_last_line = false;
                self.replaceable_start = 0;
            }
        },
        else => {
            telemetry.log(.debug, "transcript.replaceable_flip", .{}, "retention: tail is {s}, entries={d}", .{ @tagName(tail), self.entries.items.len });
            self.replaceable_last_line = false;
            self.replaceable_start = 0;
        },
    }
}

fn rebuildTranscriptCacheFromEntriesMode(
    self: anytype,
    alloc: Allocator,
    label: []const u8,
    mode: TranscriptSourceRewriteMode,
) !void {
    const cols: u16 = if (self.layout.cols > 0) self.layout.cols else 80;
    const fresh = try transcript_blocks.renderEntriesToBytes(
        alloc,
        self.entries.items,
        cols,
        self.command_output_render.styles,
    );
    defer mem_utils.free(alloc, fresh);
    try rebuildTranscriptFromRendered(self, alloc, fresh, label);
    refreshReplaceableStateAfterEntriesRebuild(self);
    reconcileTranscriptAnchorAfterSourceChange(self, false, label, mode);
}

pub fn rebuildTranscriptCacheFromEntries(self: anytype, alloc: Allocator, label: []const u8) !void {
    return rebuildTranscriptCacheFromEntriesMode(self, alloc, label, .strict);
}

pub fn rebuildTranscriptCacheAfterStructuredRewrite(
    self: anytype,
    alloc: Allocator,
    label: []const u8,
) !void {
    return rebuildTranscriptCacheFromEntriesMode(
        self,
        alloc,
        label,
        .preserve_same_epoch,
    );
}

pub fn enforceStructuredRetention(self: anytype, alloc: Allocator, protected_id: ?u32) !void {
    _ = try enforceStructuredRetentionAndReport(self, alloc, protected_id);
}

fn committedFlowPrefix(self: anytype, bytes: []const u8) bool {
    const flow = switch (self.transcript_commit_state) {
        .invalid => return true,
        .stable => |anchor| anchor.flow,
        .recovering => |receipt| receipt.flow,
    };
    return std.mem.startsWith(u8, bytes, flow);
}

fn statusGeometryUnchanged(cols: u16, previous: []const u8, next: []const u8) bool {
    if (cols == 0) return false;
    const measure = @import("../render_engine/transcript_measure.zig");
    var previous_lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, previous, "\r\n"), '\n');
    var next_lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, next, "\r\n"), '\n');
    while (previous_lines.next()) |line| {
        const replacement = next_lines.next() orelse return false;
        if (measure.visualRowsForLine(line, cols) != measure.visualRowsForLine(replacement, cols)) return false;
        const child_cols = @max(@as(u16, 1), cols -| 2);
        if (measure.visualRowsForLine(line, child_cols) != measure.visualRowsForLine(replacement, child_cols)) return false;
    }
    return next_lines.next() == null;
}

fn deferCacheRebuild(self: anytype) bool {
    return if (comptime @hasField(@TypeOf(self.*), "defer_cache_rebuild"))
        self.defer_cache_rebuild
    else
        false;
}

fn hasCommittedRetentionSource(self: anytype) bool {
    const identity = self.committedRetentionIdentity() orelse return false;
    return identity.lines.len > 0 and self.retentionSourceCols() != null;
}

fn pruneOrphanedToolDetails(self: anytype, alloc: Allocator, entry_ids: *const EntryIdSet) bool {
    const previous_count = self.tool_details.items.len;
    self.pruneToolDetailsForRetainedEntries(alloc, entry_ids);
    return previous_count != self.tool_details.items.len;
}

pub fn enforceStructuredRetentionAndReport(
    self: anytype,
    alloc: Allocator,
    protected_id: ?u32,
) !bool {
    _ = protected_id;
    if (self.tool_details.items.len == 0 and
        self.folded_command_blocks.items.len == 0 and
        self.command_output_blocks.items.len == 0)
    {
        return false;
    }

    var entry_ids: EntryIdSet = .empty;
    defer entry_ids.deinit(alloc);
    try rebuildEntryIdSet(self, alloc, &entry_ids);

    var changed = pruneOrphanedToolDetails(self, alloc, &entry_ids);
    if (pruneOrphanedFoldedCommandBlocks(self, alloc, &entry_ids)) changed = true;
    if (pruneOrphanedCommandOutputBlocks(self, alloc, &entry_ids)) changed = true;
    if (changed) _ = pruneOrphanedToolDetails(self, alloc, &entry_ids);

    if (!changed) return false;
    if (!self.defer_cache_rebuild) {
        try self.refreshFoldedCommandSummaryIndices(alloc);
        try rebuildTranscriptCacheAfterStructuredRewrite(self, alloc, "structured retention");
        requestTranscriptPaint(self);
    }
    return true;
}

pub fn clearTranscript(self: anytype, alloc: Allocator) void {
    if (self.replaceable_last_line) {
        telemetry.log(.debug, "transcript.replaceable_flip", .{}, "clearTranscript wipe, entries={d} transcript_bytes={d}", .{ self.entries.items.len, self.transcript.items.len });
    }
    const pin_count = lifecyclePinCount(self);
    if (pin_count > 0) {
        telemetry.log(
            .debug,
            "transcript_retention",
            .{},
            "clearing {d} lifecycle pins with transcript reset",
            .{pin_count},
        );
    }
    self.transcript.clearRetainingCapacity();
    self.transcript_cache_origin_untrimmed = false;
    self.clearFullTranscriptDetails(alloc);
    for (self.entries.items) |*entry| entry.deinit(alloc);
    self.entries.clearRetainingCapacity();
    for (self.folded_command_blocks.items) |*block| block.deinit(alloc);
    self.folded_command_blocks.clearRetainingCapacity();
    for (self.command_output_blocks.items) |*block| block.deinit(alloc);
    self.command_output_blocks.clearRetainingCapacity();
    const owned_top = self.owned_top_row;
    self.cursor_row = owned_top;
    self.cursor_col = 1;
    self.viewport_top_row = owned_top;
    self.pending_scroll_compact = false;
    self.resetTranscriptAnchor("clear_transcript_state");
    self.has_painted_transcript = false;
    self.command_output_display = .{};
    self.replaceable_last_line = false;
    self.replaceable_start = 0;
    self.last_visible_transcript_top_row = owned_top;
    self.last_visible_transcript_start_line = 0;
    self.last_visible_transcript_partial_skip_rows = 0;
    self.last_visible_transcript_split_active = false;
    self.last_visible_transcript_split_prefix_lines = 0;
    self.last_visible_transcript_split_suffix_start_line = 0;
    self.last_viewport_selection = null;
    requestTranscriptPaint(self);
}

pub fn resetVisualEpoch(self: anytype, alloc: Allocator, welcome: []const u8) !void {
    std.debug.assert(welcome.len > 0);
    try self.assertCanMutateTranscript();

    var replacement_entries: std.ArrayList(TranscriptEntry) = .empty;
    errdefer replacement_entries.deinit(alloc);
    try replacement_entries.ensureTotalCapacity(alloc, self.entries.items.len + 1);

    // Staging borrows retained payloads until publication; only the new welcome
    // belongs to this scope on failure.
    const welcome_copy = try mem_utils.dupe(alloc, welcome);
    errdefer mem_utils.free(alloc, welcome_copy);
    var replaced_welcome = false;
    var hidden_count: usize = 0;
    var pinned_count: usize = 0;
    for (self.entries.items) |entry| {
        if (entry == .raw_bytes and entry.raw_bytes.class == .welcome) {
            if (!replaced_welcome) {
                replacement_entries.appendAssumeCapacity(.{ .raw_bytes = .{
                    .id = entry.raw_bytes.id,
                    .created_at_ms = entry.raw_bytes.created_at_ms,
                    .bytes = welcome_copy,
                    .class = .welcome,
                } });
                replaced_welcome = true;
            }
            continue;
        }
        const pinned = switch (entry) {
            .raw_bytes => |raw| raw.lifecycle_pinned,
            .semantic_notice => |notice| notice.pending_replacement,
            else => false,
        };
        var retained = entry;
        if (pinned) {
            pinned_count += 1;
        } else {
            retained.hideInline();
            hidden_count += 1;
        }
        replacement_entries.appendAssumeCapacity(retained);
    }
    if (!replaced_welcome) {
        replacement_entries.appendAssumeCapacity(.{ .raw_bytes = .{
            .id = self.next_entry_id,
            .created_at_ms = io_mod.milliTimestamp(),
            .bytes = welcome_copy,
            .class = .welcome,
        } });
    }

    const cols: u16 = if (self.layout.cols > 0) self.layout.cols else 80;
    const rendered = try transcript_blocks.renderEntriesToBytes(
        alloc,
        replacement_entries.items,
        cols,
        self.command_output_render.styles,
    );
    defer mem_utils.free(alloc, rendered);
    const rendered_start = cappedTailStart(rendered, self.max_transcript_bytes);

    var replacement_transcript: std.ArrayList(u8) = .empty;
    errdefer replacement_transcript.deinit(alloc);
    try replacement_transcript.appendSlice(alloc, rendered[rendered_start..]);

    var old_entries = self.entries;
    self.entries = replacement_entries;
    replacement_entries = .empty;
    var old_transcript = self.transcript;
    self.transcript = replacement_transcript;
    replacement_transcript = .empty;
    self.transcript_cache_origin_untrimmed = rendered_start == 0;

    for (old_entries.items) |*entry| {
        if (entry.* == .raw_bytes and entry.raw_bytes.class == .welcome) entry.deinit(alloc);
    }
    old_entries.deinit(alloc);
    old_transcript.deinit(alloc);
    telemetry.log(
        .debug,
        "transcript.visual_epoch_reset",
        .{},
        "clear display retained={d} hidden={d} pinned={d}",
        .{ self.entries.items.len - 1, hidden_count, pinned_count },
    );

    if (!replaced_welcome) self.next_entry_id +%= 1;
    self.last_rendered_cols = cols;
    self.closeFullTranscriptState();
    self.command_output_display = .{};
    self.replaceable_last_line = false;
    self.replaceable_start = 0;
    self.pending_scroll_compact = false;
    self.has_painted_transcript = false;
    self.last_visible_transcript_top_row = self.owned_top_row;
    self.last_visible_transcript_start_line = 0;
    self.last_visible_transcript_partial_skip_rows = 0;
    self.last_visible_transcript_split_active = false;
    self.last_visible_transcript_split_prefix_lines = 0;
    self.last_visible_transcript_split_suffix_start_line = 0;
    self.last_viewport_selection = null;
    self.recomputeCursorFromTranscript();
    self.resetTranscriptAnchor("visual_epoch_reset");
    requestTranscriptPaint(self);
}

pub fn appendPinnedToolStatusAtomic(
    self: anytype,
    alloc: Allocator,
    text: []const u8,
) !u32 {
    std.debug.assert(text.len > 0);
    try self.assertCanMutateTranscript();

    if (deferCacheRebuild(self)) {
        const owned = try mem_utils.dupe(alloc, text);
        var handed_off = false;
        errdefer if (!handed_off) mem_utils.free(alloc, owned);
        const entry_id = try appendRawBytesEntryClassified(
            self,
            alloc,
            owned,
            .tool_status,
        );
        handed_off = true;
        self.entries.items[self.entries.items.len - 1].raw_bytes.lifecycle_pinned = true;
        return entry_id;
    }

    var shadow = try cloneMutationState(self, alloc);
    var rewrite_trims: std.ArrayList(RetentionPrefixTrim) = .empty;
    defer rewrite_trims.deinit(alloc);
    shadow.retention_prefix_trims = self.retention_prefix_trims orelse &rewrite_trims;
    defer shadow.deinit(alloc);

    const owned = try mem_utils.dupe(alloc, text);
    var handed_off = false;
    errdefer if (!handed_off) mem_utils.free(alloc, owned);
    const entry_id = try appendRawBytesEntryClassified(
        &shadow,
        alloc,
        owned,
        .tool_status,
    );
    handed_off = true;
    const entry_index = rawEntryIndex(&shadow, entry_id).?;
    shadow.entries.items[entry_index].raw_bytes.lifecycle_pinned = true;
    try enforceStructuredRetention(
        &shadow,
        alloc,
        entry_id,
    );
    try rebuildTranscriptCacheFromEntries(
        &shadow,
        alloc,
        "lifecycle entry create",
    );
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);

    try commitAuthoritativeRecordedMutationState(
        self,
        &shadow,
        alloc,
        "atomic_pinned_tool_status_append",
        .preserve_same_epoch,
    );
    return entry_id;
}

fn appendSemanticNoticeEntry(
    self: anytype,
    alloc: Allocator,
    notice: types.SemanticNotice,
    pending_replacement: bool,
) !u32 {
    const owned = try types.dupeSemanticNotice(alloc, notice);
    errdefer types.freeSemanticNotice(alloc, owned);
    const entry_id = self.next_entry_id;
    try self.entries.append(alloc, .{ .semantic_notice = .{
        .id = entry_id,
        .created_at_ms = io_mod.milliTimestamp(),
        .turn_metadata = entryTurnMetadata(self),
        .topic = owned.topic,
        .tone = owned.tone,
        .body = owned.body,
        .visibility = owned.visibility,
        .pending_replacement = pending_replacement,
    } });
    self.next_entry_id +%= 1;
    return entry_id;
}

pub fn appendSemanticNoticeAtomic(
    self: anytype,
    alloc: Allocator,
    notice: types.SemanticNotice,
) !u32 {
    return appendSemanticNoticeAtomicPinned(self, alloc, notice, false);
}

/// Appends a semantic notice the producer intends to replace in place later.
/// The entry carries a pending-replacement pin; replaceSemanticNoticeAtomic
/// requires that pin, and the finished replacement clears it.
pub fn appendReplaceableSemanticNoticeAtomic(
    self: anytype,
    alloc: Allocator,
    notice: types.SemanticNotice,
) !u32 {
    return appendSemanticNoticeAtomicPinned(self, alloc, notice, true);
}

fn appendSemanticNoticeAtomicPinned(
    self: anytype,
    alloc: Allocator,
    notice: types.SemanticNotice,
    pending_replacement: bool,
) !u32 {
    std.debug.assert(!transcript_blocks.noticeBodyIsEmpty(notice.body));
    try self.assertCanMutateTranscript();

    if (deferCacheRebuild(self)) {
        return appendSemanticNoticeEntry(
            self,
            alloc,
            notice,
            pending_replacement,
        );
    }

    var shadow = try cloneMutationState(self, alloc);
    var rewrite_trims: std.ArrayList(RetentionPrefixTrim) = .empty;
    defer rewrite_trims.deinit(alloc);
    shadow.retention_prefix_trims = self.retention_prefix_trims orelse &rewrite_trims;
    defer shadow.deinit(alloc);

    const entry_id = try appendSemanticNoticeEntry(
        &shadow,
        alloc,
        notice,
        pending_replacement,
    );
    try enforceStructuredRetention(
        &shadow,
        alloc,
        entry_id,
    );
    try rebuildTranscriptCacheFromEntries(
        &shadow,
        alloc,
        "semantic notice append",
    );
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);

    try commitAuthoritativeRecordedMutationState(
        self,
        &shadow,
        alloc,
        "atomic_semantic_notice_append",
        .preserve_same_epoch,
    );
    // A fresh error or warning settles its marker like a tool outcome.
    // Resume replay builds notices through ResumeProjection, never here.
    if (notice.tone == .@"error" or notice.tone == .warning) {
        const requests = &self.render_requests;
        if (motion.spec.resolve(.marker_settle, requests.motion_level, requests.color)) |effect| {
            requests.effects.queue(effect, .{ .surface = .transcript_row, .id = entry_id });
        }
    }
    return entry_id;
}

fn semanticNoticeIndex(self: anytype, entry_id: u32) ?usize {
    for (self.entries.items, 0..) |entry, index| {
        if (entry == .semantic_notice and entry.semantic_notice.id == entry_id) return index;
    }
    return null;
}

pub fn replaceSemanticNoticeAtomic(
    self: anytype,
    alloc: Allocator,
    entry_id: u32,
    notice: types.SemanticNotice,
) !bool {
    std.debug.assert(!transcript_blocks.noticeBodyIsEmpty(notice.body));
    const entry_index = semanticNoticeIndex(self, entry_id) orelse return false;
    try self.assertCanMutateTranscript();

    var shadow = try cloneMutationState(self, alloc);
    var rewrite_trims: std.ArrayList(RetentionPrefixTrim) = .empty;
    defer rewrite_trims.deinit(alloc);
    shadow.retention_prefix_trims = self.retention_prefix_trims orelse &rewrite_trims;
    defer shadow.deinit(alloc);
    // In-place replacement requires the producer-owned pin, mirroring the
    // raw-bytes lifecycle pin: an unpinned notice is immutable history and
    // may already be released into terminal scrollback.
    if (!shadow.entries.items[entry_index].semantic_notice.pending_replacement) {
        return error.MissingNoticeReplacementPin;
    }
    const created_at_ms = shadow.entries.items[entry_index].semantic_notice.created_at_ms;
    const owned = try types.dupeSemanticNotice(alloc, notice);
    var handed_off = false;
    errdefer if (!handed_off) types.freeSemanticNotice(alloc, owned);
    var previous = shadow.entries.items[entry_index];
    shadow.entries.items[entry_index] = .{ .semantic_notice = .{
        .id = entry_id,
        .created_at_ms = created_at_ms,
        .inline_hidden = previous.semantic_notice.inline_hidden,
        .topic = owned.topic,
        .tone = owned.tone,
        .body = owned.body,
        .visibility = owned.visibility,
    } };
    handed_off = true;
    previous.deinit(alloc);

    try enforceStructuredRetention(
        &shadow,
        alloc,
        entry_id,
    );
    try rebuildTranscriptCacheFromEntries(
        &shadow,
        alloc,
        "semantic notice replacement",
    );
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);
    try commitAuthoritativeRecordedMutationState(
        self,
        &shadow,
        alloc,
        "atomic_semantic_notice_replacement",
        .preserve_same_epoch,
    );
    return true;
}

pub fn writeRecordedTranscriptClassifiedAtomic(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    text: []const u8,
    class: RawEntryClass,
) !u32 {
    std.debug.assert(text.len > 0);
    try self.assertCanMutateTranscript();

    if (deferCacheRebuild(self)) {
        const owned = try mem_utils.dupe(alloc, text);
        var handed_off = false;
        errdefer if (!handed_off) mem_utils.free(alloc, owned);
        const entry_id = try appendRawBytesEntryClassified(
            self,
            alloc,
            owned,
            class,
        );
        handed_off = true;
        return entry_id;
    }

    var shadow = try cloneRecordedMutationState(self, alloc);
    var rewrite_trims: std.ArrayList(RetentionPrefixTrim) = .empty;
    defer rewrite_trims.deinit(alloc);
    shadow.retention_prefix_trims = self.retention_prefix_trims orelse &rewrite_trims;
    defer shadow.deinit(alloc);
    try shadow.writeTranscriptBytes(alloc, metrics, text, true);

    const owned = try mem_utils.dupe(alloc, text);
    var handed_off = false;
    errdefer if (!handed_off) mem_utils.free(alloc, owned);
    const entry_id = try appendRawBytesEntryClassified(
        &shadow,
        alloc,
        owned,
        class,
    );
    handed_off = true;
    try enforceStructuredRetention(
        &shadow,
        alloc,
        entry_id,
    );

    try commitAuthoritativeRecordedMutationState(
        self,
        &shadow,
        alloc,
        "atomic_recorded_transcript_append",
        .preserve_same_epoch,
    );
    return entry_id;
}

pub fn writeRecordedCommandOutputChunkAtomic(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
) !?u32 {
    std.debug.assert(text.len > 0);
    try self.assertCanMutateTranscript();

    var mutation = try command_output_runtime.prepareCommandOutputMutation(
        self,
        alloc,
        lifecycle_id,
        stream,
        text,
        true,
    );
    defer mutation.deinit(alloc);
    if (!mutation.requiresRecordedShadow()) {
        return command_output_runtime.applyPreparedCommandOutputMutation(
            self,
            alloc,
            metrics,
            styles,
            lifecycle_id,
            stream,
            text,
            true,
            &mutation,
        );
    }

    var shadow = try cloneRecordedMutationState(self, alloc);
    var rewrite_trims: std.ArrayList(RetentionPrefixTrim) = .empty;
    defer rewrite_trims.deinit(alloc);
    shadow.retention_prefix_trims = self.retention_prefix_trims orelse &rewrite_trims;
    defer shadow.deinit(alloc);
    const entry_id = try command_output_runtime.applyPreparedCommandOutputMutation(
        &shadow,
        alloc,
        metrics,
        styles,
        lifecycle_id,
        stream,
        text,
        true,
        &mutation,
    );
    _ = try command_output_runtime.syncCommandOutputBlockEntries(&shadow, alloc);
    const dirty_entry_id = entry_id orelse
        command_output_runtime.openCommandOutputDirtyEntryId(&shadow);
    const retention_changed = try enforceStructuredRetentionAndReport(
        &shadow,
        alloc,
        entry_id,
    );
    try rebuildCommandOutputTranscriptCache(
        &shadow,
        alloc,
        "atomic_recorded_command_output_append",
    );

    try commitAuthoritativeRecordedMutationStateFromEntry(
        self,
        &shadow,
        alloc,
        "atomic_recorded_command_output_append",
        .preserve_same_epoch,
        if (retention_changed) null else dirty_entry_id,
    );
    return entry_id;
}

pub fn flushRecordedCommandOutputSummaryAtomic(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
) !void {
    try self.assertCanMutateTranscript();

    var shadow = try cloneRecordedMutationState(self, alloc);
    var rewrite_trims: std.ArrayList(RetentionPrefixTrim) = .empty;
    defer rewrite_trims.deinit(alloc);
    shadow.retention_prefix_trims = self.retention_prefix_trims orelse &rewrite_trims;
    defer shadow.deinit(alloc);
    const dirty_entry_id = command_output_runtime.commandOutputDirtyEntryIdForLifecycle(
        &shadow,
        lifecycle_id,
    );
    const retention_changed = try command_output_runtime.flushCommandOutputSummaryUncommitted(
        &shadow,
        alloc,
        metrics,
        styles,
        lifecycle_id,
        true,
    );
    try rebuildCommandOutputTranscriptCache(
        &shadow,
        alloc,
        "command output consolidation",
    );

    try commitAuthoritativeRecordedMutationStateFromEntry(
        self,
        &shadow,
        alloc,
        "command output consolidation",
        .preserve_same_epoch,
        if (retention_changed) null else dirty_entry_id,
    );
}

fn rebuildCommandOutputTranscriptCache(
    self: anytype,
    alloc: Allocator,
    label: []const u8,
) !void {
    const rendered = try source_preparation.renderCompactTranscriptBytes(self, alloc);
    defer mem_utils.free(alloc, rendered);
    try rebuildTranscriptFromRendered(self, alloc, rendered, label);
}

pub fn replacePinnedToolStatusAtomic(
    self: anytype,
    alloc: Allocator,
    entry_id: u32,
    new_bytes: []const u8,
) !bool {
    return replacePinnedToolStatusAtomicInternal(
        self,
        alloc,
        entry_id,
        new_bytes,
        false,
        .strict,
        .{},
    );
}

pub fn replacePinnedToolStatusAtEndAtomic(
    self: anytype,
    alloc: Allocator,
    entry_id: u32,
    new_bytes: []const u8,
) !bool {
    return replacePinnedToolStatusAtomicInternal(
        self,
        alloc,
        entry_id,
        new_bytes,
        true,
        .preserve_same_epoch,
        .{},
    );
}

pub fn replacePinnedToolStatusForTerminalAtomic(
    self: anytype,
    alloc: Allocator,
    entry_id: u32,
    new_bytes: []const u8,
    additional_tool_detail_capacity: usize,
    additional_command_output_capacity: usize,
    turn_cancellation_line: ?[]const u8,
) !bool {
    return replacePinnedToolStatusAtomicInternal(
        self,
        alloc,
        entry_id,
        new_bytes,
        false,
        .preserve_same_epoch,
        .{
            .tool_details = additional_tool_detail_capacity,
            .command_output_entries = additional_command_output_capacity,
            .turn_cancellation_line = turn_cancellation_line,
        },
    );
}

const LifecycleStatusReservations = struct {
    tool_details: usize = 0,
    command_output_entries: usize = 0,
    turn_cancellation_line: ?[]const u8 = null,

    fn empty(self: LifecycleStatusReservations) bool {
        return self.tool_details == 0 and
            self.command_output_entries == 0 and
            self.turn_cancellation_line == null;
    }
};

fn replacePinnedToolStatusAtomicInternal(
    self: anytype,
    alloc: Allocator,
    entry_id: u32,
    new_bytes: []const u8,
    place_at_end: bool,
    rewrite_mode: TranscriptSourceRewriteMode,
    reservations: LifecycleStatusReservations,
) !bool {
    try self.assertCanMutateTranscript();
    const entry_index = rawEntryIndex(self, entry_id) orelse return false;
    if (!self.entries.items[entry_index].raw_bytes.lifecycle_pinned) {
        return error.MissingLifecycleTranscriptPin;
    }
    const reposition = place_at_end and entry_index + 1 < self.entries.items.len;

    const published_identity = self.committedRetentionIdentity();
    const published_rewrite = if (published_identity) |identity|
        identity.lines.len > 0 and !statusGeometryUnchanged(self.layout.cols, self.entries.items[entry_index].raw_bytes.bytes, new_bytes)
    else
        false;
    if (reservations.empty() and
        !published_rewrite and
        !reposition)
    {
        return replacePinnedToolStatusFast(
            self,
            alloc,
            entry_index,
            new_bytes,
        );
    }

    var shadow = try cloneMutationState(self, alloc);
    var rewrite_trims: std.ArrayList(RetentionPrefixTrim) = .empty;
    defer rewrite_trims.deinit(alloc);
    shadow.retention_prefix_trims = self.retention_prefix_trims orelse &rewrite_trims;
    defer shadow.deinit(alloc);
    try shadow.tool_details.ensureUnusedCapacity(alloc, reservations.tool_details);
    try shadow.entries.ensureUnusedCapacity(
        alloc,
        reservations.command_output_entries +
            @intFromBool(reservations.turn_cancellation_line != null),
    );
    try shadow.command_output_blocks.ensureUnusedCapacity(
        alloc,
        reservations.command_output_entries,
    );
    const shadow_index = entry_index;
    const replacement = try mem_utils.dupe(alloc, new_bytes);
    mem_utils.free(alloc, shadow.entries.items[shadow_index].raw_bytes.bytes);
    shadow.entries.items[shadow_index].raw_bytes.bytes = replacement;
    shadow.entries.items[shadow_index].raw_bytes.class = .tool_status;
    shadow.entries.items[shadow_index].raw_bytes.host_lifecycle_status = false;
    if (reposition) {
        const entry = shadow.entries.orderedRemove(shadow_index);
        shadow.entries.appendAssumeCapacity(entry);
    }
    var retention_anchor = entry_id;
    if (reservations.turn_cancellation_line) |cancellation_line| {
        const owned = try mem_utils.dupe(alloc, cancellation_line);
        var handed_off = false;
        errdefer if (!handed_off) mem_utils.free(alloc, owned);
        retention_anchor = try appendRawBytesEntryClassified(
            &shadow,
            alloc,
            owned,
            .turn_cancellation,
        );
        handed_off = true;
    }
    const retention_changed = try enforceStructuredRetentionAndReport(
        &shadow,
        alloc,
        retention_anchor,
    );
    try rebuildTranscriptCacheFromEntries(
        &shadow,
        alloc,
        "lifecycle entry update",
    );
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);

    try commitAuthoritativeRecordedMutationStateFromEntry(
        self,
        &shadow,
        alloc,
        if (reposition) "lifecycle_status_reposition" else "lifecycle_status_replacement",
        rewrite_mode,
        if (retention_changed or reposition) null else entry_id,
    );
    return true;
}

pub fn replacePinnedToolStatusesAtomic(
    self: anytype,
    alloc: Allocator,
    updates: []const LifecycleEntryUpdate,
    additional_tool_detail_capacity: usize,
    turn_cancellation_line: ?[]const u8,
) !void {
    return replacePinnedToolStatusesAtomicWithRewriteMode(
        self,
        alloc,
        updates,
        .strict,
        additional_tool_detail_capacity,
        turn_cancellation_line,
    );
}

pub fn replacePinnedToolStatusesPreservingNormalBufferAnchorAtomic(
    self: anytype,
    alloc: Allocator,
    updates: []const LifecycleEntryUpdate,
    additional_tool_detail_capacity: usize,
    turn_cancellation_line: ?[]const u8,
) !void {
    return replacePinnedToolStatusesAtomicWithRewriteMode(
        self,
        alloc,
        updates,
        .preserve_same_epoch,
        additional_tool_detail_capacity,
        turn_cancellation_line,
    );
}

fn replacePinnedToolStatusesAtomicWithRewriteMode(
    self: anytype,
    alloc: Allocator,
    updates: []const LifecycleEntryUpdate,
    rewrite_mode: TranscriptSourceRewriteMode,
    additional_tool_detail_capacity: usize,
    turn_cancellation_line: ?[]const u8,
) !void {
    if (updates.len == 0 and turn_cancellation_line == null) return;
    try self.assertCanMutateTranscript();

    var shadow = try cloneMutationState(self, alloc);
    var rewrite_trims: std.ArrayList(RetentionPrefixTrim) = .empty;
    defer rewrite_trims.deinit(alloc);
    shadow.retention_prefix_trims = self.retention_prefix_trims orelse &rewrite_trims;
    defer shadow.deinit(alloc);
    try shadow.tool_details.ensureUnusedCapacity(
        alloc,
        additional_tool_detail_capacity,
    );
    try shadow.entries.ensureUnusedCapacity(
        alloc,
        @intFromBool(turn_cancellation_line != null),
    );
    for (updates) |update| {
        const entry_index = rawEntryIndex(&shadow, update.entry_id) orelse
            return error.MissingLifecycleTranscriptEntry;
        if (!shadow.entries.items[entry_index].raw_bytes.lifecycle_pinned) {
            return error.MissingLifecycleTranscriptPin;
        }
        const replacement = try mem_utils.dupe(alloc, update.bytes);
        mem_utils.free(alloc, shadow.entries.items[entry_index].raw_bytes.bytes);
        shadow.entries.items[entry_index].raw_bytes.bytes = replacement;
        shadow.entries.items[entry_index].raw_bytes.class = .tool_status;
        shadow.entries.items[entry_index].raw_bytes.host_lifecycle_status = update.host_lifecycle_status;
    }
    var turn_cancellation_entry_id: ?u32 = null;
    if (turn_cancellation_line) |line| {
        const owned = try mem_utils.dupe(alloc, line);
        var handed_off = false;
        errdefer if (!handed_off) mem_utils.free(alloc, owned);
        turn_cancellation_entry_id = try appendRawBytesEntryClassified(
            &shadow,
            alloc,
            owned,
            .turn_cancellation,
        );
        handed_off = true;
    }
    const retention_changed = try enforceStructuredRetentionAndReport(
        &shadow,
        alloc,
        turn_cancellation_entry_id,
    );
    try rebuildTranscriptCacheFromEntries(
        &shadow,
        alloc,
        "lifecycle entries update",
    );
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);

    var dirty_entry_id: u32 = undefined;
    if (updates.len > 0) {
        var dirty_entry_index = rawEntryIndex(&shadow, updates[0].entry_id) orelse
            return error.MissingLifecycleTranscriptEntry;
        for (updates[1..]) |update| {
            dirty_entry_index = @min(
                dirty_entry_index,
                rawEntryIndex(&shadow, update.entry_id) orelse
                    return error.MissingLifecycleTranscriptEntry,
            );
        }
        dirty_entry_id = shadow.entries.items[dirty_entry_index].id();
    } else {
        dirty_entry_id = turn_cancellation_entry_id.?;
    }
    try commitAuthoritativeRecordedMutationStateFromEntry(
        self,
        &shadow,
        alloc,
        "lifecycle_statuses_replacement",
        rewrite_mode,
        if (retention_changed) null else dirty_entry_id,
    );
}

pub fn clearLifecyclePinsAtomic(
    self: anytype,
    alloc: Allocator,
    entry_ids: []const u32,
) !void {
    if (entry_ids.len == 0) return;
    try self.assertCanMutateTranscript();

    var shadow = try cloneMutationState(self, alloc);
    var rewrite_trims: std.ArrayList(RetentionPrefixTrim) = .empty;
    defer rewrite_trims.deinit(alloc);
    shadow.retention_prefix_trims = self.retention_prefix_trims orelse &rewrite_trims;
    defer shadow.deinit(alloc);
    for (entry_ids) |entry_id| {
        const entry_index = rawEntryIndex(&shadow, entry_id) orelse
            return error.MissingLifecycleTranscriptEntry;
        if (!shadow.entries.items[entry_index].raw_bytes.lifecycle_pinned) {
            return error.MissingLifecycleTranscriptPin;
        }
        shadow.entries.items[entry_index].raw_bytes.lifecycle_pinned = false;
    }
    var dirty_entry_index = rawEntryIndex(&shadow, entry_ids[0]) orelse
        return error.MissingLifecycleTranscriptEntry;
    for (entry_ids[1..]) |entry_id| {
        dirty_entry_index = @min(
            dirty_entry_index,
            rawEntryIndex(&shadow, entry_id) orelse
                return error.MissingLifecycleTranscriptEntry,
        );
    }
    const dirty_entry_id = shadow.entries.items[dirty_entry_index].id();
    const retention_changed = try enforceStructuredRetentionAndReport(
        &shadow,
        alloc,
        null,
    );
    try rebuildTranscriptCacheFromEntries(
        &shadow,
        alloc,
        "lifecycle cleanup",
    );
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);

    try commitAuthoritativeRecordedMutationStateFromEntry(
        self,
        &shadow,
        alloc,
        "lifecycle_pin_cleanup",
        .preserve_same_epoch,
        if (retention_changed) null else dirty_entry_id,
    );
}

noinline fn rawEntryIndex(self: anytype, entry_id: u32) ?usize {
    for (self.entries.items, 0..) |entry, index| {
        if (entry == .raw_bytes and entry.raw_bytes.id == entry_id) return index;
    }
    return null;
}

fn replacePinnedToolStatusFast(
    self: anytype,
    alloc: Allocator,
    entry_index: usize,
    new_bytes: []const u8,
) !bool {
    const cols: u16 = if (self.layout.cols > 0) self.layout.cols else 80;
    const previous_origin_untrimmed = self.transcript_cache_origin_untrimmed and
        self.last_rendered_cols == cols;

    const replacement = try mem_utils.dupe(alloc, new_bytes);
    var replacement_owned = true;
    errdefer if (replacement_owned) mem_utils.free(alloc, replacement);

    const old_bytes = self.entries.items[entry_index].raw_bytes.bytes;
    self.entries.items[entry_index].raw_bytes.bytes = replacement;
    defer if (replacement_owned) {
        self.entries.items[entry_index].raw_bytes.bytes = old_bytes;
    };

    const rendered = try transcript_blocks.renderEntriesToBytes(
        alloc,
        self.entries.items,
        cols,
        self.command_output_render.styles,
    );
    defer mem_utils.free(alloc, rendered);
    const start = cappedTailStart(rendered, self.max_transcript_bytes);
    try self.transcript.ensureTotalCapacity(alloc, rendered.len - start);

    self.entries.items[entry_index].raw_bytes.class = .tool_status;
    self.entries.items[entry_index].raw_bytes.host_lifecycle_status = false;
    self.transcript.clearRetainingCapacity();
    self.transcript.appendSliceAssumeCapacity(rendered[start..]);
    self.transcript_cache_origin_untrimmed = start == 0;
    refreshReplaceableStateAfterEntriesRebuild(self);
    self.last_rendered_cols = cols;
    self.recomputeCursorFromTranscript();
    requestTranscriptPaintFrom(self, self.entries.items[entry_index].raw_bytes.id);
    replacement_owned = false;
    mem_utils.free(alloc, old_bytes);
    if (!previous_origin_untrimmed or start != 0) {
        // Recorded entries retain their authoritative source beyond the
        // capped cache, so a capped rewrite stays in the same visual epoch.
        reconcileTranscriptAnchorAfterSourceChangeUsingSource(
            self,
            rendered,
            false,
            "lifecycle_status_replacement",
            .preserve_same_epoch,
        );
    }
    return true;
}

fn cloneRecordedMutationState(self: anytype, alloc: Allocator) !@TypeOf(self.*) {
    var shadow = try cloneMutationState(self, alloc);
    errdefer shadow.deinit(alloc);
    const transcript_storage = try alloc.alloc(u8, self.transcript.capacity);
    @memcpy(transcript_storage[0..self.transcript.items.len], self.transcript.items);
    shadow.transcript = .fromOwnedSlice(transcript_storage);
    shadow.transcript.items.len = self.transcript.items.len;
    return shadow;
}

/// Clone the transcript-owned presentation state for a detached, fallible
/// build. The caller owns the returned runtime and must deinitialize it with
/// the same allocator unless its state is consumed by an owner-level install.
pub fn cloneDetachedPresentationState(self: anytype, alloc: Allocator) !@TypeOf(self.*) {
    return cloneRecordedMutationState(self, alloc);
}

fn cloneMutationState(self: anytype, alloc: Allocator) !@TypeOf(self.*) {
    const Runtime = @TypeOf(self.*);
    var shadow: Runtime = .{
        .stdout_file = self.stdout_file,
        .locale = self.locale,
        .layout = self.layout,
        .cursor_row = self.cursor_row,
        .cursor_col = self.cursor_col,
        .owned_top_row = self.owned_top_row,
        .viewport_top_row = self.viewport_top_row,
        .entries = .empty,
        .folded_command_blocks = .empty,
        .command_output_blocks = .empty,
        .tool_details = .empty,
        .transcript = .empty,
        .next_entry_id = self.next_entry_id,
        .last_rendered_cols = self.last_rendered_cols,
        .transcript_cache_origin_untrimmed = self.transcript_cache_origin_untrimmed,
        .max_transcript_bytes = self.max_transcript_bytes,
        .defer_cache_rebuild = self.defer_cache_rebuild,
        .command_output_display = self.command_output_display,
        .command_output_render = self.command_output_render,
        .full_transcript = self.full_transcript,
        .replaceable_last_line = self.replaceable_last_line,
        .replaceable_row = self.replaceable_row,
        .replaceable_start = self.replaceable_start,
        .transcript_band_dirty = self.transcript_band_dirty,
    };
    shadow.transcript_turn = self.transcript_turn;
    shadow.next_transcript_turn_ordinal = self.next_transcript_turn_ordinal;
    errdefer shadow.deinit(alloc);
    shadow.retention_prefix_trims = self.retention_prefix_trims;

    shadow.entries = try cloneEntries(alloc, self.entries.items);
    shadow.tool_details = try cloneToolDetails(alloc, self.tool_details);
    shadow.folded_command_blocks = try cloneFoldedCommandBlocks(
        alloc,
        self.folded_command_blocks.items,
    );
    shadow.command_output_blocks = try cloneCommandOutputBlocks(
        alloc,
        self.command_output_blocks.items,
    );
    return shadow;
}

fn commitAuthoritativeRecordedMutationState(
    self: anytype,
    shadow: anytype,
    alloc: Allocator,
    reason: []const u8,
    rewrite_mode: TranscriptSourceRewriteMode,
) !void {
    return commitAuthoritativeRecordedMutationStateFromEntry(
        self,
        shadow,
        alloc,
        reason,
        rewrite_mode,
        null,
    );
}

fn commitAuthoritativeRecordedMutationStateFromEntry(
    self: anytype,
    shadow: anytype,
    alloc: Allocator,
    reason: []const u8,
    rewrite_mode: TranscriptSourceRewriteMode,
    dirty_entry_id: ?u32,
) !void {
    // Nothing committed yet (e.g. startup history): no prefix to preserve and
    // no anchor to reconcile, so rendering the whole source would be wasted
    // work repeated for every recorded block.
    if (self.transcript_commit_state == .invalid) {
        commitMutationStateWithReconciliationSource(self, shadow, reason, rewrite_mode, &.{}, dirty_entry_id);
        return;
    }
    var authoritative_source = try source_preparation.prepareTranscriptSource(
        shadow,
        alloc,
        null,
    );
    defer authoritative_source.deinit(alloc);
    const prefix_trims = if (shadow.retention_prefix_trims) |trims| trims.items else &.{};
    const unchanged_prefix = prefix_trims.len == 0 and entryIdsPreservePrefix(self.entries.items, shadow.entries.items) and committedFlowPrefix(self, authoritative_source.bytes);
    const rebased = if (unchanged_prefix) false else try rebaseTranscriptRewrite(self, shadow, alloc, prefix_trims, null);
    if (rebased) telemetry.log(.debug, "scroll", .{}, "transcript_source_publication_rebased reason={s}", .{reason});
    commitMutationStateWithReconciliationSource(
        self,
        shadow,
        reason,
        if (rebased) .preserve_same_epoch else rewrite_mode,
        authoritative_source.bytes,
        dirty_entry_id,
    );
}

fn commitMutationStateWithReconciliationSource(
    self: anytype,
    shadow: anytype,
    reason: []const u8,
    rewrite_mode: TranscriptSourceRewriteMode,
    reconciliation_source: []const u8,
    dirty_entry_id: ?u32,
) void {
    const preserves_entry_prefix = entryIdsPreservePrefix(
        self.entries.items,
        shadow.entries.items,
    );
    const requested = shadow.render_requests.hasReason(.transcript);
    std.mem.swap(@TypeOf(self.entries), &self.entries, &shadow.entries);
    std.mem.swap(@TypeOf(self.tool_details), &self.tool_details, &shadow.tool_details);
    std.mem.swap(
        @TypeOf(self.folded_command_blocks),
        &self.folded_command_blocks,
        &shadow.folded_command_blocks,
    );
    std.mem.swap(
        @TypeOf(self.command_output_blocks),
        &self.command_output_blocks,
        &shadow.command_output_blocks,
    );
    std.mem.swap(@TypeOf(self.transcript), &self.transcript, &shadow.transcript);
    self.next_entry_id = shadow.next_entry_id;
    self.transcript_turn = shadow.transcript_turn;
    self.next_transcript_turn_ordinal = shadow.next_transcript_turn_ordinal;
    self.last_rendered_cols = shadow.last_rendered_cols;
    self.transcript_cache_origin_untrimmed = shadow.transcript_cache_origin_untrimmed;
    self.command_output_display = shadow.command_output_display;
    self.command_output_render = shadow.command_output_render;
    self.full_transcript = shadow.full_transcript;
    self.replaceable_last_line = shadow.replaceable_last_line;
    self.replaceable_row = shadow.replaceable_row;
    self.replaceable_start = shadow.replaceable_start;
    self.cursor_row = shadow.cursor_row;
    self.cursor_col = shadow.cursor_col;
    self.transcript_band_dirty = shadow.transcript_band_dirty;
    if (requested) {
        if (!preserves_entry_prefix) {
            self.markTranscriptStructureDirty();
        } else if (dirty_entry_id) |entry_id| {
            self.markTranscriptContentDirtyFrom(entry_id);
        } else if (std.mem.eql(u8, reason, "atomic_recorded_command_output_append")) {
            self.markTranscriptCommandOutputDirty();
        } else {
            requestTranscriptPaint(self);
        }
    }
    reconcileTranscriptAnchorAfterSourceChangeUsingSource(
        self,
        reconciliation_source,
        false,
        reason,
        rewrite_mode,
    );
}

fn entryIdsPreservePrefix(
    previous: []const TranscriptEntry,
    next: []const TranscriptEntry,
) bool {
    if (previous.len > next.len) return false;
    for (previous, next[0..previous.len]) |before, after| {
        if (before.id() != after.id()) return false;
    }
    return true;
}

fn cloneEntries(
    alloc: Allocator,
    source: []const TranscriptEntry,
) !std.ArrayList(TranscriptEntry) {
    var result: std.ArrayList(TranscriptEntry) = .empty;
    errdefer {
        for (result.items) |*entry| entry.deinit(alloc);
        result.deinit(alloc);
    }
    try result.ensureTotalCapacity(alloc, source.len);
    for (source) |entry| {
        result.appendAssumeCapacity(try cloneEntryForSnapshot(alloc, entry));
    }
    return result;
}

pub fn cloneEntryForSnapshot(alloc: Allocator, entry: TranscriptEntry) !TranscriptEntry {
    var cloned_entry: TranscriptEntry = switch (entry) {
        .raw_bytes => |raw| .{ .raw_bytes = .{
            .id = raw.id,
            .created_at_ms = raw.created_at_ms,
            .inline_hidden = raw.inline_hidden,
            .bytes = try mem_utils.dupe(alloc, raw.bytes),
            .class = raw.class,
            .lifecycle_pinned = raw.lifecycle_pinned,
            .host_lifecycle_status = raw.host_lifecycle_status,
            .background_turn_id = raw.background_turn_id,
            .background_selected = raw.background_selected,
            .turn_summary = raw.turn_summary,
        } },
        .semantic_notice => |notice| blk: {
            const owned = try types.dupeSemanticNotice(alloc, .{
                .topic = notice.topic,
                .tone = notice.tone,
                .body = notice.body,
                .visibility = notice.visibility,
            });
            break :blk .{ .semantic_notice = .{
                .id = notice.id,
                .created_at_ms = notice.created_at_ms,
                .inline_hidden = notice.inline_hidden,
                .topic = owned.topic,
                .tone = owned.tone,
                .body = owned.body,
                .visibility = owned.visibility,
                .pending_replacement = notice.pending_replacement,
            } };
        },
        .user_turn => |user| blk: {
            const turn = try types.dupeUserTurn(alloc, user.turn);
            errdefer types.freeUserTurn(alloc, turn);
            const skill_tokens = try dupeSkillTokenSpans(alloc, user.skill_tokens);
            break :blk .{ .user_turn = .{
                .id = user.id,
                .created_at_ms = user.created_at_ms,
                .inline_hidden = user.inline_hidden,
                .turn = turn,
                .skill_tokens = skill_tokens,
            } };
        },
        .assistant_turn => |assistant| blk: {
            var segments: AssistantTurnSegments = .{};
            errdefer segments.deinit(alloc);
            try segments.text.appendSlice(alloc, assistant.segments.text.items);
            break :blk .{ .assistant_turn = .{
                .id = assistant.id,
                .created_at_ms = assistant.created_at_ms,
                .inline_hidden = assistant.inline_hidden,
                .continues_message = assistant.continues_message,
                .segments = segments,
            } };
        },
        .assistant_table => |assistant| .{ .assistant_table = .{
            .id = assistant.id,
            .created_at_ms = assistant.created_at_ms,
            .inline_hidden = assistant.inline_hidden,
            .table = try assistant.table.clone(alloc),
        } },
        .assistant_code_block => |assistant| .{ .assistant_code_block = .{
            .id = assistant.id,
            .created_at_ms = assistant.created_at_ms,
            .inline_hidden = assistant.inline_hidden,
            .block = try assistant.block.clone(alloc),
        } },
        .assistant_thematic_rule => |assistant| .{ .assistant_thematic_rule = .{
            .id = assistant.id,
            .created_at_ms = assistant.created_at_ms,
            .inline_hidden = assistant.inline_hidden,
        } },
        .turn_outline => |outline| .{ .turn_outline = .{
            .id = outline.id,
            .created_at_ms = outline.created_at_ms,
            .inline_hidden = outline.inline_hidden,
            .checklist = try types.dupeTurnChecklist(alloc, outline.checklist),
            .duration_ms = outline.duration_ms,
        } },
        .visual_card => |card| .{ .visual_card = .{
            .id = card.id,
            .created_at_ms = card.created_at_ms,
            .inline_hidden = card.inline_hidden,
            .block_json = try alloc.dupe(u8, card.block_json),
        } },
    };
    cloned_entry.setTurnMetadata(entry.turnMetadata());
    return cloned_entry;
}

fn cloneToolDetails(
    alloc: Allocator,
    source: std.ArrayList(ToolDetailRecord),
) !std.ArrayList(ToolDetailRecord) {
    var result: std.ArrayList(ToolDetailRecord) = .empty;
    errdefer {
        for (result.items) |*detail| detail.deinit(alloc);
        result.deinit(alloc);
    }
    const reserved_slot: usize = @intFromBool(source.capacity > source.items.len);
    try result.ensureTotalCapacityPrecise(alloc, source.items.len + reserved_slot);
    for (source.items) |detail| {
        result.appendAssumeCapacity(try cloneToolDetailForSnapshot(alloc, detail));
    }
    return result;
}

pub fn cloneToolDetailForSnapshot(alloc: Allocator, source: ToolDetailRecord) !ToolDetailRecord {
    const tool_name = try mem_utils.dupe(alloc, source.tool_name);
    errdefer mem_utils.free(alloc, tool_name);
    const arguments_json = if (source.arguments_json) |value|
        try mem_utils.dupe(alloc, value)
    else
        null;
    errdefer if (arguments_json) |value| mem_utils.free(alloc, value);
    var compressed_arguments = if (source.compressed_arguments) |value|
        try value.clone(alloc)
    else
        null;
    errdefer if (compressed_arguments) |*value| value.deinit(alloc);
    const command_display = if (source.command_display) |value|
        try mem_utils.dupe(alloc, value)
    else
        null;
    errdefer if (command_display) |value| mem_utils.free(alloc, value);
    const command_action_label = if (source.command_action_label) |value|
        try mem_utils.dupe(alloc, value)
    else
        null;
    errdefer if (command_action_label) |value| mem_utils.free(alloc, value);
    const result = if (source.result) |value|
        try mem_utils.dupe(alloc, value)
    else
        null;
    errdefer if (result) |value| mem_utils.free(alloc, value);
    var compressed_result = if (source.compressed_result) |value|
        try value.clone(alloc)
    else
        null;
    errdefer if (compressed_result) |*value| value.deinit(alloc);
    const result_handle = if (source.result_handle) |value|
        try mem_utils.dupe(alloc, value)
    else
        null;
    errdefer if (result_handle) |value| mem_utils.free(alloc, value);
    const command_artifact_handle = if (source.command_artifact_handle) |value|
        try mem_utils.dupe(alloc, value)
    else
        null;
    errdefer if (command_artifact_handle) |value| mem_utils.free(alloc, value);
    const command_output_replay = if (source.command_output_replay) |replay|
        try types.dupeCommandOutputReplay(alloc, replay)
    else
        null;
    errdefer if (command_output_replay) |replay| {
        types.freeCommandOutputReplay(alloc, replay);
    };
    const command_output_text = if (source.command_output_text) |value|
        try mem_utils.dupe(alloc, value)
    else
        null;
    errdefer if (command_output_text) |value| mem_utils.free(alloc, value);
    var compressed_command_output_text = if (source.compressed_command_output_text) |value|
        try value.clone(alloc)
    else
        null;
    errdefer if (compressed_command_output_text) |*value| value.deinit(alloc);
    const lifecycle_id: ?types.ToolLifecycleId = if (source.lifecycle_id) |id| .{
        .turn_id = id.turn_id,
        .call_id = try mem_utils.dupe(alloc, id.call_id),
    } else null;
    errdefer if (lifecycle_id) |id| mem_utils.free(alloc, @constCast(id.call_id));

    return .{
        .entry_id = source.entry_id,
        .created_at_ms = source.created_at_ms,
        .settled_at_ms = source.settled_at_ms,
        .tool_name = tool_name,
        .captured_command = source.captured_command,
        .execution_subagent = source.execution_subagent,
        .anonymous_subagent = source.anonymous_subagent,
        .activity_kind = source.activity_kind,
        .arguments_json = arguments_json,
        .compressed_arguments = compressed_arguments,
        .command_display = command_display,
        .command_action_label = command_action_label,
        .result = result,
        .compressed_result = compressed_result,
        .result_handle = result_handle,
        .command_artifact_handle = command_artifact_handle,
        .command_output_replay = command_output_replay,
        .command_output_text = command_output_text,
        .compressed_command_output_text = compressed_command_output_text,
        .result_unavailable = source.result_unavailable,
        .command_process_presentation = source.command_process_presentation,
        .outcome = source.outcome,
        .fallback_disposition = source.fallback_disposition,
        .origin = source.origin,
        .lifecycle_id = lifecycle_id,
        .presentation_group_id = source.presentation_group_id,
        .command_output_entry_id = source.command_output_entry_id,
    };
}

fn cloneCommandLines(
    alloc: Allocator,
    source: []const command_output_runtime.CommandOutputLine,
) !std.ArrayList(command_output_runtime.CommandOutputLine) {
    var result: std.ArrayList(command_output_runtime.CommandOutputLine) = .empty;
    errdefer {
        for (result.items) |line| mem_utils.free(alloc, line.text);
        result.deinit(alloc);
    }
    try result.ensureTotalCapacity(alloc, source.len);
    for (source) |line| {
        result.appendAssumeCapacity(.{
            .stream = line.stream,
            .text = try mem_utils.dupe(alloc, line.text),
            .record_ordinal = line.record_ordinal,
            .entry_id = line.entry_id,
            .terminated = line.terminated,
            .visible = line.visible,
        });
    }
    return result;
}

fn cloneFoldedCommandBlocks(
    alloc: Allocator,
    source: []const command_output_runtime.FoldedCommandBlock,
) !std.ArrayList(command_output_runtime.FoldedCommandBlock) {
    var result: std.ArrayList(command_output_runtime.FoldedCommandBlock) = .empty;
    errdefer {
        for (result.items) |*block| block.deinit(alloc);
        result.deinit(alloc);
    }
    try result.ensureTotalCapacity(alloc, source.len);
    for (source) |block| {
        var compressed_lines = if (block.compressed_lines) |compressed|
            try compressed.clone(alloc)
        else
            null;
        errdefer if (compressed_lines) |*compressed| compressed.deinit(alloc);
        result.appendAssumeCapacity(.{
            .summary_transcript_index = block.summary_transcript_index,
            .summary_entry_id = block.summary_entry_id,
            .lines = try cloneCommandLines(alloc, block.lines.items),
            .compressed_lines = compressed_lines,
        });
    }
    return result;
}

fn cloneCommandOutputBlocks(
    alloc: Allocator,
    source: []const command_output_runtime.CommandOutputBlock,
) !std.ArrayList(command_output_runtime.CommandOutputBlock) {
    var result: std.ArrayList(command_output_runtime.CommandOutputBlock) = .empty;
    errdefer {
        for (result.items) |*block| block.deinit(alloc);
        result.deinit(alloc);
    }
    try result.ensureTotalCapacity(alloc, source.len);
    for (source) |block| {
        const lifecycle_id: ?types.ToolLifecycleId = if (block.lifecycle_id) |id| .{
            .turn_id = id.turn_id,
            .call_id = try mem_utils.dupe(alloc, id.call_id),
        } else null;
        errdefer if (lifecycle_id) |id| mem_utils.free(alloc, @constCast(id.call_id));
        var live_entry_ids: std.ArrayList(u32) = .empty;
        errdefer live_entry_ids.deinit(alloc);
        try live_entry_ids.appendSlice(alloc, block.live_entry_ids.items);
        var source_entry_ids: std.ArrayList(u32) = .empty;
        errdefer source_entry_ids.deinit(alloc);
        try source_entry_ids.appendSlice(alloc, block.source_entry_ids.items);
        var compressed_lines = if (block.compressed_lines) |compressed|
            try compressed.clone(alloc)
        else
            null;
        errdefer if (compressed_lines) |*compressed| compressed.deinit(alloc);
        var compact_summary = if (block.compact_summary) |summary|
            try summary.clone(alloc)
        else
            null;
        errdefer if (compact_summary) |*summary| summary.deinit(alloc);
        result.appendAssumeCapacity(.{
            .entry_id = block.entry_id,
            .lifecycle_id = lifecycle_id,
            .total_lines = block.total_lines,
            .retained_text_bytes = block.retained_text_bytes,
            .lines = try cloneCommandLines(alloc, block.lines.items),
            .compressed_lines = compressed_lines,
            .compact_summary = compact_summary,
            .decoders = block.decoders,
            .open_line_indices = block.open_line_indices,
            .live_entry_ids = live_entry_ids,
            .source_entry_ids = source_entry_ids,
        });
    }
    return result;
}

fn traceUnknownRawEntry(entry_id: u32, bytes_len: usize, source: []const u8) void {
    telemetry.log(
        .debug,
        "transcript.raw_class",
        .{},
        "unknown_raw entry_id={d} bytes={d} source={s}",
        .{ entry_id, bytes_len, source },
    );
}

pub fn appendRawBytesEntry(self: anytype, alloc: Allocator, bytes: []const u8) !u32 {
    const entry_id = try appendRawBytesEntryClassified(self, alloc, bytes, .unknown_raw);
    traceUnknownRawEntry(entry_id, bytes.len, "appendRawBytesEntry");
    return entry_id;
}

pub fn appendRawBytesEntryClassified(
    self: anytype,
    alloc: Allocator,
    bytes: []const u8,
    class: RawEntryClass,
) !u32 {
    return appendRawBytesEntryClassifiedAt(
        self,
        alloc,
        bytes,
        class,
        io_mod.milliTimestamp(),
    );
}

pub fn appendRawBytesEntryClassifiedAt(
    self: anytype,
    alloc: Allocator,
    bytes: []const u8,
    class: RawEntryClass,
    created_at_ms: i64,
) !u32 {
    const entry_id = self.next_entry_id;
    try self.entries.append(alloc, .{ .raw_bytes = .{ .id = entry_id, .created_at_ms = created_at_ms, .turn_metadata = entryTurnMetadata(self), .bytes = bytes, .class = class } });
    self.next_entry_id +%= 1;
    return entry_id;
}

pub fn insertRawBytesEntryClassifiedAfter(
    self: anytype,
    alloc: Allocator,
    after_entry_id: u32,
    bytes: []const u8,
    class: RawEntryClass,
) !?u32 {
    const anchor_index = rawEntryIndex(self, after_entry_id) orelse return null;
    const entry_id = self.next_entry_id;
    const entry: TranscriptEntry = .{
        .raw_bytes = .{
            .id = entry_id,
            .created_at_ms = io_mod.milliTimestamp(),
            .turn_metadata = self.entries.items[anchor_index].turnMetadata(),
            .bytes = bytes,
            .class = class,
        },
    };
    try self.entries.insert(alloc, anchor_index + 1, entry);
    self.next_entry_id +%= 1;
    return entry_id;
}

pub fn insertRawBytesEntryClassifiedAt(
    self: anytype,
    alloc: Allocator,
    index: usize,
    bytes: []const u8,
    class: RawEntryClass,
) !u32 {
    const entry_id = self.next_entry_id;
    const entry: TranscriptEntry = .{
        .raw_bytes = .{
            .id = entry_id,
            .created_at_ms = io_mod.milliTimestamp(),
            .turn_metadata = if (index > 0 and self.entries.items.len > 0) self.entries.items[@min(index, self.entries.items.len) - 1].turnMetadata() else entryTurnMetadata(self),
            .bytes = bytes,
            .class = class,
        },
    };
    try self.entries.insert(alloc, @min(index, self.entries.items.len), entry);
    self.next_entry_id +%= 1;
    return entry_id;
}

pub fn trimTrailingBlankLines(self: anytype) void {
    while (self.transcript.items.len >= 2 and
        self.transcript.items[self.transcript.items.len - 1] == '\n' and
        self.transcript.items[self.transcript.items.len - 2] == '\n')
    {
        self.transcript.items.len -= 1;
        self.transcript_cache_origin_untrimmed = false;
    }
}

pub fn appendRawTranscriptEntry(self: anytype, alloc: Allocator, text: []const u8) !u32 {
    const entry_id = try appendRawTranscriptEntryClassified(self, alloc, text, .unknown_raw);
    traceUnknownRawEntry(entry_id, text.len, "appendRawTranscriptEntry");
    return entry_id;
}

pub fn appendRawTranscriptEntryClassified(
    self: anytype,
    alloc: Allocator,
    text: []const u8,
    class: RawEntryClass,
) !u32 {
    std.debug.assert(text.len > 0);

    const dup = try mem_utils.dupe(alloc, text);
    var entry_owns_dup = false;
    errdefer if (!entry_owns_dup) mem_utils.free(alloc, dup);

    const entry_id = self.next_entry_id;
    try self.entries.append(alloc, .{ .raw_bytes = .{ .id = entry_id, .created_at_ms = io_mod.milliTimestamp(), .turn_metadata = entryTurnMetadata(self), .bytes = dup, .class = class } });
    self.next_entry_id +%= 1;
    entry_owns_dup = true;
    var rollback_entry = true;
    errdefer if (rollback_entry) {
        var removed = self.entries.orderedRemove(self.entries.items.len - 1);
        removed.deinit(alloc);
        self.next_entry_id -%= 1;
    };

    self.transcript_cache_origin_untrimmed = false;
    _ = try appendCappedWithinCapacity(
        &self.transcript,
        alloc,
        text,
        self.max_transcript_bytes,
        &self.replaceable_last_line,
        &self.replaceable_start,
    );
    self.replaceable_last_line = false;
    _ = self.advanceCursor(text);
    requestTranscriptPaintFrom(self, entry_id);
    rollback_entry = false;
    try enforceStructuredRetention(self, alloc, entry_id);
    return entry_id;
}

pub fn updateRawBytesEntry(
    self: anytype,
    alloc: Allocator,
    entry_id: u32,
    new_bytes: []const u8,
) !bool {
    var match_idx: ?usize = null;
    for (self.entries.items, 0..) |entry, i| {
        if (entry == .raw_bytes and entry.raw_bytes.id == entry_id) {
            match_idx = i;
            break;
        }
    }
    const idx = match_idx orelse return false;

    try self.assertCanMutateTranscript();

    const new_dup = try mem_utils.dupe(alloc, new_bytes);
    var committed = false;
    errdefer if (!committed) mem_utils.free(alloc, new_dup);

    // Swap the pointer so renderEntriesToBytes sees the new content.
    // The paired errdefer restores the pointer on any later failure so
    // the entry keeps owning `old_bytes` (still alive until commit).
    const old_bytes = self.entries.items[idx].raw_bytes.bytes;
    self.entries.items[idx].raw_bytes.bytes = new_dup;
    errdefer if (!committed) {
        self.entries.items[idx].raw_bytes.bytes = old_bytes;
    };

    const new_buffer = try transcript_blocks.renderEntriesToBytes(
        alloc,
        self.entries.items,
        self.layout.cols,
        self.command_output_render.styles,
    );
    defer mem_utils.free(alloc, new_buffer);

    try ensurePaintReservation(self, alloc);
    try rebuildTranscriptFromRendered(self, alloc, new_buffer, "updateRawBytesEntry");

    // Commit: entry now owns new_dup; old_bytes is unreferenced.
    mem_utils.free(alloc, old_bytes);
    self.entries.items[idx].raw_bytes.host_lifecycle_status = false;
    committed = true;

    if (idx == self.entries.items.len - 1) {
        self.replaceable_start = self.transcript.items.len - new_bytes.len;
        self.replaceable_last_line = true;
    } else {
        self.replaceable_last_line = false;
    }
    try enforceStructuredRetention(self, alloc, entry_id);
    self.recomputeCursorFromTranscript();
    requestTranscriptPaint(self);
    reconcileTranscriptAnchorAfterSourceChange(
        self,
        true,
        "raw_entry_replacement",
        .strict,
    );
    return true;
}

pub fn setRawEntryClass(self: anytype, entry_id: u32, class: RawEntryClass) bool {
    for (self.entries.items) |*entry| {
        if (entry.* == .raw_bytes and entry.raw_bytes.id == entry_id) {
            entry.raw_bytes.class = class;
            return true;
        }
    }
    return false;
}

pub fn rawEntryClass(self: anytype, entry_id: u32) ?RawEntryClass {
    for (self.entries.items) |entry| {
        if (entry == .raw_bytes and entry.raw_bytes.id == entry_id) return entry.raw_bytes.class;
    }
    return null;
}

pub fn writeUserPromptCard(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    user: types.UserTurn,
    has_prior_turns: bool,
    skill_tokens: []const SkillTokenSpan,
) !u32 {
    try self.assertCanMutateTranscript();

    if (deferCacheRebuild(self)) {
        if (!has_prior_turns and self.cursor_col != 1) {
            const nl = try mem_utils.dupe(alloc, "\n");
            var nl_handed_off = false;
            errdefer if (!nl_handed_off) mem_utils.free(alloc, nl);
            _ = try appendRawBytesEntryClassified(self, alloc, nl, .unknown_raw);
            nl_handed_off = true;
        }
        const user_copy = try types.dupeUserTurn(alloc, user);
        var owned_skill_tokens: []SkillTokenSpan = &.{};
        var handed_off = false;
        errdefer if (!handed_off) {
            types.freeUserTurn(alloc, user_copy);
            freeSkillTokenSpans(alloc, owned_skill_tokens);
        };
        owned_skill_tokens = try dupeSkillTokenSpans(alloc, skill_tokens);
        const entry_id = self.next_entry_id;
        try self.entries.append(alloc, .{ .user_turn = .{
            .id = entry_id,
            .created_at_ms = io_mod.milliTimestamp(),
            .turn_metadata = entryTurnMetadata(self),
            .turn = user_copy,
            .skill_tokens = owned_skill_tokens,
        } });
        self.next_entry_id +%= 1;
        handed_off = true;
        self.replaceable_last_line = false;
        self.forgetShimmer();
        return entry_id;
    }

    var shadow = try cloneRecordedMutationState(self, alloc);
    var rewrite_trims: std.ArrayList(RetentionPrefixTrim) = .empty;
    defer rewrite_trims.deinit(alloc);
    shadow.retention_prefix_trims = self.retention_prefix_trims orelse &rewrite_trims;
    defer shadow.deinit(alloc);

    if (!has_prior_turns and shadow.cursor_col != 1) {
        _ = try appendRawTranscriptEntryClassified(
            &shadow,
            alloc,
            "\n",
            .unknown_raw,
        );
    }

    const card = user_message_card.buildCorrectedUserPromptCardInterruptible(
        alloc,
        user,
        shadow.layout.cols,
        skill_tokens,
        .marker,
        null,
        shadow.locale,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
    defer mem_utils.free(alloc, card);
    try shadow.writeTranscriptBytes(alloc, metrics, card, true);

    const user_copy = try types.dupeUserTurn(alloc, user);
    const admission = try appendUserTurnOwnedWithSkillTokensAndRetention(
        &shadow,
        alloc,
        user_copy,
        skill_tokens,
    );

    try commitAuthoritativeRecordedMutationStateFromEntry(
        self,
        &shadow,
        alloc,
        "atomic_user_prompt_append",
        .preserve_same_epoch,
        if (admission.retention_changed) null else admission.entry_id,
    );
    self.forgetShimmer();
    return admission.entry_id;
}

pub fn appendUserTurnOwned(self: anytype, alloc: Allocator, turn: types.UserTurn) !u32 {
    return appendUserTurnOwnedWithSkillTokens(self, alloc, turn, &.{});
}

pub fn appendUserTurnOwnedWithSkillTokens(
    self: anytype,
    alloc: Allocator,
    turn: types.UserTurn,
    skill_tokens: []const SkillTokenSpan,
) !u32 {
    return (try appendUserTurnOwnedWithSkillTokensAndRetention(
        self,
        alloc,
        turn,
        skill_tokens,
    )).entry_id;
}

const UserTurnAdmission = struct {
    entry_id: u32,
    retention_changed: bool,
};

fn appendUserTurnOwnedWithSkillTokensAndRetention(
    self: anytype,
    alloc: Allocator,
    turn: types.UserTurn,
    skill_tokens: []const SkillTokenSpan,
) !UserTurnAdmission {
    var owned_skill_tokens: []SkillTokenSpan = &.{};
    var handed_off = false;
    errdefer if (!handed_off) {
        types.freeUserTurn(alloc, turn);
        freeSkillTokenSpans(alloc, owned_skill_tokens);
    };
    owned_skill_tokens = try dupeSkillTokenSpans(alloc, skill_tokens);
    const entry_id = self.next_entry_id;
    try self.entries.append(alloc, .{ .user_turn = .{
        .id = entry_id,
        .created_at_ms = io_mod.milliTimestamp(),
        .turn_metadata = entryTurnMetadata(self),
        .turn = turn,
        .skill_tokens = owned_skill_tokens,
    } });
    self.next_entry_id +%= 1;
    handed_off = true;
    const retention_changed = try enforceStructuredRetentionAndReport(
        self,
        alloc,
        entry_id,
    );
    return .{
        .entry_id = entry_id,
        .retention_changed = retention_changed,
    };
}

pub fn appendAssistantTurnEntry(self: anytype, alloc: Allocator) !u32 {
    const entry_id = self.next_entry_id;
    try self.entries.append(alloc, .{ .assistant_turn = .{
        .id = entry_id,
        .created_at_ms = io_mod.milliTimestamp(),
        .turn_metadata = entryTurnMetadata(self),
        .continues_message = continuesAssistantMessage(self.entries.items),
        .segments = .{},
    } });
    self.next_entry_id +%= 1;
    if (!deferCacheRebuild(self)) {
        try enforceStructuredRetention(self, alloc, entry_id);
    }
    return entry_id;
}

/// Takes ownership of `table` only when it returns successfully.
pub fn appendAssistantTableOwned(
    self: anytype,
    alloc: Allocator,
    table: assistant_presentation.TablePayload,
) !u32 {
    if (deferCacheRebuild(self)) {
        const entry_id = self.next_entry_id;
        try self.entries.append(alloc, .{ .assistant_table = .{
            .id = entry_id,
            .created_at_ms = io_mod.milliTimestamp(),
            .turn_metadata = entryTurnMetadata(self),
            .table = table,
        } });
        self.next_entry_id +%= 1;
        return entry_id;
    }
    if (hasCommittedRetentionSource(self)) {
        var shadow = try cloneRecordedMutationState(self, alloc);
        defer shadow.deinit(alloc);
        var trims: std.ArrayList(RetentionPrefixTrim) = .empty;
        defer trims.deinit(alloc);
        shadow.retention_prefix_trims = &trims;
        const id = try appendAssistantTableOwned(&shadow, alloc, table);
        errdefer {
            _ = shadow.entries.pop();
        }
        try commitAuthoritativeRecordedMutationState(self, &shadow, alloc, "assistant_table_append", .preserve_same_epoch);
        return id;
    }
    const entry_id = self.next_entry_id;
    try self.entries.append(alloc, .{ .assistant_table = .{
        .id = entry_id,
        .created_at_ms = io_mod.milliTimestamp(),
        .turn_metadata = entryTurnMetadata(self),
        .table = table,
    } });
    errdefer {
        _ = self.entries.pop();
    }

    const rendered = try transcript_blocks.renderEntriesToBytes(
        alloc,
        self.entries.items,
        self.layout.cols,
        self.command_output_render.styles,
    );
    defer mem_utils.free(alloc, rendered);
    try ensurePaintReservation(self, alloc);
    try rebuildTranscriptFromRendered(self, alloc, rendered, "append_assistant_table");
    try enforceStructuredRetention(self, alloc, entry_id);
    requestTranscriptPaint(self);
    self.next_entry_id +%= 1;
    return entry_id;
}

/// Takes ownership of `block` only when it returns successfully.
pub fn appendAssistantCodeBlockOwned(
    self: anytype,
    alloc: Allocator,
    block: assistant_presentation.CodeBlockPayload,
) !u32 {
    if (deferCacheRebuild(self)) {
        const entry_id = self.next_entry_id;
        try self.entries.append(alloc, .{ .assistant_code_block = .{
            .id = entry_id,
            .created_at_ms = io_mod.milliTimestamp(),
            .turn_metadata = entryTurnMetadata(self),
            .block = block,
        } });
        self.next_entry_id +%= 1;
        return entry_id;
    }
    if (hasCommittedRetentionSource(self)) {
        var shadow = try cloneRecordedMutationState(self, alloc);
        defer shadow.deinit(alloc);
        var trims: std.ArrayList(RetentionPrefixTrim) = .empty;
        defer trims.deinit(alloc);
        shadow.retention_prefix_trims = &trims;
        const id = try appendAssistantCodeBlockOwned(&shadow, alloc, block);
        errdefer {
            _ = shadow.entries.pop();
        }
        try commitAuthoritativeRecordedMutationState(self, &shadow, alloc, "assistant_code_append", .preserve_same_epoch);
        return id;
    }
    const entry_id = self.next_entry_id;
    try self.entries.append(alloc, .{ .assistant_code_block = .{
        .id = entry_id,
        .created_at_ms = io_mod.milliTimestamp(),
        .turn_metadata = entryTurnMetadata(self),
        .block = block,
    } });
    errdefer {
        _ = self.entries.pop();
    }

    const rendered = try transcript_blocks.renderEntriesToBytes(
        alloc,
        self.entries.items,
        self.layout.cols,
        self.command_output_render.styles,
    );
    defer mem_utils.free(alloc, rendered);
    try ensurePaintReservation(self, alloc);
    try rebuildTranscriptFromRendered(self, alloc, rendered, "append_assistant_code_block");
    try enforceStructuredRetention(self, alloc, entry_id);
    requestTranscriptPaint(self);
    self.next_entry_id +%= 1;
    return entry_id;
}

pub fn appendAssistantThematicRule(self: anytype, alloc: Allocator) !u32 {
    if (deferCacheRebuild(self)) {
        const entry_id = self.next_entry_id;
        try self.entries.append(alloc, .{ .assistant_thematic_rule = .{
            .id = entry_id,
            .created_at_ms = io_mod.milliTimestamp(),
            .turn_metadata = entryTurnMetadata(self),
        } });
        self.next_entry_id +%= 1;
        return entry_id;
    }
    if (hasCommittedRetentionSource(self)) {
        var shadow = try cloneRecordedMutationState(self, alloc);
        defer shadow.deinit(alloc);
        var trims: std.ArrayList(RetentionPrefixTrim) = .empty;
        defer trims.deinit(alloc);
        shadow.retention_prefix_trims = &trims;
        const id = try appendAssistantThematicRule(&shadow, alloc);
        try commitAuthoritativeRecordedMutationState(self, &shadow, alloc, "assistant_rule_append", .preserve_same_epoch);
        return id;
    }
    const entry_id = self.next_entry_id;
    try self.entries.append(alloc, .{ .assistant_thematic_rule = .{
        .id = entry_id,
        .created_at_ms = io_mod.milliTimestamp(),
        .turn_metadata = entryTurnMetadata(self),
    } });
    errdefer {
        _ = self.entries.pop();
    }

    const rendered = try transcript_blocks.renderEntriesToBytes(
        alloc,
        self.entries.items,
        self.layout.cols,
        self.command_output_render.styles,
    );
    defer mem_utils.free(alloc, rendered);
    try ensurePaintReservation(self, alloc);
    try rebuildTranscriptFromRendered(self, alloc, rendered, "append_assistant_thematic_rule");
    try enforceStructuredRetention(self, alloc, entry_id);
    requestTranscriptPaint(self);
    self.next_entry_id +%= 1;
    return entry_id;
}

/// Appends one visual card holding the block's wire JSON. The entry owns
/// `block_json` on success; the caller keeps it on failure.
pub fn appendVisualCardOwned(self: anytype, alloc: Allocator, block_json: []const u8) !u32 {
    if (deferCacheRebuild(self)) {
        const entry_id = try insertVisualCardEntry(self, alloc, block_json, io_mod.milliTimestamp());
        self.replaceable_last_line = false;
        return entry_id;
    }
    if (hasCommittedRetentionSource(self)) {
        var shadow = try cloneRecordedMutationState(self, alloc);
        defer shadow.deinit(alloc);
        var trims: std.ArrayList(RetentionPrefixTrim) = .empty;
        defer trims.deinit(alloc);
        shadow.retention_prefix_trims = &trims;
        const id = try appendVisualCardOwned(&shadow, alloc, block_json);
        errdefer {
            _ = shadow.entries.pop();
        }
        try commitAuthoritativeRecordedMutationState(self, &shadow, alloc, "visual_card_append", .preserve_same_epoch);
        return id;
    }
    const entry_id = try insertVisualCardEntry(self, alloc, block_json, io_mod.milliTimestamp());
    errdefer {
        _ = self.entries.pop();
        self.next_entry_id -%= 1;
    }
    const rendered = try transcript_blocks.renderEntriesToBytes(
        alloc,
        self.entries.items,
        self.layout.cols,
        self.command_output_render.styles,
    );
    defer mem_utils.free(alloc, rendered);
    try ensurePaintReservation(self, alloc);
    try rebuildTranscriptFromRendered(self, alloc, rendered, "append_visual_card");
    try enforceStructuredRetention(self, alloc, entry_id);
    self.replaceable_last_line = false;
    requestTranscriptPaint(self);
    return entry_id;
}

/// Entry-only half of `appendVisualCardOwned` for detached projections. The
/// entry owns `block_json` on success; the caller keeps it on failure.
pub fn insertVisualCardEntry(self: anytype, alloc: Allocator, block_json: []const u8, created_at_ms: i64) !u32 {
    try self.entries.ensureUnusedCapacity(alloc, 1);
    const entry_id = self.next_entry_id;
    self.entries.appendAssumeCapacity(.{ .visual_card = .{
        .id = entry_id,
        .created_at_ms = created_at_ms,
        .turn_metadata = entryTurnMetadata(self),
        .block_json = block_json,
    } });
    self.next_entry_id +%= 1;
    return entry_id;
}

/// Appends a turn's step checklist after its final answer. The answer
/// itself is left exactly as it streamed. `checklist` is borrowed; no-op
/// without steps.
pub fn appendTurnOutline(
    self: anytype,
    alloc: Allocator,
    checklist: ?types.TurnChecklist,
    duration_ms: ?u64,
) !void {
    const value = checklist orelse return;
    if (value.steps.len == 0) return;
    if (deferCacheRebuild(self)) {
        try self.assertCanMutateTranscript();
        _ = try insertTurnOutlineEntries(self, alloc, checklist, duration_ms, io_mod.milliTimestamp());
        self.replaceable_last_line = false;
        return;
    }
    if (hasCommittedRetentionSource(self)) {
        var shadow = try cloneRecordedMutationState(self, alloc);
        defer shadow.deinit(alloc);
        var trims: std.ArrayList(RetentionPrefixTrim) = .empty;
        defer trims.deinit(alloc);
        shadow.retention_prefix_trims = &trims;
        try appendTurnOutline(&shadow, alloc, checklist, duration_ms);
        try commitAuthoritativeRecordedMutationState(self, &shadow, alloc, "turn_outline", .preserve_same_epoch);
        return;
    }
    try self.assertCanMutateTranscript();
    const last_id = (try insertTurnOutlineEntries(self, alloc, checklist, duration_ms, io_mod.milliTimestamp())).?;
    self.replaceable_last_line = false;
    const rendered = try transcript_blocks.renderEntriesToBytes(
        alloc,
        self.entries.items,
        self.layout.cols,
        self.command_output_render.styles,
    );
    defer mem_utils.free(alloc, rendered);
    try ensurePaintReservation(self, alloc);
    try rebuildTranscriptFromRendered(self, alloc, rendered, "append_turn_outline");
    try enforceStructuredRetention(self, alloc, last_id);
    self.recomputeCursorFromTranscript();
    requestTranscriptPaint(self);
}

/// Entry-only half of `appendTurnOutline` for detached projections that
/// render later. Returns the id of the inserted entry, if any.
pub fn insertTurnOutlineEntries(
    self: anytype,
    alloc: Allocator,
    checklist: ?types.TurnChecklist,
    duration_ms: ?u64,
    created_at_ms: i64,
) !?u32 {
    const value = checklist orelse return null;
    if (value.steps.len == 0) return null;
    try self.entries.ensureUnusedCapacity(alloc, 1);
    const owned = try types.dupeTurnChecklist(alloc, value);
    const entry_id = self.next_entry_id;
    self.entries.appendAssumeCapacity(.{ .turn_outline = .{
        .id = entry_id,
        .created_at_ms = created_at_ms,
        .turn_metadata = entryTurnMetadata(self),
        .checklist = owned,
        .duration_ms = duration_ms,
    } });
    self.next_entry_id +%= 1;
    return entry_id;
}

/// Whether prose appended now continues the assistant message already at
/// the tail: the trailing run of visible assistant tables, code blocks, and
/// rules reaches back to visible prose before any other entry. Such prose
/// stays under that message's single `●`.
pub fn continuesAssistantMessage(entries: []const TranscriptEntry) bool {
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        switch (entries[index]) {
            inline else => |payload| if (payload.inline_hidden) continue,
        }
        switch (entries[index]) {
            .assistant_turn => return true,
            .assistant_table, .assistant_code_block, .assistant_thematic_rule => {},
            else => return false,
        }
    }
    return false;
}

pub fn lookupAssistantSegments(self: anytype, id: u32) ?*AssistantTurnSegments {
    for (self.entries.items) |*entry| {
        switch (entry.*) {
            .assistant_turn => |*e| if (e.id == id) return &e.segments,
            else => {},
        }
    }
    return null;
}

pub fn tailAssistantSegments(self: anytype) ?*AssistantTurnSegments {
    if (self.entries.items.len == 0) return null;
    const last = &self.entries.items[self.entries.items.len - 1];
    return switch (last.*) {
        .assistant_turn => |*e| if (e.inline_hidden) null else &e.segments,
        else => null,
    };
}

const AssistantStreamAdmission = struct {
    entry_id: u32,
    opened_new_turn: bool,
};

fn commitAssistantStreamChunkFast(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    text: []const u8,
) !AssistantStreamAdmission {
    const tail_segments = tailAssistantSegments(self);
    const entry_id = if (tail_segments != null)
        self.entries.items[self.entries.items.len - 1].id()
    else
        self.next_entry_id;

    var pending_segments: AssistantTurnSegments = .{};
    defer pending_segments.deinit(alloc);
    if (tail_segments) |segments| {
        try segments.text.ensureUnusedCapacity(alloc, text.len);
    } else {
        try pending_segments.text.appendSlice(alloc, text);
        try self.entries.ensureUnusedCapacity(alloc, 1);
    }

    const transcript_capacity = @min(
        self.max_transcript_bytes,
        self.transcript.items.len +| text.len,
    );
    try self.transcript.ensureTotalCapacity(alloc, transcript_capacity);
    try self.writeTranscriptBytesFrom(alloc, metrics, text, true, entry_id);

    if (tail_segments) |segments| {
        segments.text.appendSliceAssumeCapacity(text);
    } else {
        self.entries.appendAssumeCapacity(.{ .assistant_turn = .{
            .id = entry_id,
            .created_at_ms = io_mod.milliTimestamp(),
            .turn_metadata = entryTurnMetadata(self),
            .continues_message = continuesAssistantMessage(self.entries.items),
            .segments = pending_segments,
        } });
        pending_segments = .{};
        self.next_entry_id +%= 1;
    }

    return .{
        .entry_id = entry_id,
        .opened_new_turn = tail_segments == null,
    };
}

test "rewrite publication keeps unpainted continuation out of the committed source and survives retirement failure" {
    try checkRewritePublicationContinuation(false, false);
    try checkRewritePublicationContinuation(true, false);
    try checkRewritePublicationContinuation(false, true);
}

fn checkRewritePublicationContinuation(command: bool, retire: bool) !void {
    const alloc = std.testing.allocator;
    const Runtime = @import("runtime.zig").TranscriptRuntime;
    var runtime = Runtime{
        .stdout_file = std.Io.File.stdout(),
        .layout = .{ .cols = 40, .rows = 12, .content_bottom = 8, .divider_top_row = 9, .input_row = 10, .divider_bottom_row = 11, .hint_row = 12 },
        .detached_commit_alloc = alloc,
        .committed_frame_layout = .{ .terminal_cols = 40, .terminal_rows = 12 },
    };
    defer runtime.deinit(alloc);
    var metrics: Metrics = .{};
    if (command) {
        const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "rewrite-command" };
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .reconciles_provisional_call_id = null,
            .tool_name = "run_command",
            .activity_kind = .command,
            .arguments_json = "{\"command\":\"printf committed\"}",
        } });
        try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, id, .stdout, "COMMITTED_RAW\n", true);
        _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = id,
            .outcome = .{ .kind = .completed, .summary = "Ran printf committed" },
        } });
    } else {
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, "COMMITTED_RAW", .unknown_raw);
    }
    var before = try source_preparation.prepareRetentionSource(&runtime, alloc);
    defer before.deinit(alloc);
    if (command) {
        try std.testing.expect(std.mem.find(u8, before.bytes, "Ran 1 command") != null);
        try std.testing.expect(std.mem.find(u8, before.bytes, "COMMITTED_RAW") == null);
    }
    runtime.transcript_commit_state = .{ .stable = .{
        .flow = try mem_utils.dupe(alloc, before.bytes),
        .retention_identity = try source_preparation.RetentionIdentity.capture(&runtime, alloc, &before),
        .visual_offset = 0,
        .history_visual_offset = 0,
        .total_visual_rows = 1,
        .selection = .{ .start_line = 0, .top_row = 1, .bottom_row = 8, .partial_skip_rows = 0, .line_count = 1 },
        .cursor_row = 1,
        .cursor_col = 14,
        .occupied_last_row = 1,
        .occupied_last_row_blank = false,
        .layout_id = 0,
    } };
    var next = try cloneRecordedMutationState(&runtime, alloc);
    defer next.deinit(alloc);
    try std.testing.expect(before.bytes.len > 0 and before.line_provenance.len > 0);
    if (retire) {
        var entry = next.entries.pop().?;
        entry.deinit(alloc);
        next.transcript.clearRetainingCapacity();
    } else if (command) {
        const line = &next.command_output_blocks.items[0].lines.items[0];
        const text = try std.mem.concat(alloc, u8, &.{ line.text, "_UNPAINTED_APPEND" });
        mem_utils.free(alloc, line.text);
        line.text = text;
        next.command_output_blocks.items[0].retained_text_bytes += "_UNPAINTED_APPEND".len;
        var appended = try source_preparation.prepareRetentionSource(&next, alloc);
        defer appended.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, line.text, "_UNPAINTED_APPEND") != null);
        try std.testing.expect(std.mem.find(u8, appended.bytes, "_UNPAINTED_APPEND") == null);
    } else {
        const replacement = try mem_utils.dupe(alloc, "COMMITTED_RAW_UNPAINTED_APPEND");
        mem_utils.free(alloc, next.entries.items[0].raw_bytes.bytes);
        next.entries.items[0].raw_bytes.bytes = replacement;
    }
    const diagnostic = runtime.transcriptCommitDiagnostic();
    const flow_ptr = runtime.transcript_commit_state.stable.flow.ptr;
    const identity_ptr = runtime.transcript_commit_state.stable.retention_identity.lines.ptr;
    var failures: usize = 0;
    while (failures < 1024) : (failures += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = failures });
        const rebased = rebaseTranscriptRewrite(&runtime, &next, failing.allocator(), &.{}, null) catch |err| {
            if (err != error.OutOfMemory and err != error.WriteFailed) return err;
            try std.testing.expect(failing.has_induced_failure);
            try std.testing.expectEqualDeep(diagnostic, runtime.transcriptCommitDiagnostic());
            try std.testing.expectEqual(flow_ptr, runtime.transcript_commit_state.stable.flow.ptr);
            try std.testing.expectEqual(identity_ptr, runtime.transcript_commit_state.stable.retention_identity.lines.ptr);
            try std.testing.expectEqualStrings(before.bytes, runtime.transcript_commit_state.stable.flow);
            continue;
        };
        try std.testing.expect(rebased);
        break;
    }
    try std.testing.expect(failures > 0 and failures < 1024);
    try std.testing.expectEqualStrings(before.bytes, runtime.transcript_commit_state.stable.flow);
    if (retire) {
        try std.testing.expectEqualSlices(u32, &.{1}, runtime.transcript_commit_state.stable.retention_identity.publication_entries);
        var no_allocations = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        for (0..16) |_| try std.testing.expect(!try settleTranscriptPublication(&runtime, no_allocations.allocator(), null));
        try std.testing.expectEqual(@as(usize, 0), no_allocations.allocations);
        const Pending = struct {
            fn check(_: *anyopaque) bool {
                return true;
            }
        };
        var checkpoint = build_checkpoint.BuildCheckpoint.init(&runtime, Pending.check);
        const before_interrupt = runtime.transcriptCommitDiagnostic();
        try std.testing.expectError(error.InputPending, runtime.cachedTranscriptSourceInterruptible(no_allocations.allocator(), &checkpoint));
        try std.testing.expectEqualDeep(before_interrupt, runtime.transcriptCommitDiagnostic());
        try std.testing.expectEqual(@as(usize, 0), no_allocations.allocations);
    }
}

test "rewrite publication recovering partial trim is atomic across allocation failure" {
    const alloc = std.testing.allocator;
    const Runtime = @import("runtime.zig").TranscriptRuntime;
    var runtime = Runtime{
        .stdout_file = std.Io.File.stdout(),
        .layout = .{ .cols = 40, .rows = 12, .content_bottom = 8, .divider_top_row = 9, .input_row = 10, .divider_bottom_row = 11, .hint_row = 12 },
        .detached_commit_alloc = alloc,
        .committed_frame_layout = .{ .terminal_cols = 40, .terminal_rows = 12 },
    };
    defer runtime.deinit(alloc);
    const text = "COMMITTED_RAW";
    const id = try runtime.appendRawTranscriptEntryClassified(alloc, text, .unknown_raw);
    var before = try source_preparation.prepareRetentionSource(&runtime, alloc);
    defer before.deinit(alloc);
    var identity = try source_preparation.RetentionIdentity.capture(&runtime, alloc, &before);
    errdefer identity.deinit(alloc);
    identity.publication_entries = try alloc.dupe(u32, &.{id});
    identity.publication_release_floor = 1;
    runtime.transcript_commit_state = .{ .recovering = .{
        .flow = try alloc.dupe(u8, before.bytes),
        .retention_identity = identity,
        .attempt_cols = 40,
        .attempt_total_visual_rows = 1,
        .materialized_visual_rows = 1,
        .materialized_flow_len = before.bytes.len,
        .tracks_semantic_progress = true,
        .presentation_valid = true,
    } };
    identity = .{};
    const first_trim = try alloc.dupe(u8, text[3..]);
    alloc.free(runtime.entries.items[0].raw_bytes.bytes);
    runtime.entries.items[0].raw_bytes.bytes = first_trim;
    var next = try cloneRecordedMutationState(&runtime, alloc);
    defer next.deinit(alloc);
    const second_trim = try alloc.dupe(u8, text[6..]);
    alloc.free(next.entries.items[0].raw_bytes.bytes);
    next.entries.items[0].raw_bytes.bytes = second_trim;
    const receipt = runtime.transcript_commit_state.recovering;
    var failures: usize = 0;
    while (failures < 1024) : (failures += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = failures });
        _ = rebaseTranscriptRewrite(&runtime, &next, failing.allocator(), &.{.{ .entry_id = id, .bytes = 3 }}, null) catch |err| {
            if (err != error.OutOfMemory and err != error.WriteFailed) return err;
            try std.testing.expect(failing.has_induced_failure);
            try std.testing.expectEqualDeep(receipt, runtime.transcript_commit_state.recovering);
            continue;
        };
        break;
    }
    try std.testing.expect(failures > 0 and failures < 1024);
    try std.testing.expectEqualStrings(text, runtime.transcript_commit_state.recovering.flow);
    try std.testing.expectEqual(receipt.materialized_flow_len, runtime.transcript_commit_state.recovering.materialized_flow_len);
}

pub fn settleTranscriptPublication(self: anytype, alloc: Allocator, checkpoint: ?*build_checkpoint.BuildCheckpoint) !bool {
    try build_checkpoint.poll(checkpoint);
    const identity = self.committedRetentionIdentity() orelse return false;
    if (identity.publication_entries.len == 0 or self.fullTranscriptActive() or self.pending_resume_source != null) return false;
    if (self.transcriptCommitDiagnostic().history_visual_offset < identity.publication_release_floor) return false;
    var before = (try self.prepareCommittedRetentionSourceInterruptible(alloc, checkpoint)) orelse return false;
    defer before.deinit(alloc);
    var released: EntryIdSet = .empty;
    defer released.deinit(alloc);
    for (identity.publication_entries) |id| try released.put(alloc, id, {});
    var owner: ?u32 = null;
    const history = self.transcriptCommitDiagnostic().history_visual_offset;
    for (before.line_provenance, 0..) |line, index| {
        owner = source_preparation.publication_owner(owner, line);
        if (before.transcript_visual_row_offsets[index + 1] <= history) continue;
        if (owner) |id| _ = released.remove(id);
    }
    if (released.count() == 0) return false;
    _ = try rebaseTranscriptRewrite(self, self, alloc, &.{}, checkpoint);
    requestTranscriptPaint(self);
    return true;
}

fn finalizedPublicationEntry(self: anytype, next: anytype, entry: TranscriptEntry) bool {
    if (replaceableEntryId(next) == entry.id()) return false;
    return switch (entry) {
        .raw_bytes => |raw| !raw.inline_hidden and !raw.lifecycle_pinned and switch (raw.class) {
            .tool_status, .command_output, .subagent_status, .welcome => false,
            .turn_summary, .diff_block, .question_resolution, .turn_cancellation, .unknown_raw => true,
        },
        .semantic_notice => |notice| !notice.inline_hidden and !notice.pending_replacement,
        .assistant_turn => |assistant| !assistant.inline_hidden and
            (next.entries.items.len == 0 or next.entries.items[next.entries.items.len - 1].id() != entry.id() or !self.transcript_release.assistant_tail_writable),
        .user_turn => |user| !user.inline_hidden,
        .assistant_table, .assistant_code_block, .assistant_thematic_rule, .turn_outline, .visual_card => true,
    };
}

fn rebaseTranscriptRewrite(self: anytype, next: anytype, alloc: Allocator, prefix_trims: []const RetentionPrefixTrim, checkpoint: ?*build_checkpoint.BuildCheckpoint) !bool {
    try build_checkpoint.poll(checkpoint);
    const cols = self.retentionSourceCols() orelse return false;
    const committed_identity = self.committedRetentionIdentity() orelse return false;
    if (committed_identity.lines.len == 0) return false;
    var before = (try self.prepareCommittedRetentionSourceInterruptible(alloc, checkpoint)) orelse return false;
    defer before.deinit(alloc);

    // Project only surviving committed entries. An empty intersection must not
    // fall back to the new mutation's cache and admit unpainted append bytes.
    try build_checkpoint.poll(checkpoint);
    var retained = try cloneMutationState(next, alloc);
    defer retained.deinit(alloc);
    retained.layout.cols = cols;
    retained.full_transcript.depth = .inline_mode;
    var previous_ids: EntryIdSet = .empty;
    defer previous_ids.deinit(alloc);
    for (committed_identity.lines) |identity| {
        if (identity == .entry) try previous_ids.put(alloc, identity.entry.entry_id, {});
    }
    const CommittedText = struct { bytes: usize, index: ?usize = null };
    var committed_texts: std.AutoHashMapUnmanaged(u32, CommittedText) = .empty;
    defer committed_texts.deinit(alloc);
    for (committed_identity.text_extents) |extent| {
        try previous_ids.put(alloc, extent.entry_id, {});
        try committed_texts.put(alloc, extent.entry_id, .{ .bytes = extent.bytes });
    }
    for (self.entries.items, 0..) |entry, index| {
        if (committed_texts.getPtr(entry.id())) |text| text.index = index;
    }
    var write_index: usize = 0;
    for (retained.entries.items, 0..) |entry, read_index| {
        if (!previous_ids.contains(entry.id())) {
            var removed = entry;
            removed.deinit(alloc);
            continue;
        }
        if (write_index != read_index) {
            retained.entries.items[write_index] = entry;
        }
        write_index += 1;
    }
    retained.entries.items.len = write_index;
    var entry_rows: std.ArrayList(source_preparation.RetentionEntryRows) = .empty;
    defer {
        for (entry_rows.items) |rows| {
            if (rows.assistant_before) |value| {
                var map = value;
                map.deinit(alloc);
            } else mem_utils.free(alloc, rows.before);
            if (rows.assistant_retained) |value| {
                var map = value;
                map.deinit(alloc);
            } else mem_utils.free(alloc, rows.retained);
        }
        entry_rows.deinit(alloc);
    }
    for (retained.entries.items) |*entry| {
        try build_checkpoint.consume(checkpoint, entryRetainedBytes(entry.*));
        var removed: usize = 0;
        for (prefix_trims) |trim| if (trim.entry_id == entry.id()) {
            removed += trim.bytes;
        };
        // Lifecycle status replaces an existing presentation. Other raw entries
        // may have grown since the last frame and must retain its byte extent.
        if (entry.* == .raw_bytes and entry.raw_bytes.class != .tool_status) {
            const committed = committed_texts.get(entry.id()) orelse continue;
            const old_index = committed.index orelse continue;
            const old_bytes = self.entries.items[old_index].raw_bytes.bytes;
            const committed_bytes = old_bytes[0..@min(committed.bytes, old_bytes.len)];
            const bytes = try mem_utils.dupe(alloc, committed_bytes[@min(removed, committed_bytes.len)..]);
            mem_utils.free(alloc, entry.raw_bytes.bytes);
            entry.raw_bytes.bytes = bytes;
        }
        if (entry.* == .raw_bytes and removed > 0) {
            const old_index = (committed_texts.get(entry.id()) orelse continue).index orelse continue;
            const old_bytes = self.entries.items[old_index].raw_bytes.bytes;
            const before_rows = try render_engine.viewport_selection.buildHardLineStarts(alloc, old_bytes);
            errdefer before_rows.deinit(alloc);
            const retained_rows = try render_engine.viewport_selection.buildHardLineStarts(alloc, entry.raw_bytes.bytes);
            errdefer retained_rows.deinit(alloc);
            try entry_rows.append(alloc, .{
                .entry_id = entry.id(),
                .removed_bytes = removed,
                .before = before_rows.starts,
                .retained = retained_rows.starts,
                .raw_before = old_bytes,
                .raw_retained = entry.raw_bytes.bytes,
            });
        }
        if (entry.* != .assistant_turn) continue;
        const committed = committed_texts.get(entry.id()) orelse continue;
        const old_index = committed.index orelse continue;
        const old = &self.entries.items[old_index].assistant_turn.segments;
        const committed_len = @min(committed.bytes, old.text.items.len);
        const committed_text = old.text.items[0..committed_len];
        const bytes = committed_text[@min(removed, committed_text.len)..];
        try entry.assistant_turn.segments.text.resize(alloc, bytes.len);
        @memcpy(entry.assistant_turn.segments.text.items, bytes);
        if (removed > 0) {
            const marked = !entry.assistant_turn.continues_message;
            var before_map = try assistant_wrap.retentionSourceMap(alloc, committed_text, cols, marked);
            errdefer before_map.deinit(alloc);
            var retained_map = try assistant_wrap.retentionSourceMap(alloc, bytes, cols, marked);
            errdefer retained_map.deinit(alloc);
            try entry_rows.append(alloc, .{
                .entry_id = entry.id(),
                .removed_bytes = removed,
                .before = before_map.rows.items,
                .retained = retained_map.rows.items,
                .assistant_before = before_map,
                .assistant_retained = retained_map,
            });
        }
    }
    var after = try source_preparation.prepareTranscriptSourceInterruptible(&retained, alloc, null, null, null, checkpoint);
    defer after.deinit(alloc);
    try after.ensureLineIndexInterruptible(alloc, checkpoint);
    var next_ids: EntryIdSet = .empty;
    defer next_ids.deinit(alloc);
    try rebuildEntryIdSet(next, alloc, &next_ids);
    var retiring: EntryIdSet = .empty;
    defer retiring.deinit(alloc);
    for (committed_identity.publication_entries) |id| try retiring.put(alloc, id, {});
    const history = self.transcriptCommitDiagnostic().history_visual_offset;
    const history_byte = before.byteAtVisualOffset(history);
    const publication_limit: ?usize = switch (self.transcript_commit_state) {
        .recovering => |receipt| receipt.materialized_flow_len,
        .stable, .invalid => null,
    };
    for (self.entries.items) |entry| {
        if (!finalizedPublicationEntry(self, next, entry)) continue;
        if (publication_limit) |limit| {
            const start = for (before.line_provenance, 0..) |line, index| {
                if (line == .entry and line.entry.entry_id == entry.id()) break before.hard_line_starts[index];
            } else continue;
            if (start >= limit) continue;
        }
        if (!next_ids.contains(entry.id())) {
            try retiring.put(alloc, entry.id(), {});
            continue;
        }
        for (entry_rows.items) |rows| {
            if (rows.entry_id != entry.id()) continue;
            const start = for (before.line_provenance, 0..) |line, index| {
                if (line == .entry and line.entry.entry_id == entry.id()) break before.hard_line_starts[index];
            } else continue;
            const removed_end = start + if (rows.assistant_before) |map| map.renderedAt(rows.removed_bytes) else rows.removed_bytes;
            if (removed_end > history_byte) try retiring.put(alloc, entry.id(), {});
            break;
        }
    }
    var publication_entries: std.ArrayList(u32) = .empty;
    defer publication_entries.deinit(alloc);
    var publication_owner: ?u32 = null;
    for (before.line_provenance, 0..) |line, index| {
        publication_owner = source_preparation.publication_owner(publication_owner, line);
        if (before.transcript_visual_row_offsets[index + 1] <= history) continue;
        if (publication_owner) |id| {
            if (retiring.remove(id)) try publication_entries.append(alloc, id);
        }
    }
    try source_preparation.preservePublicationEntries(alloc, &before, &after, publication_entries.items, publication_limit, checkpoint);
    var mapping_rows: std.ArrayList(source_preparation.RetentionEntryRows) = .empty;
    defer mapping_rows.deinit(alloc);
    for (entry_rows.items) |rows| {
        if (std.mem.findScalar(u32, publication_entries.items, rows.entry_id) == null) try mapping_rows.append(alloc, rows);
    }
    var mapping = try source_preparation.RetentionRebase.init(alloc, &before, &after, mapping_rows.items);
    defer mapping.deinit(alloc);
    var retained_identity = try source_preparation.RetentionIdentity.capture(&retained, alloc, &after);
    defer retained_identity.deinit(alloc);
    try build_checkpoint.poll(checkpoint);
    try self.rebaseRetainedTranscript(alloc, mapping, retained_identity);
    return true;
}

pub fn streamAssistantChunk(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    text: []const u8,
) !u32 {
    if (text.len > 0) try self.assertCanMutateTranscript();

    const prior_entry_count = self.entries.items.len;
    const prior_tail_kind: []const u8 = if (prior_entry_count == 0)
        "empty"
    else switch (self.entries.items[prior_entry_count - 1]) {
        .raw_bytes => "raw_bytes",
        .semantic_notice => "semantic_notice",
        .user_turn => "user_turn",
        .assistant_turn => "assistant_turn",
        .assistant_table => "assistant_table",
        .assistant_code_block => "assistant_code_block",
        .assistant_thematic_rule => "assistant_thematic_rule",
        .turn_outline => "turn_outline",
        .visual_card => "visual_card",
    };
    const admission = try commitAssistantStreamChunkFast(self, alloc, metrics, text);

    if (admission.opened_new_turn) {
        telemetry.log(
            .debug,
            "transcript.stream_new_turn",
            .{},
            "tail={s} text_bytes={d} entries={d}",
            .{ prior_tail_kind, text.len, prior_entry_count },
        );
    }
    return admission.entry_id;
}

pub fn retintEntriesForTheme(
    self: anytype,
    alloc: Allocator,
    from: shared_theme.Theme,
    to: shared_theme.Theme,
) !void {
    if (from.light == to.light) return;
    try self.assertCanMutateTranscript();

    var token_buf: [theme_retint_field_count]ThemeToken = undefined;
    const tokens = retintTokens(from, to, &token_buf);
    if (tokens.len == 0) return;

    var shadow = try cloneMutationState(self, alloc);
    var rewrite_trims: std.ArrayList(RetentionPrefixTrim) = .empty;
    defer rewrite_trims.deinit(alloc);
    shadow.retention_prefix_trims = self.retention_prefix_trims orelse &rewrite_trims;
    defer shadow.deinit(alloc);

    for (shadow.entries.items) |*entry| {
        switch (entry.*) {
            .raw_bytes => |*raw| {
                if (!themeOwnsRawEntry(raw.class)) continue;
                if (try retintThemeBytes(alloc, raw.bytes, tokens)) |replacement| {
                    mem_utils.free(alloc, raw.bytes);
                    raw.bytes = replacement;
                }
            },
            .assistant_turn => |*assistant| {
                if (try retintThemeBytes(alloc, assistant.segments.text.items, tokens)) |replacement| {
                    assistant.segments.text.deinit(alloc);
                    assistant.segments.text = .fromOwnedSlice(replacement);
                }
            },
            .semantic_notice, .user_turn, .assistant_table, .assistant_code_block, .assistant_thematic_rule, .turn_outline, .visual_card => {},
        }
    }

    try enforceStructuredRetention(
        &shadow,
        alloc,
        null,
    );
    try rebuildTranscriptCacheFromEntries(&shadow, alloc, "theme retint");
    shadow.recomputeCursorFromTranscript();
    requestTranscriptPaint(&shadow);
    try commitAuthoritativeRecordedMutationState(
        self,
        &shadow,
        alloc,
        "theme retint",
        .preserve_same_epoch,
    );
}

const ThemeToken = struct {
    from: []const u8,
    to: []const u8,
};

fn themeOwnsRawEntry(class: RawEntryClass) bool {
    return switch (class) {
        .welcome,
        .turn_summary,
        .tool_status,
        .diff_block,
        .question_resolution,
        .turn_cancellation,
        .subagent_status,
        => true,
        .command_output, .unknown_raw => false,
    };
}

/// Build the escape rewrite map between two themes by pairing every slot's
/// old escape with its new one, longest first so combined forms match before
/// their fg-only equivalents. When two slots share an old escape but differ
/// in the target (16-color light primary and secondary are both black), the
/// first slot in theme order wins.
fn retintTokens(
    from: shared_theme.Theme,
    to: shared_theme.Theme,
    buf: *[theme_retint_field_count]ThemeToken,
) []const ThemeToken {
    var n: usize = 0;
    for (0..theme_retint_field_count) |index| {
        n = appendTokenPair(
            buf,
            n,
            themeRetintField(&from, index),
            themeRetintField(&to, index),
        );
    }
    sortThemeTokensLongestFirst(buf[0..n]);
    return buf[0..n];
}

const theme_retint_field_count: usize = blk: {
    var count: usize = 0;
    for (@typeInfo(shared_theme.Theme).@"struct".fields) |field| {
        if (field.type == []const u8 and !std.mem.eql(u8, field.name, "name")) count += 1;
    }
    for (@typeInfo(shared_theme.SyntaxPalette).@"struct".fields) |field| {
        if (field.type == []const u8) count += 1;
    }
    break :blk count;
};

/// Keep field dispatch outside the admission loop so each theme slot does not
/// expand another copy of duplicate detection and token insertion.
noinline fn themeRetintField(theme: *const shared_theme.Theme, index: usize) []const u8 {
    comptime var field_index: usize = 0;
    inline for (@typeInfo(shared_theme.Theme).@"struct".fields) |field| {
        if (comptime field.type == []const u8 and !std.mem.eql(u8, field.name, "name")) {
            if (index == field_index) return @field(theme.*, field.name);
            field_index += 1;
        }
    }
    inline for (@typeInfo(shared_theme.SyntaxPalette).@"struct".fields) |field| {
        if (comptime field.type == []const u8) {
            if (index == field_index) return @field(theme.syntax, field.name);
            field_index += 1;
        }
    }
    unreachable;
}

fn appendTokenPair(buf: *[theme_retint_field_count]ThemeToken, n: usize, from: []const u8, to: []const u8) usize {
    if (from.len == 0 or std.mem.eql(u8, from, to)) return n;
    for (buf[0..n]) |existing| {
        if (std.mem.eql(u8, existing.from, from)) return n;
    }
    buf[n] = .{ .from = from, .to = to };
    return n + 1;
}

fn sortThemeTokensLongestFirst(tokens: []ThemeToken) void {
    if (tokens.len < 2) return;
    // The list is bounded by the theme's fields; a local insertion sort avoids
    // pulling a general block-sort implementation into this cold path.
    for (tokens[1..], 1..) |token, index| {
        var insert_at = index;
        while (insert_at > 0 and token.from.len > tokens[insert_at - 1].from.len) : (insert_at -= 1) {
            tokens[insert_at] = tokens[insert_at - 1];
        }
        tokens[insert_at] = token;
    }
}

fn retintThemeBytes(
    alloc: Allocator,
    bytes: []const u8,
    tokens: []const ThemeToken,
) !?[]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);

    var changed = false;
    var index: usize = 0;
    while (index < bytes.len) {
        for (tokens) |token| {
            if (!std.mem.startsWith(u8, bytes[index..], token.from)) continue;
            try out.writer.writeAll(token.to);
            index += token.from.len;
            changed = true;
            break;
        } else {
            try out.writer.writeByte(bytes[index]);
            index += 1;
        }
    }

    if (!changed) {
        mem_utils.deinitWriter(&out);
        return null;
    }
    return try out.toOwnedSlice();
}

pub fn appendReplaceableTranscriptLine(self: anytype, alloc: Allocator, metrics: *Metrics, text: []const u8) !u32 {
    _ = metrics;
    if (text.len == 0) return 0;

    const start_row = self.cursor_row;
    telemetry.log(.debug, "replace", .{}, "append start_row={d} text_bytes={d} transcript_len_before={d} cols={d}", .{ start_row, text.len, self.transcript.items.len, self.layout.cols });

    const entry_id = try appendReplaceableTranscriptLineSilent(self, alloc, text);
    // Buffer-only — no terminal emit here, so no natural scroll
    // to track. `advanceCursor` still updates `self.cursor_row`
    // (capped) and `self.cursor_col` for between-tick heuristics
    // in `main.zig`; the paint pass owns the authoritative cursor
    // state after the next render.
    _ = self.advanceCursor(text);
    self.replaceable_row = start_row;
    requestTranscriptPaint(self);
    return entry_id;
}

pub fn appendReplaceableTranscriptLineClassified(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    text: []const u8,
    class: RawEntryClass,
) !u32 {
    const entry_id = try appendReplaceableTranscriptLine(self, alloc, metrics, text);
    _ = setRawEntryClass(self, entry_id, class);
    return entry_id;
}

pub fn replaceTrailingTranscriptLine(self: anytype, alloc: Allocator, metrics: *Metrics, text: []const u8) !bool {
    _ = metrics;
    if (!self.replaceable_last_line or text.len == 0) return false;
    if (self.replaceable_start > self.transcript.items.len) return false;

    telemetry.log(.debug, "replace", .{}, "enter replaceable_row={d} replaceable_start={d} old_bytes={d} new_bytes={d} cols={d}", .{ self.replaceable_row, self.replaceable_start, self.transcript.items.len - self.replaceable_start, text.len, self.layout.cols });

    if (!try replaceTrailingTranscriptLineSilent(self, alloc, text)) return false;
    self.recomputeCursorFromTranscript();
    requestTranscriptPaint(self);

    telemetry.log(.debug, "replace", .{}, "exit new_cursor={d},{d}", .{ self.cursor_row, self.cursor_col });
    return true;
}

pub fn appendReplaceableTranscriptLineSilent(self: anytype, alloc: Allocator, text: []const u8) !u32 {
    if (text.len == 0) return 0;
    try self.assertCanMutateTranscript();
    self.transcript_cache_origin_untrimmed = false;
    const appended = try appendCappedWithinCapacity(
        &self.transcript,
        alloc,
        text,
        self.max_transcript_bytes,
        &self.replaceable_last_line,
        &self.replaceable_start,
    );
    self.replaceable_start = self.transcript.items.len - appended;
    self.replaceable_last_line = true;

    // Mirror the replaceable line into the entries list as its own
    // raw_bytes entry. Subsequent replaces target this trailing
    // entry via `replaceTrailingTranscriptLineSilent` so spinners
    // stay a single entry rather than accumulating historical
    // ticks in the entries list.
    const dup = try mem_utils.dupe(alloc, text);
    var handed_off = false;
    errdefer if (!handed_off) mem_utils.free(alloc, dup);
    const entry_id = try appendRawBytesEntry(self, alloc, dup);
    handed_off = true;
    try enforceStructuredRetention(self, alloc, entry_id);
    return entry_id;
}

pub fn appendReplaceableTranscriptLineSilentClassified(self: anytype, alloc: Allocator, text: []const u8, class: RawEntryClass) !u32 {
    const entry_id = try appendReplaceableTranscriptLineSilent(self, alloc, text);
    _ = setRawEntryClass(self, entry_id, class);
    return entry_id;
}

pub fn replaceTrailingTranscriptLineSilent(self: anytype, alloc: Allocator, text: []const u8) !bool {
    if (!self.replaceable_last_line or text.len == 0) return false;

    if (self.replaceable_start > self.transcript.items.len) return false;
    try self.assertCanMutateTranscript();
    self.transcript_cache_origin_untrimmed = false;
    self.transcript.items.len = self.replaceable_start;
    _ = try appendCappedWithinCapacity(
        &self.transcript,
        alloc,
        text,
        self.max_transcript_bytes,
        &self.replaceable_last_line,
        &self.replaceable_start,
    );

    // Mirror: while replaceable is active, the trailing raw_bytes
    // entry represents the replaceable content. Swap its bytes in
    // place so the entry count stays stable across ticks and the
    // spinner remains a single logical entry.
    if (self.entries.items.len > 0) {
        const tail = &self.entries.items[self.entries.items.len - 1];
        if (tail.* == .raw_bytes) {
            const old = tail.raw_bytes.bytes;
            const new_bytes = try mem_utils.dupe(alloc, text);
            mem_utils.free(alloc, old);
            tail.raw_bytes.bytes = new_bytes;
            try enforceStructuredRetention(self, alloc, tail.raw_bytes.id);
        }
    }
    reconcileTranscriptAnchorAfterSourceChange(
        self,
        true,
        "replaceable_tail_replacement",
        .strict,
    );
    return true;
}

pub fn writeNotice(
    self: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    notice: types.SemanticNotice,
    record: bool,
) !void {
    if (transcript_blocks.noticeBodyIsEmpty(notice.body)) return;
    if (record) {
        _ = try appendSemanticNoticeAtomic(self, alloc, notice);
        return;
    }

    const cols: u16 = if (self.layout.cols > 0) self.layout.cols else 80;
    const rendered = try transcript_blocks.renderSemanticNotice(
        alloc,
        notice,
        self.command_output_render.styles,
        cols,
    );
    defer mem_utils.free(alloc, rendered);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    try line.appendSlice(alloc, rendered);
    try line.append(alloc, '\n');
    try self.writeTranscriptBytes(alloc, metrics, line.items, false);
}

pub noinline fn cappedTailStart(bytes: []const u8, limit: usize) usize {
    if (limit == 0) return bytes.len;
    if (bytes.len <= limit) return 0;

    const raw_cut = bytes.len - limit;
    var probe = raw_cut;
    while (probe < bytes.len) : (probe += 1) {
        if (bytes[probe] == '\n') return probe + 1;
    }
    return raw_cut;
}

pub fn appendCappedWithinCapacity(
    list: *std.ArrayList(u8),
    alloc: Allocator,
    text: []const u8,
    cap: usize,
    replaceable_last_line: *bool,
    replaceable_start: *usize,
) !usize {
    if (text.len > cap) {
        const start = cappedTailStart(text, cap);
        telemetry.log(.debug, "transcript_cap", .{}, "oversized write dropped {d} leading bytes (text.len={d} cap={d})", .{ start, text.len, cap });
        list.clearRetainingCapacity();
        replaceable_last_line.* = false;
        replaceable_start.* = 0;
        try list.appendSlice(alloc, text[start..]);
        return text.len - start;
    }

    if (list.items.len > cap - text.len) {
        const target_len = cap - text.len;
        const bytes_to_cut = list.items.len - target_len;
        var cut = bytes_to_cut;
        var probe = cut;
        while (probe < list.items.len) : (probe += 1) {
            if (list.items[probe] == '\n') {
                cut = probe + 1;
                break;
            }
        }

        telemetry.log(.debug, "transcript_cap", .{}, "trimmed {d} leading bytes before append (prior_len={d} text.len={d} cap={d})", .{ cut, list.items.len, text.len, cap });

        const remaining = list.items.len - cut;
        std.mem.copyForwards(u8, list.items[0..remaining], list.items[cut..]);
        list.items.len = remaining;

        if (replaceable_last_line.*) {
            if (replaceable_start.* >= cut) {
                replaceable_start.* -= cut;
            } else {
                telemetry.log(.debug, "transcript.replaceable_flip", .{}, "trim: replaceable span straddled cut, start={d} cut={d}", .{ replaceable_start.*, cut });
                replaceable_last_line.* = false;
                replaceable_start.* = 0;
            }
        }
    }

    try list.appendSlice(alloc, text);
    return text.len;
}

test "appendCappedWithinCapacity keeps latest complete line" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    var replaceable = false;
    var replaceable_start: usize = 0;

    try list.appendSlice(std.testing.allocator, "a\nb\nc\n");
    _ = try appendCappedWithinCapacity(&list, std.testing.allocator, "", 4, &replaceable, &replaceable_start);
    try std.testing.expectEqualStrings("c\n", list.items);
}

test "appendCappedWithinCapacity keeps suffix when no newline" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    var replaceable = false;
    var replaceable_start: usize = 0;

    try list.appendSlice(std.testing.allocator, "abcdefghij");
    _ = try appendCappedWithinCapacity(&list, std.testing.allocator, "", 5, &replaceable, &replaceable_start);
    try std.testing.expectEqualStrings("fghij", list.items);
}

test "cappedTailStart drops trailing newline-only tail" {
    try std.testing.expectEqual(@as(usize, 4), cappedTailStart("abc\n", 2));
}
