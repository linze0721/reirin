// Host contract:
// - fields: command_output_blocks, folded_command_blocks,
//   command_output_display, command_output_render,
//   entries, transcript, transcript_band_dirty, replaceable_last_line,
//   replaceable_start, footer_viewport, viewport_top_row, cursor_row,
//   cursor_col, layout
// - methods: assertCanMutateTranscript, appendRawBytesEntryClassified,
//   attachCommandOutputEntryForLifecycle,
//   writeRecordedCommandOutputChunkAtomic,
//   flushRecordedCommandOutputSummaryAtomic,
//   rebuildTranscriptCacheFromEntries,
//   rebuildTranscriptCacheAfterStructuredRewrite,
//   recomputeCursorFromTranscript, enforceStructuredRetention,
//   enforceStructuredRetentionAndReport

const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const telemetry = @import("../../core/telemetry/telemetry.zig");
const display_width = @import("../../core/shared/display_width.zig");
const io_mod = @import("../../core/shared/io.zig");
const types = @import("../../core/shared/types.zig");
const command_output_content = @import("../../core/tooling/command_output_content.zig");
const render_engine = @import("../render_engine.zig");
const assistant_wrap = @import("../render_engine/assistant_wrap.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const payload_compression = @import("payload_compression.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;
const transcript_blocks = render_engine.transcript_blocks;

const Styles = transcript_blocks.Styles;

fn requestTranscriptPaint(shell: anytype, entry_id: ?u32) void {
    if (entry_id) |dirty_entry_id| {
        shell.markTranscriptCommandOutputDirtyFrom(dirty_entry_id);
    } else {
        shell.markTranscriptCommandOutputDirty();
    }
}

fn commandBlockDirtyEntryId(block: CommandOutputBlock) ?u32 {
    if (block.entry_id) |entry_id| return entry_id;
    if (block.live_entry_ids.items.len > 0) return block.live_entry_ids.items[0];
    if (block.source_entry_ids.items.len > 0) return block.source_entry_ids.items[0];
    for (block.lines.items) |line| {
        if (line.entry_id) |entry_id| return entry_id;
    }
    return null;
}

pub fn openCommandOutputDirtyEntryId(shell: anytype) ?u32 {
    const index = shell.command_output_display.open_command_block orelse return null;
    return commandBlockDirtyEntryId(shell.command_output_blocks.items[index]);
}

pub fn commandOutputDirtyEntryIdForLifecycle(
    shell: anytype,
    lifecycle_id: ?types.ToolLifecycleId,
) ?u32 {
    const index = commandOutputBlockIndexForLifecycle(shell, lifecycle_id) orelse
        return null;
    return commandBlockDirtyEntryId(shell.command_output_blocks.items[index]);
}

pub const CommandOutputLine = struct {
    stream: command_output_content.Stream,
    text: []u8,
    record_ordinal: usize = 0,
    entry_id: ?u32 = null,
    terminated: bool = false,
    visible: bool = true,
};

const command_output_line_descriptor_bytes = @sizeOf(CommandOutputLine);
const command_output_entry_descriptor_bytes = @sizeOf(transcript_blocks.TranscriptEntry);
const command_output_source_id_descriptor_bytes = @sizeOf(u32);

const MaterializedCommandLines = struct {
    lines: []const CommandOutputLine,
    owned: bool,

    pub fn deinit(self: *MaterializedCommandLines, alloc: Allocator) void {
        if (self.owned) {
            for (self.lines) |line| mem_utils.free(alloc, line.text);
            mem_utils.free(alloc, @constCast(self.lines));
        }
        self.* = undefined;
    }
};

pub const MaterializedLines = MaterializedCommandLines;

pub const CompactHeadLine = struct {
    index: usize,
    text: []u8,
};

pub const CompactEntryRecord = struct {
    index: usize,
    line_entry_id: ?u32,
};

pub const CompactSummary = struct {
    head_lines: []CompactHeadLine = &.{},
    entry_records: []CompactEntryRecord = &.{},
    total_visible_lines: usize = 0,
    final_position: ?usize = null,
    source_entry_ids_len: usize = 0,
    live_entry_ids_len: usize = 0,

    pub fn build(alloc: Allocator, block: CommandOutputBlock, lines: []const CommandOutputLine) !CompactSummary {
        var head: std.ArrayList(CompactHeadLine) = .empty;
        errdefer {
            for (head.items) |item| mem_utils.free(alloc, item.text);
            head.deinit(alloc);
        }
        var entries: std.ArrayList(CompactEntryRecord) = .empty;
        errdefer entries.deinit(alloc);
        var total_visible: usize = 0;
        for (lines, 0..) |line, index| {
            if (line.visible) {
                total_visible += 1;
                if (head.items.len < compact_output_row_limit) {
                    const copy = try mem_utils.dupe(alloc, line.text);
                    errdefer mem_utils.free(alloc, copy);
                    try head.append(alloc, .{ .index = index, .text = copy });
                }
            }
            if (commandOutputLineEntryId(block, lines, index) != null) {
                try entries.append(alloc, .{ .index = index, .line_entry_id = line.entry_id });
            }
        }
        return .{
            .head_lines = try head.toOwnedSlice(alloc),
            .entry_records = try entries.toOwnedSlice(alloc),
            .total_visible_lines = total_visible,
            .final_position = finalCommandOutputPosition(block, lines),
            .source_entry_ids_len = block.source_entry_ids.items.len,
            .live_entry_ids_len = block.live_entry_ids.items.len,
        };
    }

    pub fn clone(self: CompactSummary, alloc: Allocator) !CompactSummary {
        const head = try alloc.alloc(CompactHeadLine, self.head_lines.len);
        var built: usize = 0;
        errdefer {
            for (head[0..built]) |item| mem_utils.free(alloc, item.text);
            mem_utils.free(alloc, head);
        }
        for (self.head_lines, 0..) |item, i| {
            head[i] = .{ .index = item.index, .text = try mem_utils.dupe(alloc, item.text) };
            built += 1;
        }
        const entries = try alloc.dupe(CompactEntryRecord, self.entry_records);
        return .{
            .head_lines = head,
            .entry_records = entries,
            .total_visible_lines = self.total_visible_lines,
            .final_position = self.final_position,
            .source_entry_ids_len = self.source_entry_ids_len,
            .live_entry_ids_len = self.live_entry_ids_len,
        };
    }

    pub fn deinit(self: *CompactSummary, alloc: Allocator) void {
        for (self.head_lines) |item| mem_utils.free(alloc, item.text);
        if (self.head_lines.len > 0) mem_utils.free(alloc, self.head_lines);
        if (self.entry_records.len > 0) mem_utils.free(alloc, self.entry_records);
        self.* = .{};
    }
};

pub const CommandOutputBlock = struct {
    pub const MaterializedLines = MaterializedCommandLines;

    entry_id: ?u32 = null,
    lifecycle_id: ?types.ToolLifecycleId = null,
    total_lines: usize = 0,
    retained_text_bytes: usize = 0,
    lines: std.ArrayList(CommandOutputLine) = .empty,
    compressed_lines: ?payload_compression.CompressedCommandLines = null,
    compact_summary: ?CompactSummary = null,
    decoders: [2]command_output_content.Decoder = .{ .{}, .{} },
    open_line_indices: [2]?usize = .{ null, null },
    live_entry_ids: std.ArrayList(u32) = .empty,
    source_entry_ids: std.ArrayList(u32) = .empty,

    pub fn deinit(self: *CommandOutputBlock, alloc: Allocator) void {
        if (self.lifecycle_id) |id| mem_utils.free(alloc, @constCast(id.call_id));
        for (self.lines.items) |line| mem_utils.free(alloc, line.text);
        self.lines.deinit(alloc);
        if (self.compressed_lines) |*compressed| compressed.deinit(alloc);
        if (self.compact_summary) |*summary| summary.deinit(alloc);
        self.live_entry_ids.deinit(alloc);
        self.source_entry_ids.deinit(alloc);
    }

    pub fn lineCount(self: CommandOutputBlock) usize {
        return if (self.compressed_lines) |compressed| compressed.line_count else self.lines.items.len;
    }

    pub fn materializeLines(self: CommandOutputBlock, alloc: Allocator) !MaterializedCommandLines {
        if (self.compressed_lines) |compressed| {
            const decoded = try compressed.decompress(alloc, CommandOutputLine);
            return .{ .lines = decoded, .owned = true };
        }
        return .{ .lines = self.lines.items, .owned = false };
    }

    pub fn compressSealedLines(self: *CommandOutputBlock, alloc: Allocator) void {
        if (self.compressed_lines != null or self.lines.items.len == 0) return;
        var compressed = (payload_compression.CompressedCommandLines.compress(alloc, self.lines.items) catch null) orelse return;
        const summary = CompactSummary.build(alloc, self.*, self.lines.items) catch {
            compressed.deinit(alloc);
            return;
        };
        for (self.lines.items) |line| mem_utils.free(alloc, line.text);
        self.lines.clearAndFree(alloc);
        self.compressed_lines = compressed;
        if (self.compact_summary) |*old| old.deinit(alloc);
        self.compact_summary = summary;
        self.retained_text_bytes = compressed.retainedBytes();
    }

    pub fn ensureDecompressedForMutation(self: *CommandOutputBlock, alloc: Allocator) !void {
        const compressed = self.compressed_lines orelse return;
        const decoded = try compressed.decompress(alloc, CommandOutputLine);
        var list = std.ArrayList(CommandOutputLine).fromOwnedSlice(decoded);
        errdefer {
            for (list.items) |line| mem_utils.free(alloc, line.text);
            list.deinit(alloc);
        }
        if (self.lines.items.len > 0) {
            try list.appendSlice(alloc, self.lines.items);
        }
        self.lines.deinit(alloc);
        self.lines = list;
        var text_bytes: usize = 0;
        for (self.lines.items) |line| text_bytes +|= line.text.len;
        self.retained_text_bytes = text_bytes;
        var old = self.compressed_lines.?;
        old.deinit(alloc);
        self.compressed_lines = null;
        if (self.compact_summary) |*summary| {
            summary.deinit(alloc);
            self.compact_summary = null;
        }
    }

    pub fn canReconstructEntries(self: CommandOutputBlock) bool {
        return self.lineCount() >= self.live_entry_ids.items.len and
            self.lineCount() >= self.source_entry_ids.items.len;
    }
};

pub const FoldedCommandBlock = struct {
    pub const MaterializedLines = MaterializedCommandLines;

    summary_transcript_index: usize = 0,
    summary_entry_id: ?u32 = null,
    lines: std.ArrayList(CommandOutputLine) = .empty,
    compressed_lines: ?payload_compression.CompressedCommandLines = null,

    pub fn deinit(self: *FoldedCommandBlock, alloc: Allocator) void {
        for (self.lines.items) |line| mem_utils.free(alloc, line.text);
        self.lines.deinit(alloc);
        if (self.compressed_lines) |*compressed| compressed.deinit(alloc);
    }

    pub fn lineCount(self: FoldedCommandBlock) usize {
        return if (self.compressed_lines) |compressed| compressed.line_count else self.lines.items.len;
    }

    pub fn materializeLines(self: FoldedCommandBlock, alloc: Allocator) !MaterializedCommandLines {
        if (self.compressed_lines) |compressed| {
            const decoded = try compressed.decompress(alloc, CommandOutputLine);
            return .{ .lines = decoded, .owned = true };
        }
        return .{ .lines = self.lines.items, .owned = false };
    }

    pub fn compressFoldedLines(self: *FoldedCommandBlock, alloc: Allocator) void {
        if (self.compressed_lines != null or self.lines.items.len == 0) return;
        const compressed = (payload_compression.CompressedCommandLines.compress(alloc, self.lines.items) catch null) orelse return;
        for (self.lines.items) |line| mem_utils.free(alloc, line.text);
        self.lines.clearAndFree(alloc);
        self.compressed_lines = compressed;
    }
};

pub const CommandOutputRenderPolicy = struct {
    styles: Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    },
};

pub const compact_output_row_limit: usize = 5;

const CommandOutputEntryProjection = struct {
    entry_id: u32,
    byte_start: usize,
    byte_end: usize,
};

pub const CommandOutputProjection = struct {
    bytes: std.ArrayList(u8) = .empty,
    entries: std.ArrayList(CommandOutputEntryProjection) = .empty,

    pub fn deinit(self: *CommandOutputProjection, alloc: Allocator) void {
        self.bytes.deinit(alloc);
        self.entries.deinit(alloc);
        self.* = undefined;
    }

    pub fn bytesForEntry(self: *const CommandOutputProjection, entry_id: u32) ?[]const u8 {
        for (self.entries.items) |entry| {
            if (entry.entry_id != entry_id) continue;
            return self.bytes.items[entry.byte_start..entry.byte_end];
        }
        return null;
    }
};

pub fn foldedBlockRetainedBytes(block: FoldedCommandBlock) usize {
    if (block.compressed_lines) |compressed| {
        return compressed.retainedBytes();
    }
    var total: usize = 0;
    for (block.lines.items) |line| total += line.text.len;
    return total;
}

pub fn commandOutputBlockRetainedBytes(block: CommandOutputBlock) usize {
    var total: usize = if (block.compressed_lines) |compressed|
        compressed.retainedBytes()
    else blk: {
        var uncompressed = block.retained_text_bytes;
        for (block.lines.items) |line| {
            uncompressed +|= command_output_line_descriptor_bytes;
            if (line.entry_id != null) uncompressed +|= command_output_entry_descriptor_bytes;
        }
        break :blk uncompressed;
    };
    total +|= (block.live_entry_ids.items.len +| block.source_entry_ids.items.len) *|
        command_output_source_id_descriptor_bytes;
    return total;
}

pub fn commandArtifactHandleFromResult(result: []const u8) ?[]const u8 {
    const prefix = "output_file=";
    var truncated = false;
    var has_stdout_bytes = false;
    var has_stderr_bytes = false;
    var lines = std.mem.splitScalar(u8, result, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.eql(u8, line, "<stdout>") or std.mem.eql(u8, line, "<stderr>")) return null;
        if (std.mem.eql(u8, line, "truncated=true")) {
            truncated = true;
            continue;
        }
        if (std.mem.startsWith(u8, line, "stdout_bytes=")) {
            has_stdout_bytes = true;
            continue;
        }
        if (std.mem.startsWith(u8, line, "stderr_bytes=")) {
            has_stderr_bytes = true;
            continue;
        }
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        if (!truncated or !has_stdout_bytes or !has_stderr_bytes) return null;

        const path = line[prefix.len..];
        const handle = std.fs.path.basename(path);
        if (std.mem.startsWith(u8, handle, "reirin-command-") and
            std.mem.endsWith(u8, handle, ".log") and
            !std.mem.endsWith(u8, handle, ".stdout.log") and
            !std.mem.endsWith(u8, handle, ".stderr.log"))
        {
            return handle;
        }
        return null;
    }
    return null;
}

pub fn removeFoldedCommandBlock(shell: anytype, alloc: Allocator, index: usize) void {
    var block = shell.folded_command_blocks.orderedRemove(index);
    block.deinit(alloc);

    if (shell.command_output_display.open_block) |open| {
        if (open == index) {
            shell.command_output_display.open_block = null;
        } else if (open > index) {
            shell.command_output_display.open_block = open - 1;
        }
    }
}

pub fn removeCommandOutputBlock(shell: anytype, alloc: Allocator, index: usize) void {
    var block = shell.command_output_blocks.orderedRemove(index);
    block.deinit(alloc);

    if (shell.command_output_display.open_command_block) |open| {
        if (open == index) {
            shell.command_output_display.open_command_block = null;
        } else if (open > index) {
            shell.command_output_display.open_command_block = open - 1;
        }
    }
}

pub fn resetCommandOutputDisplay(shell: anytype, alloc: Allocator, reason: []const u8) void {
    if (shell.command_output_display.open_command_block) |index| {
        if (shell.command_output_blocks.items[index].entry_id == null) {
            telemetry.log(.debug, "command_output", .{}, "dropping buffered command output lines={d} reason={s}", .{ shell.command_output_blocks.items[index].total_lines, reason });
            removeCommandOutputBlock(shell, alloc, index);
        }
    }
    shell.command_output_display = .{};
}

pub fn setCommandOutputRenderPolicy(shell: anytype, styles: Styles) void {
    shell.command_output_render = .{
        .styles = styles,
    };
}

const PreparedCanonicalRecord = struct {
    text: []u8,
    placeholder: []u8,
};

const PreparedCanonicalBatch = struct {
    block_index: usize,
    stream: command_output_content.Stream,
    records: std.ArrayList(PreparedCanonicalRecord) = .empty,

    fn deinit(self: *PreparedCanonicalBatch, alloc: Allocator) void {
        for (self.records.items) |record| {
            mem_utils.free(alloc, record.text);
            mem_utils.free(alloc, record.placeholder);
        }
        self.records.deinit(alloc);
        self.* = undefined;
    }
};

/// One owner-level decision for both direct and recorded command-output writes.
/// Prepared canonical buffers remain owned by this value until apply transfers
/// them into the transcript block.
pub const PreparedCommandOutputMutation = union(enum) {
    decode,
    canonical_batch: PreparedCanonicalBatch,

    pub fn deinit(self: *PreparedCommandOutputMutation, alloc: Allocator) void {
        switch (self.*) {
            .canonical_batch => |*batch| batch.deinit(alloc),
            .decode => {},
        }
        self.* = undefined;
    }

    pub fn requiresRecordedShadow(self: PreparedCommandOutputMutation) bool {
        return switch (self) {
            .decode => true,
            .canonical_batch => false,
        };
    }
};

pub fn prepareCommandOutputMutation(
    shell: anytype,
    alloc: Allocator,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
) !PreparedCommandOutputMutation {
    const block_index = commandOutputBlockIndexForLifecycle(
        shell,
        lifecycle_id,
    ) orelse
        return .decode;
    const block = &shell.command_output_blocks.items[block_index];

    const stream_index = streamIndex(stream);
    if (!record or
        block.compressed_lines != null or
        block.total_lines < compact_output_row_limit + 1 or
        block.open_line_indices[stream_index] != null)
    {
        return .decode;
    }

    var canonical: command_output_content.CanonicalOutput = .{};
    defer canonical.deinit(alloc);
    try canonical.append(
        alloc,
        switch (stream) {
            .stdout => .stdout,
            .stderr => .stderr,
        },
        text,
    );
    if (canonical.records.items.len == 0) return .decode;
    for (canonical.records.items) |canonical_record| {
        if (!canonical_record.terminated) return .decode;
    }

    var batch = PreparedCanonicalBatch{
        .block_index = block_index,
        .stream = stream,
    };
    errdefer batch.deinit(alloc);
    try batch.records.ensureTotalCapacityPrecise(alloc, canonical.records.items.len);
    for (canonical.records.items) |canonical_record| {
        const owned_text = try mem_utils.dupe(alloc, canonical_record.text.items);
        errdefer mem_utils.free(alloc, owned_text);
        const placeholder = try alloc.alloc(u8, 0);
        batch.records.appendAssumeCapacity(.{
            .text = owned_text,
            .placeholder = placeholder,
        });
    }
    return .{ .canonical_batch = batch };
}

pub fn applyPreparedCommandOutputMutation(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
    mutation: *PreparedCommandOutputMutation,
) !?u32 {
    return applyPreparedCommandOutputMutationAt(
        shell,
        alloc,
        metrics,
        styles,
        lifecycle_id,
        stream,
        text,
        record,
        mutation,
        null,
    );
}

fn applyPreparedCommandOutputMutationAt(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
    mutation: *PreparedCommandOutputMutation,
    created_at_ms: ?i64,
) !?u32 {
    return switch (mutation.*) {
        .decode => applyDecodedCommandOutputMutation(
            shell,
            alloc,
            metrics,
            styles,
            lifecycle_id,
            stream,
            text,
            record,
            created_at_ms,
        ),
        .canonical_batch => |*batch| applyCanonicalCommandOutputBatch(
            shell,
            alloc,
            styles,
            batch,
            created_at_ms,
        ),
    };
}

pub fn applyPreparedCommandOutputMutationInPlace(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
    mutation: *PreparedCommandOutputMutation,
) !?u32 {
    return switch (mutation.*) {
        .decode => applyDecodedCommandOutputMutationInternal(
            shell,
            alloc,
            metrics,
            styles,
            lifecycle_id,
            stream,
            text,
            record,
            null,
            false,
        ),
        .canonical_batch => |*batch| applyCanonicalCommandOutputBatch(
            shell,
            alloc,
            styles,
            batch,
            null,
        ),
    };
}

fn applyDecodedCommandOutputMutation(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
    created_at_ms: ?i64,
) !?u32 {
    return applyDecodedCommandOutputMutationInternal(
        shell,
        alloc,
        metrics,
        styles,
        lifecycle_id,
        stream,
        text,
        record,
        created_at_ms,
        true,
    );
}

fn applyDecodedCommandOutputMutationInternal(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
    created_at_ms: ?i64,
    emit_paint_request: bool,
) !?u32 {
    setCommandOutputRenderPolicy(shell, styles);

    const command_block_index = try ensureOpenCommandOutputBlock(shell, alloc, lifecycle_id);
    const Shell = @TypeOf(shell.*);
    var sink = CommandOutputRecordSink(Shell){
        .shell = shell,
        .alloc = alloc,
        .block_index = command_block_index,
        .stream = stream,
        .record = record,
        .created_at_ms = created_at_ms,
    };
    defer sink.pending_bytes.deinit(alloc);
    const content_stream: command_output_content.Stream = switch (stream) {
        .stdout => .stdout,
        .stderr => .stderr,
    };
    try sink.beginRecord();
    try shell.command_output_blocks.items[command_block_index]
        .decoders[streamIndex(content_stream)]
        .append(text, &sink);
    try sink.flushPending();
    _ = metrics;
    if (emit_paint_request) {
        requestTranscriptPaint(
            shell,
            sink.first_entry_id orelse commandBlockDirtyEntryId(
                shell.command_output_blocks.items[command_block_index],
            ),
        );
    }
    return sink.first_entry_id;
}

fn applyCanonicalCommandOutputBatch(
    shell: anytype,
    alloc: Allocator,
    styles: Styles,
    batch: *PreparedCanonicalBatch,
    created_at_ms: ?i64,
) !?u32 {
    const retained_count = batch.records.items.len;
    try shell.command_output_blocks.items[batch.block_index]
        .lines.ensureUnusedCapacity(alloc, retained_count);
    try shell.command_output_blocks.items[batch.block_index]
        .live_entry_ids.ensureUnusedCapacity(alloc, retained_count);
    try shell.entries.ensureUnusedCapacity(alloc, retained_count);
    const track_render_index = comptime @hasField(@TypeOf(shell.*), "transcript_render_index");
    if (track_render_index and shell.transcript_render_index.valid) {
        try shell.transcript_render_index.slots.ensureUnusedCapacity(alloc, retained_count);
    }

    setCommandOutputRenderPolicy(shell, styles);
    var block = &shell.command_output_blocks.items[batch.block_index];
    const block_first_index = if (track_render_index and shell.transcript_render_index.valid)
        earliestCommandOutputEntryIndex(shell, batch.block_index) orelse shell.entries.items.len
    else
        0;
    var first_entry_id: ?u32 = null;
    const first_record_ordinal = block.total_lines;
    for (batch.records.items, 0..) |prepared_record, record_index| {
        const entry_id = shell.next_entry_id;
        shell.next_entry_id +%= 1;
        shell.entries.appendAssumeCapacity(.{ .raw_bytes = .{
            .id = entry_id,
            .created_at_ms = created_at_ms orelse io_mod.milliTimestamp(),
            .turn_metadata = shell.transcript_turn,
            .bytes = prepared_record.placeholder,
            .class = .command_output,
        } });
        if (track_render_index and shell.transcript_render_index.valid) {
            const tail_slot = if (shell.transcript_render_index.slots.items.len > 0)
                shell.transcript_render_index.slots.items[shell.transcript_render_index.slots.items.len - 1]
            else
                transcript_blocks.EntryRenderCacheSlot{};
            shell.transcript_render_index.slots.appendAssumeCapacity(.{
                .byte_start = tail_slot.byte_end,
                .byte_end = tail_slot.byte_end,
                .sequence_after = tail_slot.sequence_after,
            });
        }
        block.lines.appendAssumeCapacity(.{
            .stream = batch.stream,
            .text = prepared_record.text,
            .record_ordinal = first_record_ordinal +| record_index,
            .entry_id = entry_id,
            .terminated = true,
        });
        block.live_entry_ids.appendAssumeCapacity(entry_id);
        block.retained_text_bytes +|= prepared_record.text.len;
        if (first_entry_id == null) first_entry_id = entry_id;
    }
    batch.records.clearRetainingCapacity();

    block.total_lines +|= retained_count;
    if (track_render_index and shell.transcript_render_index.valid) {
        if (shell.transcript_render_index.dirty_from_index) |existing| {
            shell.transcript_render_index.dirty_from_index = @min(existing, block_first_index);
        } else {
            shell.transcript_render_index.dirty_from_index = block_first_index;
        }
    }
    requestTranscriptPaint(
        shell,
        first_entry_id orelse commandBlockDirtyEntryId(block.*),
    );
    return first_entry_id;
}

pub fn writeCommandOutputChunk(shell: anytype, alloc: Allocator, metrics: *Metrics, styles: Styles, stream: command_output_content.Stream, text: []const u8, record: bool) !void {
    return writeCommandOutputChunkForLifecycle(
        shell,
        alloc,
        metrics,
        styles,
        null,
        stream,
        text,
        record,
    );
}

pub fn writeCommandOutputChunkForLifecycle(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
) !void {
    if (text.len == 0) return;
    const defer_rebuild = if (comptime @hasField(@TypeOf(shell.*), "defer_cache_rebuild")) shell.defer_cache_rebuild else false;
    if (record and !defer_rebuild) {
        const entry_id = try shell.writeRecordedCommandOutputChunkAtomic(
            alloc,
            metrics,
            styles,
            lifecycle_id,
            stream,
            text,
        );
        if (entry_id != null) {
            shell.forgetShimmer();
        }
        return;
    }

    _ = try writeCommandOutputChunkUncommitted(
        shell,
        alloc,
        metrics,
        styles,
        lifecycle_id,
        stream,
        text,
        record,
    );
}

pub fn writeCommandOutputChunkUncommitted(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
) !?u32 {
    return writeCommandOutputChunkAt(
        shell,
        alloc,
        metrics,
        styles,
        lifecycle_id,
        stream,
        text,
        record,
        null,
    );
}

fn writeCommandOutputChunkAt(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
    created_at_ms: ?i64,
) !?u32 {
    var mutation = try prepareCommandOutputMutation(
        shell,
        alloc,
        lifecycle_id,
        stream,
        text,
        record,
    );
    defer mutation.deinit(alloc);
    return applyPreparedCommandOutputMutationAt(
        shell,
        alloc,
        metrics,
        styles,
        lifecycle_id,
        stream,
        text,
        record,
        &mutation,
        created_at_ms,
    );
}

pub fn writeCommandOutputChunkDetached(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
    record: bool,
    created_at_ms: i64,
) !?u32 {
    return writeCommandOutputChunkAt(
        shell,
        alloc,
        metrics,
        styles,
        lifecycle_id,
        stream,
        text,
        record,
        created_at_ms,
    );
}

pub fn flushCommandOutputSummary(shell: anytype, alloc: Allocator, metrics: *Metrics, styles: Styles, record: bool) !void {
    return flushCommandOutputSummaryForLifecycle(
        shell,
        alloc,
        metrics,
        styles,
        null,
        record,
    );
}

pub fn flushCommandOutputSummaryForLifecycle(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    record: bool,
) !void {
    const defer_rebuild = if (comptime @hasField(@TypeOf(shell.*), "defer_cache_rebuild")) shell.defer_cache_rebuild else false;
    if (record and !defer_rebuild) {
        if (commandOutputBlockIndexForLifecycle(shell, lifecycle_id) != null) {
            return shell.flushRecordedCommandOutputSummaryAtomic(
                alloc,
                metrics,
                styles,
                lifecycle_id,
            );
        }
    }

    _ = try flushCommandOutputSummaryUncommitted(
        shell,
        alloc,
        metrics,
        styles,
        lifecycle_id,
        record,
    );
}

pub fn openCommandOutputLifecycleId(
    shell: anytype,
) ?types.ToolLifecycleId {
    const index = shell.command_output_display.open_command_block orelse return null;
    return shell.command_output_blocks.items[index].lifecycle_id;
}

pub fn flushCommandOutputSummaryUncommitted(
    shell: anytype,
    alloc: Allocator,
    metrics: *Metrics,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    record: bool,
) !bool {
    _ = metrics;
    setCommandOutputRenderPolicy(shell, styles);

    const block_index = commandOutputBlockIndexForLifecycle(
        shell,
        lifecycle_id,
    ) orelse return false;
    const was_displayed = shell.command_output_display.open_command_block == block_index;
    try finishCommandOutputBlock(
        shell,
        alloc,
        block_index,
        record,
        null,
    );
    var retention_changed = false;
    if (record) {
        if (was_displayed) {
            shell.command_output_display.open_command_block = null;
        }
        retention_changed = try consolidateCommandOutputBlock(
            shell,
            alloc,
            block_index,
        );
    } else {
        removeCommandOutputBlock(shell, alloc, block_index);
    }
    if (was_displayed) shell.command_output_display = .{};
    return retention_changed;
}

/// Finish one detached historical command block without rebuilding or
/// retaining the growing transcript. A resume projection synchronizes all
/// command entries once during finalization.
pub fn flushCommandOutputSummaryDetached(
    shell: anytype,
    alloc: Allocator,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    created_at_ms: i64,
) !void {
    setCommandOutputRenderPolicy(shell, styles);
    const block_index = commandOutputBlockIndexForLifecycle(
        shell,
        lifecycle_id,
    ) orelse return;
    const was_displayed = shell.command_output_display.open_command_block == block_index;
    try finishCommandOutputBlock(shell, alloc, block_index, true, created_at_ms);
    if (was_displayed) shell.command_output_display.open_command_block = null;
    try sealCommandOutputBlock(shell, alloc, block_index);
    shell.command_output_blocks.items[block_index].compressSealedLines(alloc);
    if (was_displayed) shell.command_output_display = .{};
}

fn finishCommandOutputBlock(
    shell: anytype,
    alloc: Allocator,
    block_index: usize,
    record: bool,
    created_at_ms: ?i64,
) !void {
    return finishCommandOutputBlockTracking(shell, alloc, block_index, record, created_at_ms, null);
}

fn finishCommandOutputBlockTracking(
    shell: anytype,
    alloc: Allocator,
    block_index: usize,
    record: bool,
    created_at_ms: ?i64,
    removed_entries: ?*std.ArrayList(RemovedEntryRecord),
) !void {
    const Shell = @TypeOf(shell.*);
    inline for ([_]command_output_content.Stream{ .stdout, .stderr }) |stream| {
        var sink = CommandOutputRecordSink(Shell){
            .shell = shell,
            .alloc = alloc,
            .block_index = block_index,
            .stream = stream,
            .record = record,
            .created_at_ms = created_at_ms,
        };
        defer sink.pending_bytes.deinit(alloc);
        const content_stream: command_output_content.Stream = switch (stream) {
            .stdout => .stdout,
            .stderr => .stderr,
        };
        try shell.command_output_blocks.items[block_index]
            .decoders[streamIndex(content_stream)]
            .finish(&sink);
        try sink.flushPending();
        const stream_index = streamIndex(stream);
        try discardEmptyProvisionalRecordTracking(
            shell,
            alloc,
            block_index,
            stream_index,
            removed_entries,
        );
        var block = &shell.command_output_blocks.items[block_index];
        block.open_line_indices[stream_index] = null;
    }
}

fn discardEmptyProvisionalRecordTracking(
    shell: anytype,
    alloc: Allocator,
    block_index: usize,
    stream_index: usize,
    removed_entries: ?*std.ArrayList(RemovedEntryRecord),
) !void {
    var block = &shell.command_output_blocks.items[block_index];
    const line_index = block.open_line_indices[stream_index] orelse return;
    const line = block.lines.items[line_index];
    if (line.visible or line.terminated or line.text.len > 0) return;

    if (line.entry_id) |entry_id| {
        if (removed_entries) |removed_list| {
            if (rawEntryIndex(shell, entry_id)) |entry_index| {
                try removed_list.ensureUnusedCapacity(alloc, 1);
                const removed = shell.entries.orderedRemove(entry_index);
                removed_list.appendAssumeCapacity(.{ .index = entry_index, .entry = removed });
                shell.replaceable_last_line = false;
                shell.replaceable_start = 0;
            }
        } else {
            const ids = [_]u32{entry_id};
            removeRawEntriesByIds(shell, alloc, &ids);
        }
        removeEntryId(&block.live_entry_ids, entry_id);
        removeEntryId(&block.source_entry_ids, entry_id);
    }
    mem_utils.free(alloc, line.text);
    _ = block.lines.orderedRemove(line_index);
    block.total_lines -|= 1;
    for (&block.open_line_indices) |*open_index| {
        if (open_index.*) |open| {
            if (open == line_index) {
                open_index.* = null;
            } else if (open > line_index) {
                open_index.* = open - 1;
            }
        }
    }
}

fn removeEntryId(ids: *std.ArrayList(u32), entry_id: u32) void {
    for (ids.items, 0..) |candidate, index| {
        if (candidate != entry_id) continue;
        _ = ids.orderedRemove(index);
        return;
    }
}

fn ensureOpenCommandOutputBlock(
    shell: anytype,
    alloc: Allocator,
    lifecycle_id: ?types.ToolLifecycleId,
) !usize {
    if (commandOutputBlockIndexForLifecycle(shell, lifecycle_id)) |index| {
        try shell.command_output_blocks.items[index].ensureDecompressedForMutation(alloc);
        if (shell.command_output_display.open_command_block != index) {
            telemetry.log(
                .debug,
                "command_output",
                .{},
                "switching command output display to matching lifecycle",
                .{},
            );
        }
        shell.command_output_display.open_command_block = index;
        return index;
    }
    const owned_lifecycle_id = try dupeLifecycleId(alloc, lifecycle_id);
    errdefer if (owned_lifecycle_id) |id| mem_utils.free(alloc, @constCast(id.call_id));
    try shell.command_output_blocks.append(alloc, .{ .lifecycle_id = owned_lifecycle_id });
    const index = shell.command_output_blocks.items.len - 1;
    shell.command_output_display.open_command_block = index;
    return index;
}

pub fn commandOutputBlockIndexForLifecycle(
    shell: anytype,
    lifecycle_id: ?types.ToolLifecycleId,
) ?usize {
    if (shell.command_output_display.open_command_block) |index| {
        if (sameLifecycleId(
            shell.command_output_blocks.items[index].lifecycle_id,
            lifecycle_id,
        )) return index;
    }
    if (lifecycle_id == null) return null;
    var index = shell.command_output_blocks.items.len;
    while (index > 0) {
        index -= 1;
        if (sameLifecycleId(
            shell.command_output_blocks.items[index].lifecycle_id,
            lifecycle_id,
        )) return index;
    }
    return null;
}

fn CommandOutputRecordSink(comptime Shell: type) type {
    return struct {
        shell: *Shell,
        alloc: Allocator,
        block_index: usize,
        stream: command_output_content.Stream,
        record: bool,
        created_at_ms: ?i64,
        first_entry_id: ?u32 = null,
        pending_line_index: ?usize = null,
        pending_bytes: std.ArrayList(u8) = .empty,

        const Self = @This();

        pub fn appendText(self: *Self, bytes: []const u8) !void {
            if (bytes.len == 0) return;
            const line_index = try self.ensureOpenRecord();
            var block = &self.shell.command_output_blocks.items[self.block_index];
            block.lines.items[line_index].visible = true;
            if (self.pending_line_index != null and
                self.pending_line_index.? != line_index)
            {
                try self.flushPending();
            }
            self.pending_line_index = line_index;
            try self.pending_bytes.appendSlice(self.alloc, bytes);
        }

        pub fn finishLine(self: *Self) !void {
            const line_index = try self.ensureOpenRecord();
            const stream_index = streamIndex(self.stream);
            try self.flushPending();
            const line = &self.shell.command_output_blocks.items[self.block_index]
                .lines.items[line_index];
            line.visible = true;
            line.terminated = true;
            self.shell.command_output_blocks.items[self.block_index]
                .open_line_indices[stream_index] = null;
        }

        pub fn replaceLine(self: *Self) !void {
            const stream_index = streamIndex(self.stream);
            var block = &self.shell.command_output_blocks.items[self.block_index];
            const line_index = block.open_line_indices[stream_index] orelse return;
            if (self.pending_line_index == line_index) {
                self.pending_bytes.clearRetainingCapacity();
                self.pending_line_index = null;
            } else {
                try self.flushPending();
            }
            const old_text = block.lines.items[line_index].text;
            const replacement = try self.alloc.alloc(u8, 0);
            block.lines.items[line_index].text = replacement;
            mem_utils.free(self.alloc, old_text);
            block.lines.items[line_index].terminated = false;
            block.retained_text_bytes -|= old_text.len;
        }

        fn ensureOpenRecord(self: *Self) !usize {
            const stream_index = streamIndex(self.stream);
            var block = &self.shell.command_output_blocks.items[self.block_index];
            if (block.open_line_indices[stream_index]) |line_index| {
                return line_index;
            }

            const record_ordinal = block.total_lines;
            block.total_lines = try std.math.add(usize, block.total_lines, 1);

            var entry_id: ?u32 = null;
            if (self.record) {
                const placeholder = try self.alloc.alloc(u8, 0);
                var placeholder_owned = true;
                errdefer if (placeholder_owned) mem_utils.free(self.alloc, placeholder);
                entry_id = if (self.created_at_ms) |created_at_ms|
                    try self.shell.appendRawBytesEntryClassifiedAt(
                        self.alloc,
                        placeholder,
                        .command_output,
                        created_at_ms,
                    )
                else
                    try self.shell.appendRawBytesEntryClassified(
                        self.alloc,
                        placeholder,
                        .command_output,
                    );
                placeholder_owned = false;
                try block.live_entry_ids.append(self.alloc, entry_id.?);
                if (self.first_entry_id == null) self.first_entry_id = entry_id;
            }

            const line_text = try self.alloc.alloc(u8, 0);
            var line_text_owned = true;
            errdefer if (line_text_owned) mem_utils.free(self.alloc, line_text);
            try block.lines.append(self.alloc, .{
                .stream = self.stream,
                .text = line_text,
                .record_ordinal = record_ordinal,
                .entry_id = entry_id,
                .visible = false,
            });
            line_text_owned = false;
            const line_index = block.lines.items.len - 1;
            block.open_line_indices[stream_index] = line_index;
            return line_index;
        }

        fn beginRecord(self: *Self) !void {
            _ = try self.ensureOpenRecord();
        }

        fn flushPending(self: *Self) !void {
            const line_index = self.pending_line_index orelse return;
            defer {
                self.pending_bytes.clearRetainingCapacity();
                self.pending_line_index = null;
            }
            if (self.pending_bytes.items.len == 0) return;
            var block = &self.shell.command_output_blocks.items[self.block_index];
            const old_text = block.lines.items[line_index].text;
            const replacement = try self.alloc.alloc(
                u8,
                try std.math.add(usize, old_text.len, self.pending_bytes.items.len),
            );
            @memcpy(replacement[0..old_text.len], old_text);
            @memcpy(replacement[old_text.len..], self.pending_bytes.items);
            mem_utils.free(self.alloc, old_text);
            block.lines.items[line_index].text = replacement;
            block.retained_text_bytes = try std.math.add(
                usize,
                block.retained_text_bytes,
                self.pending_bytes.items.len,
            );
        }
    };
}

fn streamIndex(stream: command_output_content.Stream) usize {
    return switch (stream) {
        .stdout => 0,
        .stderr => 1,
    };
}

pub fn sameLifecycleId(
    lhs: ?types.ToolLifecycleId,
    rhs: ?types.ToolLifecycleId,
) bool {
    if (lhs) |left| {
        const right = rhs orelse return false;
        return left.turn_id == right.turn_id and std.mem.eql(u8, left.call_id, right.call_id);
    }
    return rhs == null;
}

fn dupeLifecycleId(
    alloc: Allocator,
    lifecycle_id: ?types.ToolLifecycleId,
) !?types.ToolLifecycleId {
    const id = lifecycle_id orelse return null;
    return .{
        .turn_id = id.turn_id,
        .call_id = try mem_utils.dupe(alloc, id.call_id),
    };
}

fn consolidateCommandOutputBlock(
    shell: anytype,
    alloc: Allocator,
    index: usize,
) !bool {
    try shell.assertCanMutateTranscript();

    try sealCommandOutputBlock(shell, alloc, index);

    _ = try syncSingleCommandOutputBlockEntries(shell, alloc, index);
    shell.command_output_blocks.items[index].compressSealedLines(alloc);

    if (comptime @hasField(@TypeOf(shell.*), "defer_cache_rebuild")) {
        if (shell.defer_cache_rebuild) return false;
    }

    try shell.rebuildTranscriptCacheAfterStructuredRewrite(
        alloc,
        "command output consolidation",
    );
    shell.recomputeCursorFromTranscript();
    requestTranscriptPaint(shell, null);
    return shell.enforceStructuredRetentionAndReport(alloc, shell.command_output_blocks.items[index].entry_id);
}

fn sealCommandOutputBlock(
    shell: anytype,
    alloc: Allocator,
    index: usize,
) !void {
    var block = &shell.command_output_blocks.items[index];
    try block.source_entry_ids.appendSlice(alloc, block.live_entry_ids.items);
    block.live_entry_ids.clearRetainingCapacity();
    var entry_id: ?u32 = null;
    for (block.source_entry_ids.items) |source_entry_id| {
        if (rawEntryIndex(shell, source_entry_id) == null) continue;
        entry_id = source_entry_id;
        break;
    }
    block.entry_id = entry_id;
    if (entry_id) |id| {
        shell.attachCommandOutputEntryForLifecycle(block.lifecycle_id, id);
    }
    if (entry_id) |retained_entry_id| {
        if (shell.fullTranscriptAnchorEntryId()) |full_anchor_entry_id| {
            if (containsEntryId(block.source_entry_ids.items, full_anchor_entry_id) and
                rawEntryIndex(shell, full_anchor_entry_id) == null)
            {
                shell.retargetFullTranscriptAnchor(retained_entry_id);
            }
        }
    }
}

fn rawEntryIndex(shell: anytype, id: u32) ?usize {
    var index = shell.entries.items.len;
    while (index > 0) {
        index -= 1;
        const entry = shell.entries.items[index];
        if (entry == .raw_bytes and entry.raw_bytes.id == id) return index;
    }
    return null;
}

fn removeRawEntriesByIds(shell: anytype, alloc: Allocator, ids: []const u32) void {
    if (ids.len == 0) return;
    var write_index: usize = 0;
    for (shell.entries.items, 0..) |*entry, read_index| {
        if (entry.* == .raw_bytes and containsEntryId(ids, entry.raw_bytes.id)) {
            entry.deinit(alloc);
            shell.replaceable_last_line = false;
            shell.replaceable_start = 0;
            continue;
        }
        if (write_index != read_index) {
            shell.entries.items[write_index] = entry.*;
        }
        write_index += 1;
    }
    shell.entries.items.len = write_index;
}

fn containsEntryId(ids: []const u32, id: u32) bool {
    for (ids) |candidate| {
        if (candidate == id) return true;
    }
    return false;
}

pub fn commandBlockOwnsEntry(block: CommandOutputBlock, entry_id: u32) bool {
    return block.entry_id == entry_id or
        containsEntryId(block.live_entry_ids.items, entry_id) or
        containsEntryId(block.source_entry_ids.items, entry_id);
}

const CompactLinePlan = struct {
    visible_rows: usize = 0,
    hidden: bool = false,
};

/// Builds the block-wide compact command projection for the active width.
/// Row admission is physical rather than callback/logical-line based, with at
/// most five rows reserved for command output and its process presentation.
pub fn renderCompactCommandOutput(
    alloc: Allocator,
    block: CommandOutputBlock,
    policy: CommandOutputRenderPolicy,
    cols: u16,
) !CommandOutputProjection {
    return renderCompactCommandOutputWithProcessPresentation(
        alloc,
        block,
        policy,
        cols,
        null,
    );
}

pub fn renderCompactCommandOutputWithProcessPresentation(
    alloc: Allocator,
    block: CommandOutputBlock,
    policy: CommandOutputRenderPolicy,
    cols: u16,
    raw_process_presentation: ?types.CommandProcessPresentation,
) !CommandOutputProjection {
    const process_presentation = types.CommandProcessPresentation.displayed(raw_process_presentation);
    if (block.compact_summary) |summary| {
        if (summary.source_entry_ids_len == block.source_entry_ids.items.len and
            summary.live_entry_ids_len == block.live_entry_ids.items.len)
        {
            return renderCompactFromSummary(alloc, block, summary, policy, cols, process_presentation);
        }
    }
    var projection: CommandOutputProjection = .{};
    errdefer projection.deinit(alloc);
    var materialized = try block.materializeLines(alloc);
    defer materialized.deinit(alloc);
    const lines = materialized.lines;

    const plans = try alloc.alloc(CompactLinePlan, lines.len);
    defer mem_utils.free(alloc, plans);
    @memset(plans, .{});

    var remaining_rows: usize = if (cols == 0)
        0
    else
        compact_output_row_limit -| @intFromBool(process_presentation != null);
    var hidden_records = block.total_lines -| lines.len;
    const final_position = finalCommandOutputPosition(block, lines);

    if (cols > 0) {
        for (lines, 0..) |line, index| {
            if (!line.visible) continue;
            if (remaining_rows == 0) {
                plans[index].hidden = true;
                hidden_records += 1;
                continue;
            }
            var prefix = try assistant_wrap.wrapLiteralCommandOutputPrefix(
                alloc,
                line.text,
                cols,
                remaining_rows,
            );
            defer prefix.deinit(alloc);
            const row_count = assistant_wrap.literalHardLineCount(prefix.bytes);
            plans[index].visible_rows = row_count;
            remaining_rows -|= plans[index].visible_rows;
            plans[index].hidden = prefix.has_more;
            if (plans[index].hidden) {
                hidden_records += 1;
            }
        }
    }
    const projection_enabled = cols > 0;
    const terminal_hidden_records = if (projection_enabled) hidden_records else 0;
    const terminal_process = if (projection_enabled) process_presentation else null;

    for (lines, 0..) |line, index| {
        const entry_id = commandOutputLineEntryId(block, lines, index) orelse continue;
        const final_line = if (final_position) |position|
            position == index
        else
            false;
        const has_content = plans[index].visible_rows > 0 or
            (final_line and (terminal_hidden_records > 0 or terminal_process != null));
        if (has_content and projection.bytes.items.len > 0) {
            try projection.bytes.append(alloc, '\n');
        }
        const byte_start = projection.bytes.items.len;

        if (plans[index].visible_rows > 0) {
            var prefix = try assistant_wrap.wrapLiteralCommandOutputPrefix(
                alloc,
                line.text,
                cols,
                plans[index].visible_rows,
            );
            defer prefix.deinit(alloc);
            try appendDimmedCommandRows(
                &projection.bytes,
                alloc,
                policy.styles,
                prefix.bytes,
            );
        }
        if (final_line) {
            try appendCompactTerminalRows(
                &projection.bytes,
                alloc,
                policy.styles,
                cols,
                byte_start,
                terminal_process,
                terminal_hidden_records,
            );
        }

        try projection.entries.append(alloc, .{
            .entry_id = entry_id,
            .byte_start = byte_start,
            .byte_end = projection.bytes.items.len,
        });
    }

    return projection;
}

fn renderCompactFromSummary(
    alloc: Allocator,
    block: CommandOutputBlock,
    summary: CompactSummary,
    policy: CommandOutputRenderPolicy,
    cols: u16,
    process_presentation: ?types.CommandProcessPresentation,
) !CommandOutputProjection {
    var projection: CommandOutputProjection = .{};
    errdefer projection.deinit(alloc);
    var head_rows: [compact_output_row_limit]usize = .{0} ** compact_output_row_limit;
    var remaining_rows: usize = if (cols == 0)
        0
    else
        compact_output_row_limit -| @intFromBool(process_presentation != null);
    var hidden_records = (block.total_lines -| block.lineCount()) +
        (if (cols > 0) summary.total_visible_lines -| summary.head_lines.len else 0);

    if (cols > 0) {
        for (summary.head_lines, 0..) |head, i| {
            if (remaining_rows == 0) {
                hidden_records += 1;
                continue;
            }
            var prefix = try assistant_wrap.wrapLiteralCommandOutputPrefix(
                alloc,
                head.text,
                cols,
                remaining_rows,
            );
            defer prefix.deinit(alloc);
            const row_count = assistant_wrap.literalHardLineCount(prefix.bytes);
            head_rows[i] = row_count;
            remaining_rows -|= row_count;
            if (prefix.has_more) hidden_records += 1;
        }
    }

    const projection_enabled = cols > 0;
    const terminal_hidden_records = if (projection_enabled) hidden_records else 0;
    const terminal_process = if (projection_enabled) process_presentation else null;

    var head_cursor: usize = 0;
    for (summary.entry_records) |rec| {
        const entry_id = rec.line_entry_id orelse
            (if (rec.index < block.source_entry_ids.items.len)
                block.source_entry_ids.items[rec.index]
            else if (rec.index < block.live_entry_ids.items.len)
                block.live_entry_ids.items[rec.index]
            else if (rec.index == 0)
                block.entry_id
            else
                null) orelse continue;

        while (head_cursor < summary.head_lines.len and summary.head_lines[head_cursor].index < rec.index) {
            head_cursor += 1;
        }
        const matched_head: ?usize = if (head_cursor < summary.head_lines.len and summary.head_lines[head_cursor].index == rec.index)
            head_cursor
        else
            null;
        const visible_rows = if (matched_head) |hi| head_rows[hi] else 0;
        const final_line = if (summary.final_position) |position| position == rec.index else false;
        const has_content = visible_rows > 0 or
            (final_line and (terminal_hidden_records > 0 or terminal_process != null));
        if (has_content and projection.bytes.items.len > 0) {
            try projection.bytes.append(alloc, '\n');
        }
        const byte_start = projection.bytes.items.len;

        if (visible_rows > 0) {
            var prefix = try assistant_wrap.wrapLiteralCommandOutputPrefix(
                alloc,
                summary.head_lines[matched_head.?].text,
                cols,
                visible_rows,
            );
            defer prefix.deinit(alloc);
            try appendDimmedCommandRows(
                &projection.bytes,
                alloc,
                policy.styles,
                prefix.bytes,
            );
        }
        if (final_line) {
            try appendCompactTerminalRows(
                &projection.bytes,
                alloc,
                policy.styles,
                cols,
                byte_start,
                terminal_process,
                terminal_hidden_records,
            );
        }

        try projection.entries.append(alloc, .{
            .entry_id = entry_id,
            .byte_start = byte_start,
            .byte_end = projection.bytes.items.len,
        });
    }

    return projection;
}

fn finalCommandOutputPosition(block: CommandOutputBlock, lines: []const CommandOutputLine) ?usize {
    var best_end: usize = 0;
    var best: ?usize = null;
    for (lines, 0..) |line, index| {
        if (commandOutputLineEntryId(block, lines, index) == null) continue;
        const ordinal = if (index > 0 and line.record_ordinal == 0)
            index
        else
            line.record_ordinal;
        const record_end = ordinal +| 1;
        if (best == null or record_end >= best_end) {
            best_end = record_end;
            best = index;
        }
    }
    return best;
}

fn appendCompactTerminalRows(
    out: *std.ArrayList(u8),
    alloc: Allocator,
    styles: Styles,
    cols: u16,
    entry_start: usize,
    process_presentation: ?types.CommandProcessPresentation,
    hidden_records: usize,
) !void {
    if (process_presentation) |presentation| {
        if (out.items.len > entry_start) try out.append(alloc, '\n');
        const status = try processStatusRow(alloc, styles.locale, presentation, cols);
        defer mem_utils.free(alloc, status);
        try appendDimmedCommandRows(out, alloc, styles, status);
    }
    if (hidden_records > 0) {
        if (out.items.len > entry_start) try out.append(alloc, '\n');
        const hint = try foldedHint(alloc, styles.locale, hidden_records, cols);
        defer mem_utils.free(alloc, hint);
        try appendDimmedCommandRows(out, alloc, styles, hint);
    }
}

pub fn processPresentationForBlock(
    shell: anytype,
    block: CommandOutputBlock,
) ?types.CommandProcessPresentation {
    for (shell.tool_details.items) |detail| {
        if (!detail.isCapturedCommand()) continue;
        if (detail.lifecycle_id != null and block.lifecycle_id != null and
            sameLifecycleId(detail.lifecycle_id, block.lifecycle_id))
        {
            return detail.command_process_presentation;
        }
        if (detail.command_output_entry_id != null and
            detail.command_output_entry_id == block.entry_id)
        {
            return detail.command_process_presentation;
        }
    }
    return null;
}

fn commandOutputLineEntryId(block: CommandOutputBlock, lines: []const CommandOutputLine, index: usize) ?u32 {
    if (lines[index].entry_id) |entry_id| return entry_id;
    if (index < block.source_entry_ids.items.len) return block.source_entry_ids.items[index];
    if (index < block.live_entry_ids.items.len) return block.live_entry_ids.items[index];
    if (index == 0) return block.entry_id;
    return null;
}

fn appendDimmedCommandRows(
    out: *std.ArrayList(u8),
    alloc: Allocator,
    styles: Styles,
    bytes: []const u8,
) !void {
    var row_start: usize = 0;
    while (row_start < bytes.len) {
        const newline_offset = std.mem.findScalar(u8, bytes[row_start..], '\n');
        const row_end = if (newline_offset) |offset| row_start + offset else bytes.len;
        try out.appendSlice(alloc, styles.dim_style);
        try out.appendSlice(alloc, bytes[row_start..row_end]);
        try out.appendSlice(alloc, styles.reset_style);
        if (newline_offset == null) break;
        try out.append(alloc, '\n');
        row_start = row_end + 1;
    }
}

fn foldedHint(alloc: Allocator, locale: i18n.Locale, hidden_records: usize, cols: u16) ![]u8 {
    var buffer: [256]u8 = undefined;
    inline for (.{ .folded_one, .folded_short, .folded_minimal }) |key| {
        var writer: std.Io.Writer = .fixed(&buffer);
        if (key == .folded_one and hidden_records != 1) {
            try i18n.ui_transcript.format(&writer, locale, .folded_many, .{hidden_records});
        } else {
            try i18n.ui_transcript.format(&writer, locale, key, .{hidden_records});
        }
        if (display_width.visibleWidthIgnoringAnsi(writer.buffered()) <= cols or key == .folded_minimal) {
            return mem_utils.dupe(alloc, display_width.prefixByWidthIgnoringAnsi(writer.buffered(), cols));
        }
    }
    unreachable;
}

fn processStatusRow(
    alloc: Allocator,
    locale: i18n.Locale,
    presentation: types.CommandProcessPresentation,
    cols: u16,
) ![]u8 {
    var buffer: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    switch (presentation) {
        .exit_code => |code| try i18n.ui_transcript.format(&writer, locale, .command_exit, .{code}),
        .signal => |signal| try i18n.ui_transcript.format(&writer, locale, .command_signal, .{signal}),
        .timed_out => try writer.writeAll(i18n.ui_transcript.text(locale, .command_timed_out)),
        .output_capture_failed => try writer.writeAll(i18n.ui_transcript.text(locale, .command_capture_failed)),
    }
    return mem_utils.dupe(alloc, display_width.prefixByWidthIgnoringAnsi(writer.buffered(), cols));
}

/// Width-aware, uncapped projection for one retained logical command record.
/// Both streams deliberately share the same neutral style; callers preserve
/// stream order separately.
pub fn renderFullCommandOutputRecord(
    alloc: Allocator,
    styles: Styles,
    text: []const u8,
    cols: u16,
) ![]u8 {
    const wrapped = try assistant_wrap.wrapLiteralCommandOutput(alloc, text, cols);
    defer mem_utils.free(alloc, wrapped);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try appendDimmedCommandRows(&out, alloc, styles, wrapped);
    try out.append(alloc, '\n');
    return out.toOwnedSlice(alloc);
}

test "compact command output caps physical rows" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{};
    defer block.deinit(alloc);

    for (0..7) |index| {
        const text = try std.fmt.allocPrint(alloc, "line-{d}", .{index + 1});
        try block.lines.append(alloc, .{
            .stream = .stdout,
            .text = text,
            .entry_id = @intCast(index + 10),
            .terminated = true,
        });
    }
    block.total_lines = block.lines.items.len;
    block.retained_text_bytes = 42;

    const styles = Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    var compact = try renderCompactCommandOutput(alloc, block, .{
        .styles = styles,
    }, 40);
    defer compact.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 6), std.mem.count(u8, compact.bytes.items, "\n") + 1);
    try std.testing.expect(std.mem.find(u8, compact.bytes.items, "│ line-5") != null);
    try std.testing.expect(std.mem.find(u8, compact.bytes.items, "│ line-6") == null);
    try std.testing.expect(std.mem.find(u8, compact.bytes.items, "│ … 2 lines more (ctrl+o to view)") != null);
}

test "compact command output stays bounded at one and two columns" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{ .total_lines = 1 };
    defer block.deinit(alloc);
    try block.lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "abcdefghijklmnopqrst"),
        .entry_id = 10,
    });
    const styles = Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };

    for ([_]u16{ 1, 2 }) |cols| {
        var projection = try renderCompactCommandOutput(alloc, block, .{
            .styles = styles,
        }, cols);
        defer projection.deinit(alloc);

        try std.testing.expectEqual(
            @as(usize, compact_output_row_limit + 1),
            assistant_wrap.literalHardLineCount(projection.bytes.items),
        );
        var rows = std.mem.splitScalar(u8, projection.bytes.items, '\n');
        while (rows.next()) |row| {
            try std.testing.expect(
                display_width.visibleWidthIgnoringAnsi(row) <= cols,
            );
        }
    }
}

test "compact zero width prefix matches the first five full rows" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{ .total_lines = 1 };
    defer block.deinit(alloc);
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    try text.append(alloc, 'a');
    for (0..2000) |_| try text.appendSlice(alloc, "\xcc\x81");
    const line_text = try text.toOwnedSlice(alloc);
    var line_text_owned = true;
    errdefer if (line_text_owned) alloc.free(line_text);
    try block.lines.append(alloc, .{
        .stream = .stdout,
        .text = line_text,
        .entry_id = 10,
    });
    line_text_owned = false;

    const styles = Styles{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    var compact = try renderCompactCommandOutput(alloc, block, .{
        .styles = styles,
    }, 4);
    defer compact.deinit(alloc);
    const full = try renderFullCommandOutputRecord(
        alloc,
        styles,
        block.lines.items[0].text,
        4,
    );
    defer alloc.free(full);

    try std.testing.expectEqual(@as(usize, 6), assistant_wrap.literalHardLineCount(compact.bytes.items));
    var compact_rows = std.mem.splitScalar(u8, compact.bytes.items, '\n');
    var full_rows = std.mem.splitScalar(u8, full, '\n');
    for (0..compact_output_row_limit) |_| {
        try std.testing.expectEqualStrings(full_rows.next().?, compact_rows.next().?);
    }
    const hint = compact_rows.next() orelse return error.TestExpectedHint;
    try std.testing.expect(std.mem.find(u8, hint, "…") != null);
    try std.testing.expect(compact_rows.next() == null);
    try std.testing.expectEqual(
        @as(usize, compact_output_row_limit *
            (assistant_wrap.literal_command_zero_width_row_byte_limit / 2)),
        std.mem.count(u8, compact.bytes.items, "\xcc\x81"),
    );
}

test "compact command output renders identically after sealed compression" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{};
    defer block.deinit(alloc);
    for (0..80) |index| {
        const text = try std.fmt.allocPrint(alloc, "line-{d}: repeated build output text for compression verification", .{index + 1});
        try block.lines.append(alloc, .{
            .stream = .stdout,
            .text = text,
            .record_ordinal = index,
            .entry_id = @intCast(index + 10),
            .terminated = true,
        });
        block.retained_text_bytes += text.len;
    }
    block.total_lines = block.lines.items.len;

    const policy: CommandOutputRenderPolicy = .{ .styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    } };
    var before = try renderCompactCommandOutput(alloc, block, policy, 80);
    defer before.deinit(alloc);

    block.compressSealedLines(alloc);
    try std.testing.expect(block.compressed_lines != null);
    try std.testing.expectEqual(@as(usize, 0), block.lines.items.len);
    try std.testing.expectEqual(@as(usize, 80), block.lineCount());

    var after = try renderCompactCommandOutput(alloc, block, policy, 80);
    defer after.deinit(alloc);
    try std.testing.expectEqualStrings(before.bytes.items, after.bytes.items);
}

test "FoldedCommandBlock compresses lines losslessly and tracks retained bytes" {
    const alloc = std.testing.allocator;
    var block: FoldedCommandBlock = .{};
    defer block.deinit(alloc);
    for (0..80) |index| {
        const text = try std.fmt.allocPrint(alloc, "folded-{d}: repeated folded command line payload for compression", .{index + 1});
        try block.lines.append(alloc, .{
            .stream = if (index % 2 == 0) .stdout else .stderr,
            .text = text,
            .record_ordinal = index,
            .terminated = true,
        });
    }
    const uncompressed_bytes = foldedBlockRetainedBytes(block);
    block.compressFoldedLines(alloc);
    try std.testing.expect(block.compressed_lines != null);
    try std.testing.expectEqual(@as(usize, 0), block.lines.items.len);
    try std.testing.expectEqual(@as(usize, 80), block.lineCount());
    try std.testing.expect(foldedBlockRetainedBytes(block) < uncompressed_bytes / 2);

    var materialized = try block.materializeLines(alloc);
    defer materialized.deinit(alloc);
    try std.testing.expect(materialized.owned);
    try std.testing.expectEqual(@as(usize, 80), materialized.lines.len);
    try std.testing.expectEqualStrings("folded-1: repeated folded command line payload for compression", materialized.lines[0].text);
    try std.testing.expectEqual(command_output_content.Stream.stderr, materialized.lines[1].stream);
}

test "compact hint stays at the final owned source entry" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{ .total_lines = 2 };
    defer block.deinit(alloc);
    try block.lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "one two three four five six seven eight nine ten"),
        .entry_id = 10,
    });
    try block.lines.append(alloc, .{
        .stream = .stdout,
        .text = try alloc.dupe(u8, "later hidden record"),
        .record_ordinal = 1,
        .entry_id = 30,
    });

    var projection = try renderCompactCommandOutput(alloc, block, .{
        .styles = .{
            .system_notice_label_style = "",
            .system_notice_text_style = "",
            .reset_style = "",
            .dim_style = "",
            .red_style = "",
        },
    }, 12);
    defer projection.deinit(alloc);

    const first = projection.bytesForEntry(10).?;
    const final = projection.bytesForEntry(30).?;
    try std.testing.expect(std.mem.find(u8, first, "ctrl+o") == null);
    try std.testing.expect(std.mem.find(u8, final, "│ … 2 more") != null);
}

test "compact process row consumes payload budget before final hint" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{ .total_lines = 6 };
    defer block.deinit(alloc);
    for (0..6) |index| {
        try block.lines.append(alloc, .{
            .stream = .stdout,
            .text = try std.fmt.allocPrint(alloc, "line-{d}", .{index + 1}),
            .record_ordinal = index,
            .entry_id = @intCast(index + 1),
        });
    }

    var projection = try renderCompactCommandOutputWithProcessPresentation(
        alloc,
        block,
        .{
            .styles = .{
                .system_notice_label_style = "",
                .system_notice_text_style = "",
                .reset_style = "",
                .dim_style = "",
                .red_style = "",
            },
        },
        80,
        .{ .exit_code = 7 },
    );
    defer projection.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 6), assistant_wrap.literalHardLineCount(projection.bytes.items));
    try std.testing.expect(std.mem.find(u8, projection.bytes.items, "│ line-4") != null);
    try std.testing.expect(std.mem.find(u8, projection.bytes.items, "│ line-5") == null);
    const final = projection.bytesForEntry(6).?;
    const status_index = std.mem.find(u8, final, "│ exit code 7") orelse
        return error.TestExpectedStatus;
    const hint_index = std.mem.find(u8, final, "│ … 2 lines more") orelse
        return error.TestExpectedHint;
    try std.testing.expect(status_index < hint_index);
}

test "evidence zero exit compact output renders like absent presentation while failures keep their row" {
    const alloc = std.testing.allocator;
    var block: CommandOutputBlock = .{ .total_lines = 6 };
    defer block.deinit(alloc);
    for (0..6) |index| {
        try block.lines.append(alloc, .{
            .stream = .stdout,
            .text = try std.fmt.allocPrint(alloc, "line-{d}", .{index + 1}),
            .record_ordinal = index,
            .entry_id = @intCast(index + 1),
        });
    }
    const policy: CommandOutputRenderPolicy = .{ .styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    } };

    var absent = try renderCompactCommandOutputWithProcessPresentation(alloc, block, policy, 80, null);
    defer absent.deinit(alloc);
    var zero = try renderCompactCommandOutputWithProcessPresentation(alloc, block, policy, 80, .{ .exit_code = 0 });
    defer zero.deinit(alloc);
    try std.testing.expectEqualStrings(absent.bytes.items, zero.bytes.items);
    try std.testing.expectEqual(absent.entries.items.len, zero.entries.items.len);
    for (absent.entries.items, zero.entries.items) |expected, actual| {
        try std.testing.expectEqual(expected.entry_id, actual.entry_id);
        try std.testing.expectEqual(expected.byte_start, actual.byte_start);
        try std.testing.expectEqual(expected.byte_end, actual.byte_end);
    }
    try std.testing.expect(std.mem.find(u8, zero.bytes.items, "│ line-5") != null);
    try std.testing.expect(std.mem.find(u8, zero.bytes.items, "exit code") == null);

    for ([_]types.CommandProcessPresentation{
        .{ .exit_code = 7 },
        .{ .signal = 9 },
        .timed_out,
    }) |presentation| {
        var failed = try renderCompactCommandOutputWithProcessPresentation(alloc, block, policy, 80, presentation);
        defer failed.deinit(alloc);
        try std.testing.expect(!std.mem.eql(u8, absent.bytes.items, failed.bytes.items));
        try std.testing.expectEqual(@as(usize, 6), assistant_wrap.literalHardLineCount(failed.bytes.items));
        try std.testing.expect(std.mem.find(u8, failed.bytes.items, "│ line-4") != null);
        try std.testing.expect(std.mem.find(u8, failed.bytes.items, "│ line-5") == null);
    }
}

pub fn syncCommandOutputBlockEntries(shell: anytype, alloc: Allocator) !bool {
    if (shell.command_output_blocks.items.len == 0) return false;
    var changed = false;
    const cols: u16 = if (shell.layout.cols > 0) shell.layout.cols else 80;
    var entry_indices: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    defer entry_indices.deinit(alloc);
    for (shell.entries.items, 0..) |entry, index| {
        if (entry != .raw_bytes) continue;
        const result = try entry_indices.getOrPut(alloc, entry.raw_bytes.id);
        if (!result.found_existing) result.value_ptr.* = index;
    }
    for (shell.command_output_blocks.items) |block| {
        var projection = try renderCompactCommandOutputWithProcessPresentation(
            alloc,
            block,
            shell.command_output_render,
            cols,
            processPresentationForBlock(shell, block),
        );
        defer projection.deinit(alloc);
        for (projection.entries.items) |entry| {
            changed = try syncCommandOutputEntry(
                shell,
                alloc,
                projection,
                entry.entry_id,
                &entry_indices,
            ) or changed;
        }
    }
    return changed;
}

pub const ReplacedRawEntryBytes = struct {
    index: usize,
    old_bytes: []const u8,
    old_class: transcript_blocks.RawEntryClass,
    bytes_replaced: bool,
};

pub const RemovedEntryRecord = struct {
    index: usize,
    entry: transcript_blocks.TranscriptEntry,
};

pub const InPlaceFlushResult = struct {
    block_index: ?usize = null,
    earliest_dirty_index: ?usize = null,
    removed_any_entry: bool = false,
};

pub fn earliestCommandOutputEntryIndex(shell: anytype, block_index: usize) ?usize {
    if (block_index >= shell.command_output_blocks.items.len) return null;
    const block = shell.command_output_blocks.items[block_index];
    var earliest: ?usize = null;
    if (block.entry_id) |id| {
        if (rawEntryIndex(shell, id)) |idx| earliest = idx;
    }
    if (block.source_entry_ids.items.len > 0) {
        if (rawEntryIndex(shell, block.source_entry_ids.items[0])) |idx| {
            earliest = if (earliest) |e| @min(e, idx) else idx;
        }
    }
    if (block.live_entry_ids.items.len > 0) {
        if (rawEntryIndex(shell, block.live_entry_ids.items[0])) |idx| {
            earliest = if (earliest) |e| @min(e, idx) else idx;
        }
    }
    return earliest;
}

pub fn syncSingleCommandOutputBlockEntriesTracking(
    shell: anytype,
    alloc: Allocator,
    block_index: usize,
    replaced: *std.ArrayList(ReplacedRawEntryBytes),
) !?usize {
    if (block_index >= shell.command_output_blocks.items.len) return null;
    const cols: u16 = if (shell.layout.cols > 0) shell.layout.cols else 80;
    const block = shell.command_output_blocks.items[block_index];
    var projection = try renderCompactCommandOutputWithProcessPresentation(
        alloc,
        block,
        shell.command_output_render,
        cols,
        processPresentationForBlock(shell, block),
    );
    defer projection.deinit(alloc);
    var earliest_index: ?usize = null;
    for (projection.entries.items) |entry| {
        const desired = projection.bytesForEntry(entry.entry_id) orelse "";
        const entry_index = rawEntryIndex(shell, entry.entry_id) orelse continue;
        earliest_index = if (earliest_index) |e| @min(e, entry_index) else entry_index;
        var raw = &shell.entries.items[entry_index].raw_bytes;
        const class_changed = raw.class != .command_output;
        const bytes_changed = !std.mem.eql(u8, raw.bytes, desired);
        if (!class_changed and !bytes_changed) continue;
        try replaced.ensureUnusedCapacity(alloc, 1);
        const replacement = if (bytes_changed) try mem_utils.dupe(alloc, desired) else raw.bytes;
        replaced.appendAssumeCapacity(.{
            .index = entry_index,
            .old_bytes = raw.bytes,
            .old_class = raw.class,
            .bytes_replaced = bytes_changed,
        });
        raw.class = .command_output;
        raw.bytes = replacement;
    }
    return earliest_index;
}

pub fn flushCommandOutputSummaryInPlace(
    shell: anytype,
    alloc: Allocator,
    styles: Styles,
    lifecycle_id: ?types.ToolLifecycleId,
    replaced: *std.ArrayList(ReplacedRawEntryBytes),
    removed: *std.ArrayList(RemovedEntryRecord),
) !InPlaceFlushResult {
    setCommandOutputRenderPolicy(shell, styles);
    const block_index = commandOutputBlockIndexForLifecycle(
        shell,
        lifecycle_id,
    ) orelse return .{};
    const was_displayed = shell.command_output_display.open_command_block == block_index;
    const removed_before = removed.items.len;
    try finishCommandOutputBlockTracking(
        shell,
        alloc,
        block_index,
        true,
        null,
        removed,
    );
    if (was_displayed) {
        shell.command_output_display.open_command_block = null;
    }
    try sealCommandOutputBlock(shell, alloc, block_index);
    var earliest_dirty = try syncSingleCommandOutputBlockEntriesTracking(
        shell,
        alloc,
        block_index,
        replaced,
    );
    if (earliest_dirty == null) {
        earliest_dirty = earliestCommandOutputEntryIndex(shell, block_index);
    }
    for (removed.items[removed_before..]) |rec| {
        earliest_dirty = if (earliest_dirty) |e| @min(e, rec.index) else rec.index;
    }
    shell.command_output_blocks.items[block_index].compressSealedLines(alloc);
    if (was_displayed) shell.command_output_display = .{};
    return .{
        .block_index = block_index,
        .earliest_dirty_index = earliest_dirty,
        .removed_any_entry = removed.items.len > removed_before,
    };
}

pub const SingleBlockCompactOverrides = struct {
    entry_actions: []transcript_blocks.EntryRenderAction = &.{},

    pub fn deinit(self: *SingleBlockCompactOverrides, alloc: Allocator) void {
        if (self.entry_actions.len > 0) mem_utils.free(alloc, self.entry_actions);
        self.* = undefined;
    }
};

/// Builds compact `EntryRenderAction`s for `shell.entries.items[start_entry_index..]`
/// when that suffix consists solely of entries belonging to `block_index`.
/// Returns `null` if the suffix contains non-block entries (caller falls back to full compact rebuild).
pub fn buildSingleBlockCompactOverrides(
    shell: anytype,
    alloc: Allocator,
    block_index: usize,
    start_entry_index: usize,
) !?SingleBlockCompactOverrides {
    if (block_index >= shell.command_output_blocks.items.len) return null;
    if (start_entry_index > shell.entries.items.len) return null;
    const suffix = shell.entries.items[start_entry_index..];
    const block = shell.command_output_blocks.items[block_index];
    for (suffix) |entry| {
        switch (entry) {
            .raw_bytes => |raw| {
                if (raw.class != .command_output) return null;
                if (!commandBlockOwnsEntry(block, raw.id)) return null;
            },
            else => return null,
        }
    }
    if (suffix.len == 0) {
        return SingleBlockCompactOverrides{};
    }
    // In compact projection mode (`tool_group_projection.buildWithStyle(..., .compact)`),
    // all `.raw_bytes` entries with `class == .command_output` are hidden and skipped by
    // `applyCommandOutputOverrides`.
    const entry_actions = try alloc.alloc(transcript_blocks.EntryRenderAction, suffix.len);
    @memset(entry_actions, .hide);
    return .{
        .entry_actions = entry_actions,
    };
}

fn syncSingleCommandOutputBlockEntries(shell: anytype, alloc: Allocator, block_index: usize) !bool {
    if (block_index >= shell.command_output_blocks.items.len) return false;
    const cols: u16 = if (shell.layout.cols > 0) shell.layout.cols else 80;
    const block = shell.command_output_blocks.items[block_index];
    var projection = try renderCompactCommandOutputWithProcessPresentation(
        alloc,
        block,
        shell.command_output_render,
        cols,
        processPresentationForBlock(shell, block),
    );
    defer projection.deinit(alloc);
    var changed = false;
    for (projection.entries.items) |entry| {
        const desired = projection.bytesForEntry(entry.entry_id) orelse "";
        const entry_index = rawEntryIndex(shell, entry.entry_id) orelse continue;
        var raw = &shell.entries.items[entry_index].raw_bytes;
        raw.class = .command_output;
        if (std.mem.eql(u8, raw.bytes, desired)) continue;
        const replacement = try mem_utils.dupe(alloc, desired);
        mem_utils.free(alloc, raw.bytes);
        raw.bytes = replacement;
        changed = true;
    }
    return changed;
}

fn syncCommandOutputEntry(
    shell: anytype,
    alloc: Allocator,
    projection: CommandOutputProjection,
    entry_id: u32,
    entry_indices: *const std.AutoHashMapUnmanaged(u32, usize),
) !bool {
    const desired = projection.bytesForEntry(entry_id) orelse "";
    const entry_index = entry_indices.get(entry_id) orelse return false;
    var raw = &shell.entries.items[entry_index].raw_bytes;
    raw.class = .command_output;
    if (std.mem.eql(u8, raw.bytes, desired)) return false;
    const replacement = try mem_utils.dupe(alloc, desired);
    mem_utils.free(alloc, raw.bytes);
    raw.bytes = replacement;
    return true;
}

test "i18n command status and folded hints fit narrow CJK cell budgets" {
    const alloc = std.testing.allocator;
    for ([_]i18n.Locale{ .zh, .ja }) |locale| {
        for ([_]u16{ 1, 12, 27, 80 }) |cols| {
            const hint = try foldedHint(alloc, locale, 42, cols);
            defer alloc.free(hint);
            try std.testing.expect(std.unicode.utf8ValidateSlice(hint));
            try std.testing.expect(display_width.visibleWidth(hint) <= cols);
            const status = try processStatusRow(alloc, locale, .timed_out, cols);
            defer alloc.free(status);
            try std.testing.expect(std.unicode.utf8ValidateSlice(status));
            try std.testing.expect(display_width.visibleWidth(status) <= cols);
        }
    }
}
