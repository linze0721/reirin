const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const test_tier = @import("test_tier");
const builtin = @import("builtin");
const telemetry = @import("../../core/telemetry/telemetry.zig");
const display_width = @import("../../core/shared/display_width.zig");
const types = @import("../../core/shared/types.zig");
const ui_terminal = @import("../terminal/terminal.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const frame_cell_match = @import("frame_cell_match.zig");
const frame_scroll_plan = @import("frame_scroll_plan.zig");
const frame_surface = @import("frame_surface.zig");
const paint_plan = @import("paint_plan.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;

pub const ShadowCommitState = enum {
    committed,
    terminal_partial_write,
    shadow_feed_failed,

    pub fn is_committed(self: ShadowCommitState) bool {
        return self == .committed;
    }
};

pub const FrameSinkWriteResult = union(enum) {
    complete,
    partial: struct {
        accepted_bytes: usize,
        err: anyerror,
    },
};

pub const FrameSink = struct {
    ctx: *anyopaque,
    write_frame: *const fn (ctx: *anyopaque, metrics: *Metrics, bytes: []const u8) FrameSinkWriteResult,
};

pub const FrameTerminalTransition = union(enum) {
    none,
    restore_normal_screen: struct {
        mouse_tracking_active: bool,
    },

    fn sequence(self: FrameTerminalTransition) []const u8 {
        return switch (self) {
            .none => "",
            .restore_normal_screen => |restore| ui_terminal.alternateScreenFrameRestoreSequence(
                restore.mouse_tracking_active,
            ),
        };
    }
};

pub const FrameReset = enum {
    none,
    clear,
    ris,

    pub fn fromPlan(reset_terminal: bool, history_reset_uses_ris: bool) FrameReset {
        if (!reset_terminal) return .none;
        return if (history_reset_uses_ris) .ris else .clear;
    }
};

/// Per-frame working storage retained across frames by one frame owner, so a
/// steady frame allocates no full grids or wire buffer. Every field is plain
/// scratch: contents never carry meaning between frames, and a grid whose
/// dimensions changed (resize) is reallocated on next use.
pub const FrameScratch = struct {
    const max_retained_wire_bytes: usize = 64 * 1024;

    /// Target grid built from the frame surface.
    target: ?vt_emulator.Grid = null,
    /// Terminal state after planned movement (diff baseline).
    post_movement: ?vt_emulator.Grid = null,
    /// Retired authoritative shadow; reused for scroll attribution and becomes the next fed shadow.
    spare_shadow: ?vt_emulator.Grid = null,
    wire: std.ArrayList(u8) = .empty,
    surface_cells: std.ArrayList(frame_surface.FrameCell) = .empty,

    pub fn deinit(self: *FrameScratch, alloc: Allocator) void {
        inline for (.{ &self.target, &self.post_movement, &self.spare_shadow }) |slot| {
            if (slot.*) |*grid| grid.deinit();
        }
        self.wire.deinit(alloc);
        self.surface_cells.deinit(alloc);
        self.* = .{};
    }
};

pub const FrameCommitInput = struct {
    previous: *vt_emulator.Grid,
    surface: *const frame_surface.FrameSurface,
    repaint_window: paint_plan.FrameRepaintWindow,
    synchronized_update: bool,
    history_reset_uses_ris: bool = false,
    scroll_plan: frame_scroll_plan.FrameScrollPlan,
    document_append: frame_scroll_plan.FrameDocumentAppend = .{},
    terminal_transition: FrameTerminalTransition = .none,
    prepared_movement: ?*const PreparedTerminalMovement = null,
    sink: FrameSink,
    metrics: *Metrics,
    scratch: ?*FrameScratch = null,
};

pub const TerminalMovementSegment = struct {
    start: usize = 0,
    end: usize = 0,
    scroll_rows: u16 = 0,

    pub fn hasBytes(self: TerminalMovementSegment) bool {
        return self.end > self.start;
    }

    fn absolute(self: TerminalMovementSegment, base: usize) TerminalMovementSegment {
        return .{
            .start = base + self.start,
            .end = base + self.end,
            .scroll_rows = self.scroll_rows,
        };
    }
};

const TerminalMovementSegments = struct {
    terminal_transition: TerminalMovementSegment = .{},
    document_append: TerminalMovementSegment = .{},
    alignment_scroll: TerminalMovementSegment = .{},
};

const FrameScrollAttribution = struct {
    control_prefix_scroll_rows: u16 = 0,
    document_append_scroll_rows: u16 = 0,
    alignment_scroll_rows: u16 = 0,
    movement_gap_scroll_rows: u16 = 0,
    paint_tail_scroll_rows: u16 = 0,

    fn neutralScrollRows(self: FrameScrollAttribution) u16 {
        return self.control_prefix_scroll_rows +|
            self.movement_gap_scroll_rows +|
            self.paint_tail_scroll_rows;
    }

    fn totalScrollRows(self: FrameScrollAttribution) u16 {
        return self.document_append_scroll_rows +| self.alignment_scroll_rows +| self.neutralScrollRows();
    }
};

pub const PreparedTerminalMovement = struct {
    bytes: []u8,
    post_movement: vt_emulator.Grid,
    /// Scratch slot that receives `post_movement` back on `deinit`.
    post_movement_slot: ?*?vt_emulator.Grid = null,
    document_append_start: usize = 0,
    document_append_end: usize = 0,
    segments: TerminalMovementSegments = .{},
    scroll_rows: frame_scroll_plan.TerminalMovementRows = .{
        .planned_scroll_rows = 0,
        .materialized_scroll_rows = 0,
        .alignment_scroll_rows = 0,
        .expected_scroll_rows = 0,
    },
    terminal_transition: FrameTerminalTransition = .none,
    reset: FrameReset = .none,
    sync_prefix_offset: usize = 0,
    reset_replay: bool = false,
    source_rows: u16,
    source_cols: u16,
    target_rows: u16,
    target_cols: u16,

    pub fn deinit(self: *PreparedTerminalMovement, alloc: Allocator) void {
        if (self.bytes.len > 0) mem_utils.free(alloc, self.bytes);
        returnScratchGrid(self.post_movement_slot, &self.post_movement);
        self.* = undefined;
    }

    fn hasDocumentAppend(self: PreparedTerminalMovement) bool {
        return self.segments.document_append.hasBytes();
    }

    fn validateForCommit(
        self: *const PreparedTerminalMovement,
        source: *const vt_emulator.Grid,
        target_cols: u16,
        target_rows: u16,
        planned_scroll_rows: u16,
        non_deferable_scroll_rows: u16,
        terminal_transition: FrameTerminalTransition,
        reset: FrameReset,
        reset_replay: bool,
    ) !void {
        const expected_rows = try resolveTerminalMovementRows(
            planned_scroll_rows,
            self.scroll_rows.materialized_scroll_rows,
            non_deferable_scroll_rows,
            reset_replay,
            source.cols,
            source.rows,
            target_cols,
            target_rows,
        );
        if (self.source_rows != source.rows or
            self.source_cols != source.cols or
            self.target_rows != target_rows or
            self.target_cols != target_cols or
            !std.meta.eql(self.scroll_rows, expected_rows) or
            !std.meta.eql(self.terminal_transition, terminal_transition) or
            self.reset != reset or
            (self.reset == .ris) != (self.sync_prefix_offset > 0) or
            self.sync_prefix_offset > self.bytes.len or
            (self.hasDocumentAppend() and self.sync_prefix_offset > self.document_append_start) or
            self.reset_replay != reset_replay or
            self.segments.terminal_transition.scroll_rows != 0 or
            self.segments.document_append.scroll_rows != self.scroll_rows.materialized_scroll_rows or
            self.segments.alignment_scroll.scroll_rows != self.scroll_rows.alignment_scroll_rows)
        {
            return error.InvalidFrameScrollPlan;
        }
    }

    fn documentAppendWireRange(self: *const PreparedTerminalMovement, prefix_len: usize) DocumentAppendWireRange {
        if (!self.hasDocumentAppend()) return .{};
        return .{
            .start = prefix_len + self.document_append_start,
            .end = prefix_len + self.document_append_end,
        };
    }
};

pub const FrameCommitResult = struct {
    bytes_written: usize,
    changed_cells: usize,
    full_repaint: bool,
    scroll_commit: frame_scroll_plan.FrameScrollCommit,
    scroll_attribution: FrameScrollAttribution = .{},
    document_append_committed: bool = false,
    committed_cursor_row: u16,
    committed_cursor_col: u16,
    shadow_state: ShadowCommitState,
    next_invalidation: paint_plan.FrameInvalidationSet,

    pub fn state(self: FrameCommitResult) ShadowCommitState {
        return self.shadow_state;
    }

    pub fn is_committed(self: FrameCommitResult) bool {
        return self.state().is_committed();
    }

    pub fn terminal_scroll_rows_applied(self: FrameCommitResult) u16 {
        return self.scroll_commit.physical_terminal_scroll_rows;
    }

    pub fn document_append_applied(self: FrameCommitResult) bool {
        return self.document_append_committed;
    }

    pub fn retry_invalidation(self: FrameCommitResult) ?paint_plan.FrameInvalidationRange {
        if (self.is_committed()) return null;
        std.debug.assert(self.next_invalidation.len <= 1);
        if (self.next_invalidation.isEmpty()) return null;
        return self.next_invalidation.ranges()[0];
    }

    pub fn scrollCommit(
        self: FrameCommitResult,
        scroll_plan: frame_scroll_plan.FrameScrollPlan,
    ) frame_scroll_plan.FrameScrollCommit {
        std.debug.assert(self.scroll_commit.matchesPlan(scroll_plan));
        return self.scroll_commit;
    }
};

const CleanupState = enum {
    none,
    complete,
    failed,
};

const DocumentAppendWireRange = struct {
    start: usize = 0,
    end: usize = 0,

    fn isEmpty(self: DocumentAppendWireRange) bool {
        return self.end == 0;
    }

    fn committed(self: DocumentAppendWireRange, accepted_bytes: usize) bool {
        return !self.isEmpty() and accepted_bytes >= self.end;
    }

    fn interrupted(self: DocumentAppendWireRange, accepted_bytes: usize) bool {
        return !self.isEmpty() and accepted_bytes > self.start and !self.committed(accepted_bytes);
    }
};

const AcceptedFrameWrite = struct {
    accepted_bytes: usize,
    applied_scroll_rows: u16,
    scroll_attribution: FrameScrollAttribution,
    document_append_committed: bool,
    document_append_interrupted: bool,
};

const FrameMovementSegments = struct {
    movement_start: usize = 0,
    movement_end: usize = 0,
    document_append: TerminalMovementSegment = .{},
    alignment_scroll: TerminalMovementSegment = .{},

    fn fromPreparedMovement(prefix_len: usize, movement: PreparedTerminalMovement) FrameMovementSegments {
        return .{
            .movement_start = if (movement.sync_prefix_offset == 0) prefix_len else 0,
            .movement_end = prefix_len + movement.bytes.len,
            .document_append = movement.segments.document_append.absolute(prefix_len),
            .alignment_scroll = movement.segments.alignment_scroll.absolute(prefix_len),
        };
    }
};

const ScrollAttributionBucket = enum {
    control_prefix,
    document_append,
    alignment_scroll,
    movement_gap,
    paint_tail,
};

const ScrollAttributionResult = struct {
    attribution: FrameScrollAttribution = .{},
    simulated: ?vt_emulator.Grid = null,
};

const ShadowCommitTestStats = struct {
    shadow_clones: usize = 0,
    wire_frame_bytes_emulated: usize = 0,
};

const ShadowTestFault = enum {
    none,
    normal_clone_feed,
    normal_clone_invalid,
    repair_resize,
    repair_canonical_feed,
};

var shadow_test_fault: if (builtin.is_test) ShadowTestFault else void = if (builtin.is_test) .none else {};
var shadow_commit_test_stats: if (builtin.is_test) ShadowCommitTestStats else void = if (builtin.is_test) .{} else {};

pub fn flushFrame(input: FrameCommitInput) !FrameCommitResult {
    try input.surface.plan.validate();
    try input.surface.validate();

    const alloc = input.surface.alloc;
    const target_slot: ?*?vt_emulator.Grid = if (input.scratch) |scratch| &scratch.target else null;
    var target = if (target_slot) |slot| blk: {
        var grid = slot.* orelse try vt_emulator.Grid.init(alloc, input.surface.cols, input.surface.rows);
        slot.* = null;
        errdefer grid.deinit();
        try input.surface.copyToTargetGridInto(&grid);
        break :blk grid;
    } else try input.surface.copyToTargetGrid(alloc);
    defer returnScratchGrid(target_slot, &target);
    // NO_COLOR and TERM=dumb: every committed cell is color free, so the diff
    // emits no color and the authoritative shadow never records one.
    if (!shared_theme.colorEnabled()) stripCellColors(&target);
    try input.scroll_plan.validate(target.rows);
    try input.repaint_window.validate(input.surface.plan);

    const repaint_window = input.repaint_window;
    const terminal_scroll_rows = input.scroll_plan.terminal_scroll_rows;
    if (input.document_append.reset_replay and !input.surface.plan.reset_terminal) {
        return error.InvalidFrameScrollPlan;
    }
    const reset = FrameReset.fromPlan(input.surface.plan.reset_terminal, input.history_reset_uses_ris);
    var local_movement: ?PreparedTerminalMovement = null;
    defer if (local_movement) |*movement| movement.deinit(alloc);
    const movement = if (input.prepared_movement) |prepared|
        prepared
    else blk: {
        local_movement = try prepareTerminalMovementWithScratch(
            alloc,
            null,
            input.previous,
            input.document_append,
            terminal_scroll_rows,
            input.scroll_plan.preserved_release_rows,
            target.cols,
            target.rows,
            0,
            input.terminal_transition,
            reset,
            &.{},
        );
        break :blk &local_movement.?;
    };
    try movement.validateForCommit(
        input.previous,
        target.cols,
        target.rows,
        terminal_scroll_rows,
        input.scroll_plan.preserved_release_rows,
        input.terminal_transition,
        reset,
        input.document_append.reset_replay,
    );
    const terminal_scroll_bytes = movement.bytes;
    if (terminal_scroll_rows > 0 or movement.hasDocumentAppend()) {
        telemetry.log(
            .debug,
            "frame_commit",
            .{},
            "terminal_movement planned_rows={d} materialized_rows={d} alignment_rows={d} append_bytes={d} append_wire_bytes={d}",
            .{
                terminal_scroll_rows,
                movement.scroll_rows.materialized_scroll_rows,
                movement.scroll_rows.alignment_scroll_rows,
                input.document_append.bytes.len,
                movement.document_append_end -| movement.document_append_start,
            },
        );
    }

    const dimensions_changed = input.previous.rows != target.rows or input.previous.cols != target.cols;
    const previous_for_diff = movement.post_movement;
    const changed_cells = countChangedCells(previous_for_diff, target, repaint_window);
    const full_repaint = input.surface.plan.reset_terminal or dimensions_changed or terminal_scroll_rows > 0 or invalidationRequiresFullRepaint(input.surface.plan.invalidation);
    if (terminal_scroll_bytes.len == 0 and
        terminal_scroll_rows == 0 and
        !full_repaint and
        changed_cells == 0 and
        cursorMatches(previous_for_diff, target))
    {
        telemetry.log(
            .debug,
            "frame_commit",
            .{},
            "skipped_noop bytes=0 changed_cells=0 band={d}..{d} cursor={d},{d}",
            .{ firstRepaintRow(repaint_window), lastRepaintRow(repaint_window), target.cursor_row, target.cursor_col },
        );
        return committed_result(
            0,
            0,
            false,
            input.scroll_plan.commit(0),
            .{},
            false,
            &target,
        );
    }

    var wire_frame: std.Io.Writer.Allocating = if (input.scratch) |scratch| blk: {
        if (scratch.wire.capacity > FrameScratch.max_retained_wire_bytes) {
            scratch.wire.clearAndFree(alloc);
        } else {
            scratch.wire.clearRetainingCapacity();
        }
        break :blk .fromArrayList(alloc, &scratch.wire);
    } else .init(alloc);
    defer if (input.scratch) |scratch| {
        scratch.wire = wire_frame.toArrayList();
        if (scratch.wire.capacity > FrameScratch.max_retained_wire_bytes) {
            scratch.wire.clearAndFree(alloc);
        }
    } else mem_utils.deinitWriter(&wire_frame);
    const prefix_len = try composeWireFrame(
        &wire_frame,
        input,
        &previous_for_diff,
        &target,
        repaint_window,
        full_repaint,
        movement,
    );
    const wire_frame_bytes = wire_frame.written();
    const document_append_range = movement.documentAppendWireRange(prefix_len);
    const frame_movement_segments = FrameMovementSegments.fromPreparedMovement(prefix_len, movement.*);
    const spare_slot: ?*?vt_emulator.Grid = if (input.scratch) |scratch| &scratch.spare_shadow else null;
    const validated_scroll = try validateFrameScrollAttribution(
        alloc,
        input.previous,
        target.cols,
        target.rows,
        wire_frame_bytes,
        frame_movement_segments,
        movement.scroll_rows,
        spare_slot,
        true,
    );
    const complete_scroll_attribution = validated_scroll.attribution;
    var fed_shadow = validated_scroll.simulated.?;
    var fed_shadow_initialized = true;
    defer if (fed_shadow_initialized) returnScratchGrid(spare_slot, &fed_shadow);

    const sink_result = input.sink.write_frame(input.sink.ctx, input.metrics, wire_frame_bytes);
    const accepted_write = try acceptedFrameWrite(
        alloc,
        input.previous,
        target.cols,
        target.rows,
        wire_frame_bytes,
        sink_result,
        document_append_range,
        frame_movement_segments,
        complete_scroll_attribution,
    );
    const scroll_commit = input.scroll_plan.commitWithExpectedRows(
        accepted_write.applied_scroll_rows,
        movement.scroll_rows.expected_scroll_rows,
    );
    switch (sink_result) {
        .complete => {},
        .partial => |partial| {
            telemetry.log(
                .debug,
                "frame_commit",
                .{},
                "wire_frame bytes={d} accepted_bytes={d} applied_scroll_rows={d} cleanup={s} err={s}",
                .{ wire_frame_bytes.len, accepted_write.accepted_bytes, accepted_write.applied_scroll_rows, @tagName(CleanupState.none), @errorName(partial.err) },
            );
            return recoverPartialFrame(
                input,
                changed_cells,
                full_repaint,
                wire_frame_bytes,
                accepted_write,
                scroll_commit,
            );
        },
    }

    if (consumeShadowTestFault(.normal_clone_feed)) {
        return shadowFeedFailedWithRepair(input, changed_cells, full_repaint, scroll_commit, accepted_write, error.TestShadowFeedFailure);
    }
    if (consumeShadowTestFault(.normal_clone_invalid)) fed_shadow.defer_sync_updates = true;

    if (!authoritativeShadowHasSteadyState(fed_shadow, previous_for_diff.autowrap, target.cursor_visible)) {
        return shadowFeedFailedWithRepair(input, changed_cells, full_repaint, scroll_commit, accepted_write, error.InvalidAuthoritativeShadowState);
    }

    if (!targetMatches(fed_shadow, target, repaint_window)) {
        return shadowFeedFailedWithRepair(input, changed_cells, full_repaint, scroll_commit, accepted_write, error.ShadowCrossCheckFailed);
    }

    // The retired shadow becomes the next frame's spare.
    std.mem.swap(vt_emulator.Grid, input.previous, &fed_shadow);
    returnScratchGrid(spare_slot, &fed_shadow);
    fed_shadow_initialized = false;

    logWireFrame(wire_frame_bytes.len, accepted_write, .none);

    return committed_result(
        accepted_write.accepted_bytes,
        changed_cells,
        full_repaint,
        scroll_commit,
        accepted_write.scroll_attribution,
        accepted_write.document_append_committed,
        &target,
    );
}

fn committed_result(
    bytes_written: usize,
    changed_cells: usize,
    full_repaint: bool,
    scroll_commit: frame_scroll_plan.FrameScrollCommit,
    scroll_attribution: FrameScrollAttribution,
    document_append_committed: bool,
    target: *const vt_emulator.Grid,
) FrameCommitResult {
    return .{
        .bytes_written = bytes_written,
        .changed_cells = changed_cells,
        .full_repaint = full_repaint,
        .scroll_commit = scroll_commit,
        .scroll_attribution = scroll_attribution,
        .document_append_committed = document_append_committed,
        .committed_cursor_row = target.cursor_row,
        .committed_cursor_col = target.cursor_col,
        .shadow_state = .committed,
        .next_invalidation = paint_plan.FrameInvalidationSet.empty(),
    };
}

fn composeWireFrame(
    wire_frame: *std.Io.Writer.Allocating,
    input: FrameCommitInput,
    previous_for_diff: *const vt_emulator.Grid,
    target: *const vt_emulator.Grid,
    repaint_window: paint_plan.FrameRepaintWindow,
    full_repaint: bool,
    movement: *const PreparedTerminalMovement,
) !usize {
    // RIS and startup modes precede synchronization; document bytes follow it.
    try wire_frame.writer.writeAll(movement.bytes[0..movement.sync_prefix_offset]);
    const prefix_start = wire_frame.written().len;
    if (input.synchronized_update) try wire_frame.writer.writeAll("\x1b[?2026h");
    try wire_frame.writer.writeAll("\x1b[?25l");
    const prefix_len = wire_frame.written().len - prefix_start;
    try wire_frame.writer.writeAll(movement.bytes[movement.sync_prefix_offset..]);

    if (!repaint_window.isEmpty()) {
        if (full_repaint) {
            var clear_baseline = try cloneAuthoritativeShadow(
                input.surface.alloc,
                previous_for_diff,
                target.cols,
                target.rows,
            );
            defer clear_baseline.deinit();

            for (repaint_window.ranges()) |range| {
                const clear_start = wire_frame.written().len;
                try writeBandClears(&wire_frame.writer, range.top, range.bottom);
                const clear_bytes = wire_frame.written()[clear_start..];
                try clear_baseline.feed(clear_bytes);
                try vt_emulator.Grid.diffBand(clear_baseline, target.*, range.top, range.bottom, &wire_frame.writer);
            }
        } else {
            for (repaint_window.ranges()) |range| {
                try vt_emulator.Grid.diffBand(previous_for_diff.*, target.*, range.top, range.bottom, &wire_frame.writer);
            }
        }
    }

    try writeCursorPosition(&wire_frame.writer, target.*);
    if (input.synchronized_update) try wire_frame.writer.writeAll("\x1b[?2026l");
    if (target.cursor_visible) try wire_frame.writer.writeAll("\x1b[?25h");
    return prefix_len;
}

fn recoverPartialFrame(
    input: FrameCommitInput,
    changed_cells: usize,
    full_repaint: bool,
    wire_frame: []const u8,
    accepted_write: AcceptedFrameWrite,
    scroll_commit: frame_scroll_plan.FrameScrollCommit,
) !FrameCommitResult {
    const cleanup = recoveryBytes(input.synchronized_update, input.previous.autowrap);
    switch (input.sink.write_frame(input.sink.ctx, input.metrics, cleanup)) {
        .complete => {},
        .partial => {
            logWireFrame(wire_frame.len, accepted_write, .failed);
            return error.TerminalSyncRecoveryFailed;
        },
    }
    try repairAcceptedScroll(
        input.surface.alloc,
        input.previous,
        input.surface.plan.layout.cols,
        input.surface.plan.layout.rows,
        scroll_commit.physical_terminal_scroll_rows,
    );
    if (accepted_write.document_append_interrupted) {
        return error.DocumentAppendInterrupted;
    }
    logWireFrame(wire_frame.len, accepted_write, .complete);
    return retry_result(
        .terminal_partial_write,
        input.surface.plan,
        scroll_commit,
        input.repaint_window,
        .partial_write,
        changed_cells,
        full_repaint,
        accepted_write.accepted_bytes + cleanup.len,
        accepted_write.scroll_attribution,
        accepted_write.document_append_committed,
    );
}

fn logWireFrame(wire_frame_len: usize, accepted_write: AcceptedFrameWrite, cleanup: CleanupState) void {
    telemetry.log(
        .debug,
        "frame_commit",
        .{},
        "wire_frame bytes={d} accepted_bytes={d} applied_scroll_rows={d} cleanup={s}",
        .{ wire_frame_len, accepted_write.accepted_bytes, accepted_write.applied_scroll_rows, @tagName(cleanup) },
    );
}

fn retry_result(
    state: ShadowCommitState,
    plan: paint_plan.PaintPlan,
    scroll_commit: frame_scroll_plan.FrameScrollCommit,
    repaint_window: paint_plan.FrameRepaintWindow,
    reason: paint_plan.FrameInvalidationReason,
    changed_cells: usize,
    full_repaint: bool,
    bytes_written: usize,
    scroll_attribution: FrameScrollAttribution,
    document_append_applied: bool,
) FrameCommitResult {
    std.debug.assert(!state.is_committed());
    var next_invalidation = repaint_window.retryInvalidations(reason);
    if (next_invalidation.isEmpty()) {
        const band = paint_plan.paintedContentBand(plan);
        std.debug.assert(!band.isEmpty());
        next_invalidation.replaceWith(.{
            .reason = reason,
            .top = band.top,
            .bottom = band.bottom,
        });
    }
    std.debug.assert(next_invalidation.len == 1);
    return .{
        .bytes_written = bytes_written,
        .changed_cells = changed_cells,
        .full_repaint = full_repaint,
        .scroll_commit = scroll_commit,
        .scroll_attribution = scroll_attribution,
        .document_append_committed = document_append_applied,
        .committed_cursor_row = 0,
        .committed_cursor_col = 0,
        .shadow_state = state,
        .next_invalidation = next_invalidation,
    };
}

fn recoveryBytes(synchronized_update: bool, expected_autowrap: bool) []const u8 {
    if (synchronized_update) {
        return if (expected_autowrap)
            "\x18\x1b]8;;\x1b\\\x1b[0m\x1b[?2026l\x1b[?25h"
        else
            "\x18\x1b]8;;\x1b\\\x1b[0m\x1b[?2026l\x1b[?7l\x1b[?25h";
    }
    return if (expected_autowrap)
        "\x18\x1b]8;;\x1b\\\x1b[0m\x1b[?25h"
    else
        "\x18\x1b]8;;\x1b\\\x1b[0m\x1b[?7l\x1b[?25h";
}

fn acceptedBytesForSinkResult(bytes: []const u8, result: FrameSinkWriteResult) !usize {
    return switch (result) {
        .complete => bytes.len,
        .partial => |partial| if (partial.accepted_bytes <= bytes.len)
            partial.accepted_bytes
        else
            error.InvalidFrameSinkProgress,
    };
}

fn acceptedFrameWrite(
    alloc: Allocator,
    authoritative: *const vt_emulator.Grid,
    target_cols: u16,
    target_rows: u16,
    wire_frame: []const u8,
    sink_result: FrameSinkWriteResult,
    document_append_range: DocumentAppendWireRange,
    frame_movement_segments: FrameMovementSegments,
    complete_scroll_attribution: ?FrameScrollAttribution,
) !AcceptedFrameWrite {
    const accepted_bytes = try acceptedBytesForSinkResult(wire_frame, sink_result);
    const scroll_attribution = if (complete_scroll_attribution != null and accepted_bytes == wire_frame.len)
        complete_scroll_attribution.?
    else
        (try attributeTerminalScrollRowsWithScratch(
            alloc,
            null,
            authoritative,
            target_cols,
            target_rows,
            wire_frame,
            accepted_bytes,
            frame_movement_segments,
            false,
        )).attribution;
    return .{
        .accepted_bytes = accepted_bytes,
        .applied_scroll_rows = scroll_attribution.totalScrollRows(),
        .scroll_attribution = scroll_attribution,
        .document_append_committed = document_append_range.committed(accepted_bytes),
        .document_append_interrupted = document_append_range.interrupted(accepted_bytes),
    };
}

fn validateFrameScrollAttribution(
    alloc: Allocator,
    authoritative: *const vt_emulator.Grid,
    target_cols: u16,
    target_rows: u16,
    wire_frame: []const u8,
    frame_movement_segments: FrameMovementSegments,
    movement_rows: frame_scroll_plan.TerminalMovementRows,
    scratch_slot: ?*?vt_emulator.Grid,
    retain_simulated: bool,
) !ScrollAttributionResult {
    var result = try attributeTerminalScrollRowsWithScratch(
        alloc,
        scratch_slot,
        authoritative,
        target_cols,
        target_rows,
        wire_frame,
        wire_frame.len,
        frame_movement_segments,
        retain_simulated,
    );
    errdefer if (result.simulated) |*simulated| returnScratchGrid(scratch_slot, simulated);
    const attribution = result.attribution;
    if (attribution.neutralScrollRows() != 0 or
        attribution.document_append_scroll_rows != movement_rows.materialized_scroll_rows or
        attribution.alignment_scroll_rows != movement_rows.alignment_scroll_rows or
        attribution.totalScrollRows() != movement_rows.emittedScrollRows())
    {
        return error.InvalidFrameScrollPlan;
    }
    return result;
}

fn attributeTerminalScrollRowsWithScratch(
    alloc: Allocator,
    scratch_slot: ?*?vt_emulator.Grid,
    authoritative: *const vt_emulator.Grid,
    target_cols: u16,
    target_rows: u16,
    wire_frame: []const u8,
    accepted_len: usize,
    frame_movement_segments: FrameMovementSegments,
    retain_simulated: bool,
) !ScrollAttributionResult {
    if (accepted_len == 0 and !retain_simulated) return .{};
    var simulated = try cloneAuthoritativeShadowInto(alloc, scratch_slot, authoritative, target_cols, target_rows);
    var return_simulated = true;
    defer if (return_simulated) returnScratchGrid(scratch_slot, &simulated);
    var attribution: FrameScrollAttribution = .{};
    var cursor: usize = 0;

    if (accepted_len > 0) {
        const movement_segments = [_]struct { segment: TerminalMovementSegment, bucket: ScrollAttributionBucket }{
            .{ .segment = frame_movement_segments.document_append, .bucket = .document_append },
            .{ .segment = frame_movement_segments.alignment_scroll, .bucket = .alignment_scroll },
        };
        for (movement_segments) |entry| {
            if (!entry.segment.hasBytes()) continue;
            const segment_start = @min(entry.segment.start, accepted_len);
            try feedNeutralAttributionRange(&simulated, wire_frame, cursor, segment_start, frame_movement_segments, &attribution);
            cursor = segment_start;
            const segment_end = @min(entry.segment.end, accepted_len);
            try feedAttributionRange(&simulated, wire_frame, cursor, segment_end, entry.bucket, &attribution);
            cursor = segment_end;
        }

        try feedNeutralAttributionRange(&simulated, wire_frame, cursor, accepted_len, frame_movement_segments, &attribution);
    }

    if (retain_simulated) {
        return_simulated = false;
        return .{
            .attribution = attribution,
            .simulated = simulated,
        };
    }
    return .{ .attribution = attribution };
}

fn feedNeutralAttributionRange(
    simulated: *vt_emulator.Grid,
    wire_frame: []const u8,
    start: usize,
    end: usize,
    frame_movement_segments: FrameMovementSegments,
    attribution: *FrameScrollAttribution,
) !void {
    var cursor = start;
    if (cursor < @min(end, frame_movement_segments.movement_start)) {
        const control_end = @min(end, frame_movement_segments.movement_start);
        try feedAttributionRange(simulated, wire_frame, cursor, control_end, .control_prefix, attribution);
        cursor = control_end;
    }
    if (cursor < @min(end, frame_movement_segments.movement_end)) {
        const movement_gap_end = @min(end, frame_movement_segments.movement_end);
        try feedAttributionRange(simulated, wire_frame, cursor, movement_gap_end, .movement_gap, attribution);
        cursor = movement_gap_end;
    }
    if (cursor < end) {
        try feedAttributionRange(simulated, wire_frame, cursor, end, .paint_tail, attribution);
    }
}

fn feedAttributionRange(
    simulated: *vt_emulator.Grid,
    wire_frame: []const u8,
    start: usize,
    end: usize,
    bucket: ScrollAttributionBucket,
    attribution: *FrameScrollAttribution,
) !void {
    if (end <= start) return;
    if (builtin.is_test) shadow_commit_test_stats.wire_frame_bytes_emulated += end - start;
    var stats: vt_emulator.FeedStats = .{};
    try simulated.feedWithStats(wire_frame[start..end], &stats);
    switch (bucket) {
        .control_prefix => attribution.control_prefix_scroll_rows +|= stats.scroll_rows,
        .document_append => attribution.document_append_scroll_rows +|= stats.scroll_rows,
        .alignment_scroll => attribution.alignment_scroll_rows +|= stats.scroll_rows,
        .movement_gap => attribution.movement_gap_scroll_rows +|= stats.scroll_rows,
        .paint_tail => attribution.paint_tail_scroll_rows +|= stats.scroll_rows,
    }
}

fn authoritativeShadowHasSteadyState(
    shadow: vt_emulator.Grid,
    expected_autowrap: bool,
    expected_cursor_visible: bool,
) bool {
    return !shadow.defer_sync_updates and
        !shadow.sync_active and
        shadow.autowrap == expected_autowrap and
        shadow.cursor_visible == expected_cursor_visible and
        shadow.current_style.eql(.{});
}

fn cloneAuthoritativeShadow(
    alloc: Allocator,
    authoritative: *const vt_emulator.Grid,
    target_cols: u16,
    target_rows: u16,
) !vt_emulator.Grid {
    var next = try authoritative.clone(alloc);
    errdefer next.deinit();
    try adoptAuthoritativeShadowState(&next, authoritative, target_cols, target_rows);
    return next;
}

/// `cloneAuthoritativeShadow` into a reusable scratch slot. With no slot it
/// returns a fresh clone; the caller owns the result only in that case.
fn cloneAuthoritativeShadowInto(
    alloc: Allocator,
    slot: ?*?vt_emulator.Grid,
    authoritative: *const vt_emulator.Grid,
    target_cols: u16,
    target_rows: u16,
) !vt_emulator.Grid {
    if (builtin.is_test) shadow_commit_test_stats.shadow_clones += 1;
    const storage = slot orelse return cloneAuthoritativeShadow(alloc, authoritative, target_cols, target_rows);
    var next = storage.* orelse try vt_emulator.Grid.init(alloc, authoritative.cols, authoritative.rows);
    storage.* = null;
    errdefer next.deinit();
    try authoritative.cloneInto(&next);
    try adoptAuthoritativeShadowState(&next, authoritative, target_cols, target_rows);
    return next;
}

fn adoptAuthoritativeShadowState(
    next: *vt_emulator.Grid,
    authoritative: *const vt_emulator.Grid,
    target_cols: u16,
    target_rows: u16,
) !void {
    try next.copySavedNormalScreenFrom(authoritative.*);
    try next.resize(target_cols, target_rows);
    next.defer_sync_updates = false;
    next.autowrap = authoritative.autowrap;
    next.cursor_row = @min(@max(authoritative.cursor_row, 1), target_rows);
    next.cursor_col = @min(@max(authoritative.cursor_col, 1), target_cols);
    next.cursor_visible = authoritative.cursor_visible;
    next.pending_wrap = authoritative.pending_wrap;
    try next.copyPresentationStateFrom(authoritative.*);
}

/// Returns a grid taken from a scratch slot back to it (or frees it when the
/// frame has no scratch).
fn returnScratchGrid(slot: ?*?vt_emulator.Grid, grid: *vt_emulator.Grid) void {
    if (slot) |storage| {
        if (storage.*) |*stale| stale.deinit();
        storage.* = grid.*;
    } else {
        grid.deinit();
    }
    grid.* = undefined;
}

test "normal-screen transition precedes document movement in the prepared shadow" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try seedAlternateScreen(&previous);

    const append: frame_scroll_plan.FrameDocumentAppend = .{ .bytes = "doc", .start_row = 2, .start_col = 1 };
    var movement = try prepareTerminalMovementForFrame(std.testing.allocator, &previous, append, 0, 0, 8, 4, 0, restore_transition, .none, &.{});
    defer movement.deinit(std.testing.allocator);

    const transition = movement.segments.terminal_transition;
    try std.testing.expectEqualStrings(
        ui_terminal.alternateScreenFrameRestoreSequence(true),
        movement.bytes[transition.start..transition.end],
    );
    try std.testing.expectEqual(transition.end, movement.segments.document_append.start);

    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(std.testing.allocator);
    try movement.post_movement.rowTextTrimmed(1, &row);
    try std.testing.expectEqualStrings("normal", row.items);
    row.clearRetainingCapacity();
    try movement.post_movement.rowTextTrimmed(2, &row);
    try std.testing.expectEqualStrings("doc", row.items);
}

fn feedCanonicalScroll(shadow: *vt_emulator.Grid, target_rows: u16, accepted_scroll_rows: u16) !void {
    var scroll: std.Io.Writer.Allocating = .init(shadow.alloc);
    defer mem_utils.deinitWriter(&scroll);
    try writeTerminalScroll(&scroll.writer, accepted_scroll_rows, target_rows);
    try shadow.feed(scroll.written());
}

fn repairAcceptedScroll(
    alloc: Allocator,
    authoritative: *vt_emulator.Grid,
    target_cols: u16,
    target_rows: u16,
    accepted_scroll_rows: u16,
) !void {
    if (accepted_scroll_rows == 0) return;
    if (consumeShadowTestFault(.repair_resize)) return error.ShadowScrollRepairFailed;

    var repaired = cloneAuthoritativeShadow(alloc, authoritative, target_cols, target_rows) catch
        return error.ShadowScrollRepairFailed;
    errdefer repaired.deinit();
    repaired.cursor_visible = true;
    repaired.sync_active = false;
    if (consumeShadowTestFault(.repair_canonical_feed)) return error.ShadowScrollRepairFailed;
    feedCanonicalScroll(&repaired, target_rows, accepted_scroll_rows) catch
        return error.ShadowScrollRepairFailed;
    if (!authoritativeShadowHasSteadyState(repaired, authoritative.autowrap, true)) {
        return error.ShadowScrollRepairFailed;
    }

    authoritative.deinit();
    authoritative.* = repaired;
}

fn shadowFeedFailedWithRepair(
    input: FrameCommitInput,
    changed_cells: usize,
    full_repaint: bool,
    scroll_commit: frame_scroll_plan.FrameScrollCommit,
    accepted_write: AcceptedFrameWrite,
    err: anyerror,
) !FrameCommitResult {
    telemetry.log(
        .debug,
        "frame_commit",
        .{},
        "shadow_feed_failed bytes={d} changed_cells={d} full_repaint={s} err={s}",
        .{ accepted_write.accepted_bytes, changed_cells, if (full_repaint) "true" else "false", @errorName(err) },
    );
    try repairAcceptedScroll(
        input.surface.alloc,
        input.previous,
        input.surface.plan.layout.cols,
        input.surface.plan.layout.rows,
        scroll_commit.physical_terminal_scroll_rows,
    );
    return retry_result(
        .shadow_feed_failed,
        input.surface.plan,
        scroll_commit,
        input.repaint_window,
        .shadow_feed_failure,
        changed_cells,
        full_repaint,
        accepted_write.accepted_bytes,
        accepted_write.scroll_attribution,
        accepted_write.document_append_committed,
    );
}

fn consumeShadowTestFault(fault: ShadowTestFault) bool {
    if (!builtin.is_test) return false;
    if (shadow_test_fault != fault) return false;
    shadow_test_fault = .none;
    return true;
}

fn invalidationRequiresFullRepaint(set: paint_plan.FrameInvalidationSet) bool {
    for (set.ranges()) |range| {
        switch (range.reason) {
            .reserved_gap_clear, .owned_band_change => {},
            .resize,
            .viewport_reanchor,
            .terminal_scroll,
            .external_clear,
            .toggle_command_output,
            .partial_write,
            .shadow_feed_failure,
            .diagnostic_wipe,
            => return true,
        }
    }
    return false;
}

fn writeBandClears(out: *std.Io.Writer, top: u16, bottom: u16) !void {
    try out.writeAll("\x1b[0m");
    var row = top;
    while (row <= bottom) : (row += 1) {
        try out.print("\x1b[{d};1H\x1b[2K", .{row});
    }
}

fn writeTerminalScroll(out: *std.Io.Writer, scroll_rows: u16, bottom_row: u16) !void {
    if (scroll_rows == 0 or bottom_row == 0) return;
    try out.print("\x1b[{d};1H", .{bottom_row});
    var row: u16 = 0;
    while (row < scroll_rows) : (row += 1) {
        try out.writeByte('\n');
    }
}

fn writeDocumentAppendClear(
    out: *std.Io.Writer,
    start_row: u16,
    start_col: u16,
    target_cols: u16,
    target_rows: u16,
) !void {
    try out.writeAll("\x1b[0m");
    if (start_col < target_cols) {
        try out.writeAll("\x1b[0J");
        return;
    }
    if (start_row == target_rows) return;
    try out.print(
        "\x1b[{d};1H\x1b[0J\x1b[{d};{d}H",
        .{ start_row + 1, start_row, start_col },
    );
}

/// Plans the terminal movement for a frame. The post-movement grid comes from
/// (and returns to, on `deinit`) the frame scratch when one is given.
pub fn prepareTerminalMovementWithScratch(
    alloc: Allocator,
    scratch: ?*FrameScratch,
    authoritative: *const vt_emulator.Grid,
    document_append: frame_scroll_plan.FrameDocumentAppend,
    planned_scroll_rows: u16,
    non_deferable_scroll_rows: u16,
    target_cols: u16,
    target_rows: u16,
    alignment_clear_start_row: u16,
    terminal_transition: FrameTerminalTransition,
    reset: FrameReset,
    transient_erase: []const TransientErase,
) !PreparedTerminalMovement {
    if (document_append.reset_replay and (planned_scroll_rows != 0 or reset == .none)) {
        return error.InvalidFrameScrollPlan;
    }
    const slot: ?*?vt_emulator.Grid = if (scratch) |value| &value.post_movement else null;
    var post_movement = try cloneAuthoritativeShadowInto(alloc, slot, authoritative, target_cols, target_rows);
    errdefer returnScratchGrid(slot, &post_movement);

    var bytes: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&bytes);

    const transition_segment = try appendTerminalTransition(
        &bytes,
        &post_movement,
        terminal_transition,
    );
    const sync_prefix_offset = try appendFrameReset(&bytes, &post_movement, reset);
    if (reset == .none and (planned_scroll_rows > 0 or !document_append.isEmpty())) {
        for (transient_erase) |erase| try appendTransientErase(&bytes, &post_movement, erase);
    }

    const document_segment = try appendDocumentMovement(
        &bytes,
        &post_movement,
        document_append,
        target_cols,
        target_rows,
    );

    const movement_rows = try resolveTerminalMovementRows(
        planned_scroll_rows,
        document_segment.scroll_rows,
        non_deferable_scroll_rows,
        document_append.reset_replay,
        authoritative.cols,
        authoritative.rows,
        target_cols,
        target_rows,
    );
    const requested_alignment_rows =
        planned_scroll_rows -| document_segment.scroll_rows;
    const deferred_alignment_rows =
        requested_alignment_rows -| movement_rows.alignment_scroll_rows;
    if (deferred_alignment_rows > 0) {
        telemetry.log(
            .debug,
            "frame_commit",
            .{},
            "alignment_scroll_deferred rows={d} source={d}x{d} target={d}x{d}",
            .{
                deferred_alignment_rows,
                authoritative.cols,
                authoritative.rows,
                target_cols,
                target_rows,
            },
        );
    }
    const alignment_segment = try appendAlignmentScroll(
        &bytes,
        &post_movement,
        movement_rows.alignment_scroll_rows,
        target_rows,
        if (document_segment.hasBytes()) 0 else alignment_clear_start_row,
    );

    return .{
        .bytes = try bytes.toOwnedSlice(),
        .post_movement = post_movement,
        .post_movement_slot = slot,
        .document_append_start = document_segment.start,
        .document_append_end = document_segment.end,
        .segments = .{
            .terminal_transition = transition_segment,
            .document_append = document_segment,
            .alignment_scroll = alignment_segment,
        },
        .scroll_rows = movement_rows,
        .terminal_transition = terminal_transition,
        .reset = reset,
        .sync_prefix_offset = sync_prefix_offset,
        .reset_replay = document_append.reset_replay,
        .source_rows = authoritative.rows,
        .source_cols = authoritative.cols,
        .target_rows = target_rows,
        .target_cols = target_cols,
    };
}

fn appendFrameReset(
    bytes: *std.Io.Writer.Allocating,
    post_movement: *vt_emulator.Grid,
    reset: FrameReset,
) !usize {
    if (reset == .none) return 0;
    const start = bytes.written().len;
    var sync_prefix_offset: usize = 0;
    if (reset == .ris) {
        try bytes.writer.writeAll("\x1bc");
        try bytes.writer.writeAll(ui_terminal.interactive_mode_enable_sequence);
        sync_prefix_offset = bytes.written().len;
    }
    try bytes.writer.writeAll("\x1b[0m\x1b[2J\x1b[3J\x1b[H");
    const segment = try feedMovementSegment(bytes, post_movement, start);
    if (segment.scroll_rows != 0) return error.InvalidFrameScrollPlan;
    return sync_prefix_offset;
}

fn appendTerminalTransition(
    bytes: *std.Io.Writer.Allocating,
    post_movement: *vt_emulator.Grid,
    transition: FrameTerminalTransition,
) !TerminalMovementSegment {
    const transition_start = bytes.written().len;
    try bytes.writer.writeAll(transition.sequence());
    const transition_segment = try feedMovementSegment(bytes, post_movement, transition_start);
    if (transition_segment.scroll_rows != 0) return error.InvalidFrameScrollPlan;
    return transition_segment;
}

fn resolveTerminalMovementRows(
    planned_scroll_rows: u16,
    materialized_scroll_rows: u16,
    non_deferable_scroll_rows: u16,
    reset_replay: bool,
    source_cols: u16,
    source_rows: u16,
    target_cols: u16,
    target_rows: u16,
) !frame_scroll_plan.TerminalMovementRows {
    if (non_deferable_scroll_rows > planned_scroll_rows) {
        return error.InvalidFrameScrollPlan;
    }
    var rows = try frame_scroll_plan.TerminalMovementRows.resolve(
        planned_scroll_rows,
        materialized_scroll_rows,
        reset_replay,
    );
    if (!reset_replay and
        (source_cols != target_cols or source_rows != target_rows))
    {
        rows.alignment_scroll_rows =
            non_deferable_scroll_rows -| materialized_scroll_rows;
    }
    return rows;
}

fn appendDocumentMovement(
    bytes: *std.Io.Writer.Allocating,
    post_movement: *vt_emulator.Grid,
    document_append: frame_scroll_plan.FrameDocumentAppend,
    target_cols: u16,
    target_rows: u16,
) !TerminalMovementSegment {
    if (document_append.isEmpty()) return .{};
    for (document_append.bytes, 0..) |byte, index| {
        if (byte == '\n' and (index == 0 or document_append.bytes[index - 1] != '\r'))
            return error.InvalidFrameScrollPlan;
    }

    const append_start = bytes.written().len;
    const start_col = try document_append.validatedStartCol(target_cols, target_rows);
    if (document_append.start_pending_wrap and
        (start_col != target_cols or document_append.clear != .remainder or document_append.reset_replay))
    {
        return error.InvalidFrameScrollPlan;
    }
    try bytes.writer.print(
        "\x1b[{d};{d}H",
        .{ document_append.start_row, start_col },
    );
    switch (document_append.clear) {
        .remainder => {
            // Ordinary appends replace everything after the transcript endpoint.
            // Clear it before append rows can promote footer cells into scrollback.
            try writeDocumentAppendClear(
                &bytes.writer,
                document_append.start_row,
                start_col,
                target_cols,
                target_rows,
            );
        },
        .rows => {
            const clear_bottom = (try document_append.validatedClearBottom(target_rows)).?;
            try writeBandClears(&bytes.writer, document_append.start_row, clear_bottom);
            try bytes.writer.print(
                "\x1b[{d};{d}H",
                .{ document_append.start_row, start_col },
            );
        },
    }
    const autowrap_was_enabled = post_movement.autowrap;
    if (!autowrap_was_enabled) try bytes.writer.writeAll("\x1b[?7h");
    if (document_append.start_pending_wrap) {
        try post_movement.writePendingWrapRestore(document_append.start_row, &bytes.writer);
    }
    if (shared_theme.colorEnabled()) {
        try bytes.writer.writeAll(document_append.bytes);
    } else {
        // Appends are whole terminal-wire rows, so no SGR is split here.
        try shared_theme.writeWithoutColor(&bytes.writer, document_append.bytes);
    }
    if (!autowrap_was_enabled) try bytes.writer.writeAll("\x1b[?7l");

    return feedMovementSegment(bytes, post_movement, append_start);
}

/// A presentation-only cell (streaming caret, completion marker, spinner,
/// or a style-only transition) committed into the owned band
/// over a narrow or wide cell. Terminal movement may scroll its row into
/// history, so the movement first restores the cell the overlay replaced;
/// frames without movement let the ordinary diff do it.
pub const TransientErase = struct {
    pub const Kind = enum {
        /// The overlay replaced the glyph (and usually the style).
        glyph_swap,
        /// The overlay kept the codepoint and changed only its style.
        style_only,
    };

    row: u16,
    col: u16,
    /// Cells the overlay and the restored glyph both span: 1, or 2 for a
    /// wide lead whose continuation sits at `col + 1`.
    width: u2 = 1,
    kind: Kind = .glyph_swap,
    /// The overlay glyph the committed frame painted; equals
    /// `restore_codepoint` for style-only cells.
    codepoint: u21,
    /// The overlay style the committed frame painted. Style-only restores
    /// match on it because the codepoint alone cannot identify the overlay.
    style: vt_emulator.Style = .{},
    /// The hyperlink-free transcript glyph underneath, `width` cells wide.
    restore_codepoint: u21 = ' ',
    restore_style: vt_emulator.Style = .{},
};

fn appendTransientErase(
    bytes: *std.Io.Writer.Allocating,
    post_movement: *vt_emulator.Grid,
    erase: TransientErase,
) !void {
    if (erase.width == 0 or erase.width > 2) return;
    const cell = post_movement.cellAt(erase.row, erase.col) orelse return;
    if (cell.codepoint != erase.codepoint or cell.width != erase.width) return;
    if (erase.width == 2) {
        // A wide lead restores only over its own intact continuation; a
        // lead in the last column would wrap instead of overwriting.
        if (erase.col >= post_movement.cols) return;
        const continuation = post_movement.cellAt(erase.row, erase.col + 1).?;
        if (continuation.width != 0) return;
    }
    switch (erase.kind) {
        .glyph_swap => {},
        .style_only => if (!cell.style.eql(committedStyle(erase.style))) return,
    }
    const start = bytes.written().len;
    const w = &bytes.writer;
    try w.print("\x1b[0m\x1b[{d};{d}H", .{ erase.row, erase.col });
    const flags = erase.restore_style.flags;
    if (flags.bold) try w.writeAll("\x1b[1m");
    if (flags.dim) try w.writeAll("\x1b[2m");
    if (flags.italic) try w.writeAll("\x1b[3m");
    if (flags.underline) try w.writeAll("\x1b[4m");
    if (flags.reverse) try w.writeAll("\x1b[7m");
    if (flags.strike) try w.writeAll("\x1b[9m");
    try writeTransientColor(w, committedStyle(erase.restore_style).fg, 38);
    try writeTransientColor(w, committedStyle(erase.restore_style).bg, 48);
    var utf8: [4]u8 = undefined;
    const encoded: ?[]const u8 = if (std.unicode.utf8Encode(erase.restore_codepoint, &utf8)) |len|
        utf8[0..len]
    else |_|
        null;
    // A glyph whose width disagrees with the overlay's would leave half a
    // wide cell or shift the row; blank the full span instead.
    if (encoded != null and display_width.visibleWidth(encoded.?) == erase.width) {
        try w.writeAll(encoded.?);
    } else {
        try w.splatByteAll(' ', erase.width);
    }
    try w.writeAll("\x1b[0m");
    const segment = try feedMovementSegment(bytes, post_movement, start);
    if (segment.scroll_rows != 0) return error.InvalidFrameScrollPlan;
}

fn writeTransientColor(w: *std.Io.Writer, color: vt_emulator.Color, prefix: u8) !void {
    switch (color) {
        .default => {},
        .indexed => |i| try w.print("\x1b[{d};5;{d}m", .{ prefix, i }),
        .rgb => |rgb| try w.print("\x1b[{d};2;{d};{d};{d}m", .{ prefix, rgb.r, rgb.g, rgb.b }),
    }
}

fn stripCellColors(grid: *vt_emulator.Grid) void {
    for (grid.cells) |*cell| {
        cell.style.fg = .default;
        cell.style.bg = .default;
    }
}

/// The style a painted cell reaches the terminal with: color free when color
/// is off, matching `stripCellColors` on the committed target.
fn committedStyle(style: vt_emulator.Style) vt_emulator.Style {
    if (shared_theme.colorEnabled()) return style;
    var stripped = style;
    stripped.fg = .default;
    stripped.bg = .default;
    return stripped;
}

test "terminal movement restores a committed transient cell before scrolling it into history" {
    const alloc = std.testing.allocator;
    var previous = try vt_emulator.Grid.init(alloc, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[1;1Hab\x1b[38;5;75m\xe2\x96\x8c\x1b[0m");
    const erase = [_]TransientErase{.{ .row = 1, .col = 3, .codepoint = 0x258c }};
    var movement = try prepareTerminalMovementForFrame(alloc, &previous, .{}, 1, 0, 8, 4, 0, .none, .none, &erase);
    defer movement.deinit(alloc);
    var physical = try @import("../resize_tests.zig").PhysicalHistoryProbe.init(8, 4);
    defer physical.deinit();
    try physical.feed("\x1b[1;1Hab\x1b[38;5;75m\xe2\x96\x8c\x1b[0m");
    try physical.feed(movement.bytes);
    try std.testing.expect(std.mem.find(u8, movement.bytes, "\xe2\x96\x8c") == null);
    try std.testing.expectEqualStrings("ab\n", physical.history.items);

    // Without movement the erase is not emitted; the ordinary diff owns it.
    var still = try prepareTerminalMovementForFrame(alloc, &previous, .{}, 0, 0, 8, 4, 0, .none, .none, &erase);
    defer still.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), still.bytes.len);
}

test "terminal movement resolves swapped glyphs to real CJK and ASCII before scrolling them into history" {
    const alloc = std.testing.allocator;
    const real_ascii: u21 = 'k';
    const real_wide: u21 = 0x4e2d;
    const ascii_noise: u21 = 'q';
    const wide_noise: u21 = 0x6587;
    var seed_buf: [32]u8 = undefined;
    const seed = try std.fmt.bufPrint(&seed_buf, "\x1b[1;1H{u}{u}", .{ ascii_noise, wide_noise });

    var previous = try vt_emulator.Grid.init(alloc, 8, 4);
    defer previous.deinit();
    try previous.feed(seed);
    try std.testing.expectEqual(@as(u8, 2), previous.cellAt(1, 2).?.width);
    const erase = [_]TransientErase{
        .{ .row = 1, .col = 1, .codepoint = ascii_noise, .restore_codepoint = real_ascii },
        .{ .row = 1, .col = 2, .width = 2, .codepoint = wide_noise, .restore_codepoint = real_wide },
    };
    var movement = try prepareTerminalMovementForFrame(alloc, &previous, .{}, 1, 0, 8, 4, 0, .none, .none, &erase);
    defer movement.deinit(alloc);
    var physical = try @import("../resize_tests.zig").PhysicalHistoryProbe.init(8, 4);
    defer physical.deinit();
    try physical.feed(seed);
    try physical.feed(movement.bytes);
    try std.testing.expectEqualStrings("k\xe4\xb8\xad\n", physical.history.items);
    try std.testing.expectEqual(real_ascii, physical.historyCell(0, 1).?.codepoint);
    try std.testing.expectEqual(real_wide, physical.historyCell(0, 2).?.codepoint);
    try std.testing.expectEqual(@as(u8, 2), physical.historyCell(0, 2).?.width);
    try std.testing.expectEqual(@as(u8, 0), physical.historyCell(0, 3).?.width);

    // A width-2 record over a cell that is no longer a wide lead is not the
    // overlay, and a narrow restore glyph never half-fills a wide span.
    const stale = [_]TransientErase{.{ .row = 1, .col = 1, .width = 2, .codepoint = ascii_noise, .restore_codepoint = real_ascii }};
    var untouched = try prepareTerminalMovementForFrame(alloc, &previous, .{}, 1, 0, 8, 4, 0, .none, .none, &stale);
    defer untouched.deinit(alloc);
    var plain = try prepareTerminalMovementForFrame(alloc, &previous, .{}, 1, 0, 8, 4, 0, .none, .none, &.{});
    defer plain.deinit(alloc);
    try std.testing.expectEqualStrings(plain.bytes, untouched.bytes);
    const mismatched = [_]TransientErase{.{ .row = 1, .col = 2, .width = 2, .codepoint = wide_noise, .restore_codepoint = real_ascii }};
    var blanked = try prepareTerminalMovementForFrame(alloc, &previous, .{}, 1, 0, 8, 4, 0, .none, .none, &mismatched);
    defer blanked.deinit(alloc);
    var blank_probe = try @import("../resize_tests.zig").PhysicalHistoryProbe.init(8, 4);
    defer blank_probe.deinit();
    try blank_probe.feed(seed);
    try blank_probe.feed(blanked.bytes);
    try std.testing.expectEqual(@as(u21, ' '), blank_probe.historyCell(0, 2).?.codepoint);
    try std.testing.expectEqual(@as(u21, ' '), blank_probe.historyCell(0, 3).?.codepoint);
}

test "terminal movement restores a style-only transient cell before scrolling it into history" {
    const alloc = std.testing.allocator;
    var previous = try vt_emulator.Grid.init(alloc, 8, 4);
    defer previous.deinit();
    // Final static style: bold. The overlay repainted `b` in color 75.
    try previous.feed("\x1b[1;1Ha\x1b[38;5;75mb\x1b[0m");
    const overlay_style: vt_emulator.Style = .{ .fg = .{ .indexed = 75 } };
    const resting: vt_emulator.Style = .{ .flags = .{ .bold = true } };
    const erase = [_]TransientErase{.{
        .row = 1,
        .col = 2,
        .kind = .style_only,
        .codepoint = 'b',
        .style = overlay_style,
        .restore_codepoint = 'b',
        .restore_style = resting,
    }};
    var movement = try prepareTerminalMovementForFrame(alloc, &previous, .{}, 1, 0, 8, 4, 0, .none, .none, &erase);
    defer movement.deinit(alloc);
    var physical = try @import("../resize_tests.zig").PhysicalHistoryProbe.init(8, 4);
    defer physical.deinit();
    try physical.feed("\x1b[1;1Ha\x1b[38;5;75mb\x1b[0m");
    try physical.feed(movement.bytes);
    try std.testing.expectEqualStrings("ab\n", physical.history.items);
    try std.testing.expect(physical.historyCell(0, 2).?.style.eql(resting));

    // A cell whose style no longer matches the overlay is not the overlay.
    var repainted = try vt_emulator.Grid.init(alloc, 8, 4);
    defer repainted.deinit();
    try repainted.feed("\x1b[1;1Hab");
    var untouched = try prepareTerminalMovementForFrame(alloc, &repainted, .{}, 1, 0, 8, 4, 0, .none, .none, &erase);
    defer untouched.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, untouched.bytes, "\x1b[1m") == null);
}

fn appendAlignmentScroll(
    bytes: *std.Io.Writer.Allocating,
    post_movement: *vt_emulator.Grid,
    alignment_scroll_rows: u16,
    target_rows: u16,
    clear_start_row: u16,
) !TerminalMovementSegment {
    const alignment_start = bytes.written().len;
    if (alignment_scroll_rows > 0 and clear_start_row > 0) {
        if (clear_start_row > target_rows) return error.InvalidFrameScrollPlan;
        try writeBandClears(&bytes.writer, clear_start_row, target_rows);
    }
    try writeTerminalScroll(&bytes.writer, alignment_scroll_rows, target_rows);
    const alignment_segment = try feedMovementSegment(bytes, post_movement, alignment_start);
    if (alignment_segment.hasBytes() and alignment_segment.scroll_rows != alignment_scroll_rows) {
        return error.InvalidFrameScrollPlan;
    }
    return alignment_segment;
}

fn feedMovementSegment(
    bytes: *std.Io.Writer.Allocating,
    post_movement: *vt_emulator.Grid,
    start: usize,
) !TerminalMovementSegment {
    const end = bytes.written().len;
    if (end == start) return .{
        .start = start,
        .end = end,
        .scroll_rows = 0,
    };
    var stats: vt_emulator.FeedStats = .{};
    try post_movement.feedWithStats(bytes.written()[start..end], &stats);
    return .{
        .start = start,
        .end = end,
        .scroll_rows = stats.scroll_rows,
    };
}

fn writeCursorPosition(out: *std.Io.Writer, target: vt_emulator.Grid) !void {
    var buf: [32]u8 = undefined;
    const seq = try ui_terminal.moveCursorSequence(&buf, target.cursor_row, target.cursor_col);
    try out.writeAll(seq);
}

fn firstRepaintRow(repaint_window: paint_plan.FrameRepaintWindow) u16 {
    if (repaint_window.isEmpty()) return 0;
    return repaint_window.ranges()[0].top;
}

fn lastRepaintRow(repaint_window: paint_plan.FrameRepaintWindow) u16 {
    if (repaint_window.isEmpty()) return 0;
    return repaint_window.ranges()[repaint_window.ranges().len - 1].bottom;
}

fn countChangedCells(prev: vt_emulator.Grid, target: vt_emulator.Grid, repaint_window: paint_plan.FrameRepaintWindow) usize {
    var changed: usize = 0;
    for (repaint_window.ranges()) |range| {
        var row = range.top;
        while (row <= range.bottom) : (row += 1) {
            var col: u16 = 1;
            while (col <= target.cols) : (col += 1) {
                const p = prev.cellAt(row, col).?;
                const n = target.cellAt(row, col).?;
                if (!frame_cell_match.gridCellsEqual(prev, p, target, n)) changed += 1;
            }
        }
    }
    return changed;
}

fn targetMatches(prev: vt_emulator.Grid, target: vt_emulator.Grid, repaint_window: paint_plan.FrameRepaintWindow) bool {
    if (prev.rows != target.rows or prev.cols != target.cols) return false;
    if (!cursorMatches(prev, target)) return false;
    for (repaint_window.ranges()) |range| {
        var row = range.top;
        while (row <= range.bottom) : (row += 1) {
            var col: u16 = 1;
            while (col <= target.cols) : (col += 1) {
                const p = prev.cellAt(row, col).?;
                const n = target.cellAt(row, col).?;
                if (!frame_cell_match.gridCellsEqual(prev, p, target, n)) return false;
            }
        }
    }
    return true;
}

fn cursorMatches(prev: vt_emulator.Grid, target: vt_emulator.Grid) bool {
    return prev.cursor_row == target.cursor_row and
        prev.cursor_col == target.cursor_col and
        prev.cursor_visible == target.cursor_visible;
}

fn testPlan() paint_plan.PaintPlan {
    return .{
        .layout = .{
            .rows = 4,
            .cols = 8,
            .content_bottom = 2,
            .divider_top_row = 3,
            .input_row = 3,
            .divider_bottom_row = 3,
            .hint_row = 4,
        },
        .viewport = .{
            .top_row = 2,
            .bottom_row = 2,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = 1,
            .last_visible_row = 2,
        },
        .footer = .{
            .top = 3,
            .top_divider = 3,
            .banner = 3,
            .banner_active = false,
            .input_base = 3,
            .picker_divider = 3,
            .picker_start = 4,
            .bottom_divider = 3,
            .hint = 4,
            .total_rows = 2,
        },
        .activity = .none,
        .preserved_band = .{ .top = 1, .bottom = 1, .owner = .preserved_shell },
        .transcript_band = .{ .top = 2, .bottom = 2, .owner = .transcript },
        .activity_band = paint_plan.FrameBand.empty(.activity),
        .footer_band = .{ .top = 3, .bottom = 4, .owner = .footer },
        .invalidation = paint_plan.FrameInvalidationSet.empty(),
        .footer_clean_allowed = true,
        .synchronized_update = true,
        .cursor_target = .{ .row = 3, .col = 1, .visible = true },
        .bottom_reserved_rows = 0,
        .preserve_scrollback = true,
    };
}

fn prepareTerminalMovement(
    alloc: Allocator,
    authoritative: *const vt_emulator.Grid,
    document_append: frame_scroll_plan.FrameDocumentAppend,
    planned_scroll_rows: u16,
    target_cols: u16,
    target_rows: u16,
) !PreparedTerminalMovement {
    return prepareTerminalMovementForFrame(
        alloc,
        authoritative,
        document_append,
        planned_scroll_rows,
        planned_scroll_rows,
        target_cols,
        target_rows,
        0,
        .none,
        if (document_append.reset_replay) .clear else .none,
        &.{},
    );
}

fn prepareTerminalMovementForFrame(
    alloc: Allocator,
    authoritative: *const vt_emulator.Grid,
    document_append: frame_scroll_plan.FrameDocumentAppend,
    planned_scroll_rows: u16,
    non_deferable_scroll_rows: u16,
    target_cols: u16,
    target_rows: u16,
    alignment_clear_start_row: u16,
    terminal_transition: FrameTerminalTransition,
    reset: FrameReset,
    transient_erase: []const TransientErase,
) !PreparedTerminalMovement {
    return prepareTerminalMovementWithScratch(
        alloc,
        null,
        authoritative,
        document_append,
        planned_scroll_rows,
        non_deferable_scroll_rows,
        target_cols,
        target_rows,
        alignment_clear_start_row,
        terminal_transition,
        reset,
        transient_erase,
    );
}

const TestSink = struct {
    bytes: std.ArrayList(u8) = .empty,
    fail: bool = false,
    fail_after_prefix: ?usize = null,
    fail_after_scroll_rows: ?u16 = null,
    fail_on_call: ?usize = null,
    invalid_progress: bool = false,
    write_calls: usize = 0,

    fn deinit(self: *TestSink, alloc: Allocator) void {
        self.bytes.deinit(alloc);
    }

    fn frameSink(self: *TestSink) FrameSink {
        return .{ .ctx = self, .write_frame = writeFrame };
    }

    fn writeFrame(ctx: *anyopaque, _: *Metrics, bytes: []const u8) FrameSinkWriteResult {
        const self: *TestSink = @ptrCast(@alignCast(ctx));
        self.write_calls += 1;
        if (self.fail_on_call == self.write_calls) {
            return .{ .partial = .{ .accepted_bytes = 0, .err = error.TestFrameWriteFailure } };
        }
        if (self.write_calls == 1 and self.invalid_progress) {
            return .{ .partial = .{ .accepted_bytes = bytes.len + 1, .err = error.TestFrameWriteFailure } };
        }
        if (self.write_calls == 1) {
            if (self.fail_after_scroll_rows) |rows| {
                const start = std.mem.find(u8, bytes, "\x1b[4;1H") orelse 0;
                const accepted = @min(start + "\x1b[4;1H".len + rows, bytes.len);
                self.bytes.appendSlice(std.testing.allocator, bytes[0..accepted]) catch |err| {
                    return .{ .partial = .{ .accepted_bytes = 0, .err = err } };
                };
                return .{ .partial = .{ .accepted_bytes = accepted, .err = error.TestFrameWriteFailure } };
            }
            if (self.fail_after_prefix) |prefix| {
                const accepted = @min(prefix, bytes.len);
                self.bytes.appendSlice(std.testing.allocator, bytes[0..accepted]) catch |err| {
                    return .{ .partial = .{ .accepted_bytes = 0, .err = err } };
                };
                return .{ .partial = .{ .accepted_bytes = accepted, .err = error.TestFrameWriteFailure } };
            }
            if (self.fail) return .{ .partial = .{ .accepted_bytes = 0, .err = error.TestFrameWriteFailure } };
        }
        self.bytes.appendSlice(std.testing.allocator, bytes) catch |err| {
            return .{ .partial = .{ .accepted_bytes = 0, .err = err } };
        };
        return .complete;
    }
};

fn makeSurface(alloc: Allocator, previous: vt_emulator.Grid, plan: paint_plan.PaintPlan) !frame_surface.FrameSurface {
    var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, previous);
    errdefer surface.deinit();
    _ = try surface.writeAnsiBand(plan.transcript_band.top, 1, "hi", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(plan.footer_band.top, 1, ">", .footer, .same_owner);
    surface.cursor_target = .{ .row = plan.footer_band.top, .col = 2, .visible = true };
    return surface;
}

fn flushTestFrameWith(
    alloc: Allocator,
    previous: *vt_emulator.Grid,
    plan: paint_plan.PaintPlan,
    text: []const u8,
    scratch: ?*FrameScratch,
    sink: *TestSink,
) !FrameCommitResult {
    var metrics: Metrics = .{};
    var surface = try frame_surface.FrameSurface.initFromShadowReusing(
        alloc,
        plan,
        previous.*,
        if (scratch) |value| &value.surface_cells else null,
    );
    defer surface.deinit();
    _ = try surface.writeAnsiBand(plan.transcript_band.top, 1, text, .transcript, .same_owner);
    _ = try surface.writeAnsiBand(plan.footer_band.top, 1, ">", .footer, .same_owner);
    surface.cursor_target = .{ .row = plan.footer_band.top, .col = 2, .visible = true };
    var movement = try prepareTerminalMovementWithScratch(alloc, scratch, previous, .{}, 0, 0, plan.layout.cols, plan.layout.rows, 0, .none, .none, &.{});
    defer movement.deinit(alloc);
    return flushFrame(.{
        .previous = previous,
        .surface = &surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
        .synchronized_update = plan.synchronized_update,
        .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(plan.layout.rows, 1),
        .prepared_movement = &movement,
        .sink = sink.frameSink(),
        .metrics = &metrics,
        .scratch = scratch,
    });
}

test "frame commit under NO_COLOR writes attributes but no color escape" {
    const alloc = std.testing.allocator;
    shared_theme.setColorSupport(.none);
    defer shared_theme.setColorSupport(.full);
    var previous = try vt_emulator.Grid.init(alloc, 8, 4);
    defer previous.deinit();
    var sink = TestSink{};
    defer sink.deinit(alloc);

    const result = try flushTestFrameWith(alloc, &previous, testPlan(), "\x1b[1;38;5;73m❯\x1b[0m\x1b[48;5;239mx", null, &sink);
    try std.testing.expect(result.is_committed());
    const wire = sink.bytes.items;
    try std.testing.expect(std.mem.find(u8, wire, "❯") != null);
    try std.testing.expect(std.mem.find(u8, wire, "\x1b[1m") != null);
    try std.testing.expect(std.mem.find(u8, wire, "\x1b[38;") == null);
    try std.testing.expect(std.mem.find(u8, wire, "\x1b[48;") == null);

    // Document appends reach the terminal without their color parameters.
    var append_previous = try vt_emulator.Grid.init(alloc, 8, 4);
    defer append_previous.deinit();
    const append: frame_scroll_plan.FrameDocumentAppend = .{ .bytes = "\x1b[1;31mdoc\x1b[39;22m", .start_row = 2, .start_col = 1 };
    var movement = try prepareTerminalMovementForFrame(alloc, &append_previous, append, 0, 0, 8, 4, 0, .none, .none, &.{});
    defer movement.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, movement.bytes, "\x1b[1mdoc\x1b[22m") != null);
    try std.testing.expect(std.mem.find(u8, movement.bytes, "31") == null);
}

test "frame scratch reuse matches fresh allocation across resize and keeps no-op frames silent" {
    const alloc = std.testing.allocator;
    var scratch: FrameScratch = .{};
    defer scratch.deinit(alloc);
    var reused_shadow = try vt_emulator.Grid.init(alloc, 8, 4);
    defer reused_shadow.deinit();
    var fresh_shadow = try vt_emulator.Grid.init(alloc, 8, 4);
    defer fresh_shadow.deinit();
    var reused_sink = TestSink{};
    defer reused_sink.deinit(alloc);
    var fresh_sink = TestSink{};
    defer fresh_sink.deinit(alloc);

    const texts = [_][]const u8{ "hi", "hey", "hey", "yo" };
    for (texts, 0..) |text, index| {
        var plan = testPlan();
        if (index >= 3) {
            // Resize: every scratch grid must be rebuilt at the new geometry.
            plan.layout.cols = 12;
            try reused_shadow.resize(12, 4);
            try fresh_shadow.resize(12, 4);
        }
        const reused_before = reused_sink.bytes.items.len;
        const fresh_before = fresh_sink.bytes.items.len;
        const reused = try flushTestFrameWith(alloc, &reused_shadow, plan, text, &scratch, &reused_sink);
        const fresh = try flushTestFrameWith(alloc, &fresh_shadow, plan, text, null, &fresh_sink);
        try std.testing.expect(reused.is_committed());
        try std.testing.expectEqualStrings(
            fresh_sink.bytes.items[fresh_before..],
            reused_sink.bytes.items[reused_before..],
        );
        if (index == 2) {
            // Unchanged content: zero bytes and zero sink writes.
            try std.testing.expectEqual(@as(usize, 0), reused.bytes_written);
            try std.testing.expectEqual(reused_before, reused_sink.bytes.items.len);
        }
        try std.testing.expectEqual(fresh.bytes_written, reused.bytes_written);
        try std.testing.expectEqual(plan.layout.cols, reused_shadow.cols);
    }
    try std.testing.expectEqual(@as(u16, 12), scratch.target.?.cols);
    try std.testing.expectEqual(@as(usize, 12 * 4), scratch.surface_cells.capacity);
}

const TestFrameCommitOptions = struct {
    plan: ?paint_plan.PaintPlan = null,
    /// Prebuilt surface; defaults to `makeSurface` over `surface_shadow`.
    surface: ?*const frame_surface.FrameSurface = null,
    surface_shadow: ?vt_emulator.Grid = null,
    scroll_rows: u16 = 0,
    document_append: frame_scroll_plan.FrameDocumentAppend = .{},
    terminal_transition: FrameTerminalTransition = .none,
    prepared_movement: ?*const PreparedTerminalMovement = null,
    synchronized_update: ?bool = null,
    history_reset_uses_ris: bool = false,
    include_transcript: bool = true,
};

fn flush_test_frame(
    authoritative: *vt_emulator.Grid,
    sink: *TestSink,
    options: TestFrameCommitOptions,
) !FrameCommitResult {
    const plan = options.plan orelse testPlan();
    var owned_surface: ?frame_surface.FrameSurface = null;
    defer if (owned_surface) |*owned| owned.deinit();
    const surface: *const frame_surface.FrameSurface = options.surface orelse blk: {
        owned_surface = try makeSurface(std.testing.allocator, options.surface_shadow orelse authoritative.*, plan);
        break :blk &owned_surface.?;
    };
    var metrics: Metrics = .{};

    return flushFrame(.{
        .previous = authoritative,
        .surface = surface,
        .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(
            surface.plan,
            .{ .include_transcript = options.include_transcript },
        ),
        .synchronized_update = options.synchronized_update orelse true,
        .history_reset_uses_ris = options.history_reset_uses_ris,
        .scroll_plan = frame_scroll_plan.merge(
            plan.layout.rows,
            1,
            0,
            options.scroll_rows,
        ),
        .document_append = options.document_append,
        .terminal_transition = options.terminal_transition,
        .prepared_movement = options.prepared_movement,
        .sink = sink.frameSink(),
        .metrics = &metrics,
    });
}

const PendingWrapAppendCase = struct {
    cols: u16 = 8,
    old: []const u8,
    suffix: []const u8,
    history: []const u8,
    scroll: u16 = 5,
};

const pending_wrap_hyperlink_open = "\x1b]8;id=margin;https://example.com\x1b\\";
const pending_wrap_append_cases = [_]PendingWrapAppendCase{
    .{ .old = "123456", .suffix = "X", .history = "123456X", .scroll = 4 },
    .{ .old = "1234567", .suffix = "X", .history = "1234567X", .scroll = 4 },
    .{ .old = "12345678", .suffix = "X", .history = "12345678\nX" },
    .{ .old = "12345678", .suffix = "\nX", .history = "12345678\nX" },
    .{ .old = "12345678", .suffix = "\r\nX", .history = "12345678\nX" },
    .{ .old = "12345678", .suffix = "\rX", .history = "X2345678", .scroll = 4 },
    .{ .old = "12345678", .suffix = "\n\nX", .history = "12345678\n\nX", .scroll = 6 },
    .{ .old = "12345678", .suffix = "\x1b[32mX", .history = "12345678\nX" },
    .{ .old = "12345678", .suffix = pending_wrap_hyperlink_open ++ "X", .history = "12345678\nX" },
    .{ .old = "\x1b[31m" ++ pending_wrap_hyperlink_open ++ "12345678", .suffix = "X", .history = "12345678\nX" },
    .{ .old = "1234567e\u{301}", .suffix = "X", .history = "1234567e\u{301}\nX" },
    .{ .old = "12345678", .suffix = "\u{301}X", .history = "12345678\u{301}\nX" },
    .{ .old = "123456界", .suffix = "X", .history = "123456界\nX" },
    .{ .old = "12345678", .suffix = "界", .history = "12345678\n界" },
    .{ .old = "", .suffix = "X", .history = "X", .scroll = 4 },
    .{ .cols = 1, .old = "8", .suffix = "X", .history = "8\nX" },
};

/// A seeded terminal whose cursor sits after `case.old`, plus the prepared
/// movement that appends `case.suffix` and three more rows.
const PendingWrapAppendFixture = struct {
    case: PendingWrapAppendCase,
    seed: []u8,
    expected_history: []u8,
    original: vt_emulator.Grid,
    prepared: @import("../transcript/painter.zig").PreparedResumeDocumentAppend,
    append: frame_scroll_plan.FrameDocumentAppend,
    movement: PreparedTerminalMovement,

    fn init(alloc: Allocator, case: PendingWrapAppendCase) !PendingWrapAppendFixture {
        const painter = @import("../transcript/painter.zig");
        const seed = try std.mem.concat(alloc, u8, &.{ "A\r\nB\r\nC\r\n", case.old, "\x1b]8;;\x1b\\\x1b[0m" });
        errdefer alloc.free(seed);
        const prefix = try std.mem.concat(alloc, u8, &.{ "A\nB\nC\n", case.old });
        defer alloc.free(prefix);
        const raw = try std.mem.concat(alloc, u8, &.{ prefix, case.suffix, "\nY\nZ\nW\n" });
        defer alloc.free(raw);
        const expected_history = try std.mem.concat(alloc, u8, &.{ "A\nB\nC\n", case.history, "\n" });
        errdefer alloc.free(expected_history);
        var original = try vt_emulator.Grid.init(alloc, case.cols, 4);
        errdefer original.deinit();
        try original.feed(seed);
        var prepared = try painter.prepareTranscriptDocumentAppend(alloc, raw, case.cols, prefix.len, raw.len, true);
        errdefer prepared.deinit(alloc);
        const append: frame_scroll_plan.FrameDocumentAppend = .{
            .bytes = prepared.bytes,
            .start_row = 4,
            .start_col = original.cursor_col,
            .start_pending_wrap = prepared.start_pending_wrap,
        };
        const movement = try prepareTerminalMovement(alloc, &original, append, case.scroll, case.cols, 4);
        return .{
            .case = case,
            .seed = seed,
            .expected_history = expected_history,
            .original = original,
            .prepared = prepared,
            .append = append,
            .movement = movement,
        };
    }

    fn deinit(self: *PendingWrapAppendFixture, alloc: Allocator) void {
        self.movement.deinit(alloc);
        self.prepared.deinit(alloc);
        self.original.deinit();
        alloc.free(self.expected_history);
        alloc.free(self.seed);
    }

    /// Flushes the append frame from a fresh clone of the seeded shadow.
    fn flush(self: *const PendingWrapAppendFixture, alloc: Allocator, sink: *TestSink) !FrameCommitResult {
        var previous = try cloneAuthoritativeShadow(alloc, &self.original, self.case.cols, 4);
        defer previous.deinit();
        var plan = testPlan();
        plan.layout.cols = self.case.cols;
        return flush_test_frame(&previous, sink, .{
            .plan = plan,
            .surface_shadow = self.movement.post_movement,
            .document_append = self.append,
            .scroll_rows = self.case.scroll,
            .prepared_movement = &self.movement,
        });
    }

    fn expectPhysicalHistory(self: *const PendingWrapAppendFixture, wire: []const u8) !void {
        var physical = try @import("../resize_tests.zig").PhysicalHistoryProbe.init(self.case.cols, 4);
        defer physical.deinit();
        try physical.feed(self.seed);
        try physical.feed(wire);
        try std.testing.expectEqualStrings(self.expected_history, physical.history.items);
    }

    fn expectPhysicalHistoryPrefix(self: *const PendingWrapAppendFixture, wire: []const u8) !void {
        var physical = try @import("../resize_tests.zig").PhysicalHistoryProbe.init(self.case.cols, 4);
        defer physical.deinit();
        try physical.feed(self.seed);
        try physical.feed(wire);
        try std.testing.expect(std.mem.startsWith(u8, self.expected_history, physical.history.items));
        try std.testing.expect(!physical.grid.sync_active);
    }
};

test "append pending wrap sink boundary controls publish exact history" {
    const alloc = std.testing.allocator;
    for (pending_wrap_append_cases) |case| {
        var fixture = try PendingWrapAppendFixture.init(alloc, case);
        defer fixture.deinit(alloc);
        // A one-column layout has no frame plan; check the movement bytes alone.
        if (case.cols == 1) {
            try fixture.expectPhysicalHistory(fixture.movement.bytes);
            continue;
        }
        var sink = TestSink{};
        defer sink.deinit(alloc);
        const result = try fixture.flush(alloc, &sink);
        try std.testing.expect(result.is_committed());
        try fixture.expectPhysicalHistory(sink.bytes.items);
    }
}

test "append pending wrap sink boundary controls and accepted prefixes" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const prefix_len = "\x1b[?2026h\x1b[?25l".len;
    for (pending_wrap_append_cases) |case| {
        if (case.cols == 1) continue;
        var fixture = try PendingWrapAppendFixture.init(alloc, case);
        defer fixture.deinit(alloc);

        // Every cut in the append segment is terminal, not a retryable suffix.
        // After the segment, the receipt must prevent a second publication.
        const range = fixture.movement.documentAppendWireRange(prefix_len);
        for (range.start + 1..range.end + 1) |cut| {
            var partial_sink = TestSink{ .fail_after_prefix = cut };
            defer partial_sink.deinit(alloc);
            const partial = fixture.flush(alloc, &partial_sink);
            if (cut < range.end) {
                try std.testing.expectError(error.DocumentAppendInterrupted, partial);
            } else {
                const receipt = try partial;
                try std.testing.expect(receipt.document_append_committed);
                try std.testing.expectEqual(case.scroll, receipt.terminal_scroll_rows_applied());
            }
            try fixture.expectPhysicalHistoryPrefix(partial_sink.bytes.items);
        }
    }
}

test "append pending wrap committed receipt prevents duplicate publication on retry" {
    const alloc = std.testing.allocator;
    const painter = @import("../transcript/painter.zig");
    const seed = "A\r\nB\r\nC\r\n12345678";
    const raw = "A\nB\nC\n12345678X\nY\nZ\nW\n";
    var previous = try vt_emulator.Grid.init(alloc, 8, 4);
    defer previous.deinit();
    try previous.feed(seed);
    var prepared = try painter.prepareTranscriptDocumentAppend(alloc, raw, 8, 14, raw.len, true);
    defer prepared.deinit(alloc);
    const append: frame_scroll_plan.FrameDocumentAppend = .{ .bytes = prepared.bytes, .start_row = 4, .start_col = 8, .start_pending_wrap = prepared.start_pending_wrap };
    var movement = try prepareTerminalMovement(alloc, &previous, append, 5, 8, 4);
    defer movement.deinit(alloc);
    var sink = TestSink{ .fail_after_prefix = "\x1b[?2026h\x1b[?25l".len + movement.document_append_end };
    defer sink.deinit(alloc);
    const receipt = try flush_test_frame(&previous, &sink, .{ .surface_shadow = movement.post_movement, .document_append = append, .scroll_rows = 5, .prepared_movement = &movement });
    try std.testing.expect(receipt.document_append_committed);
    try std.testing.expect(!receipt.is_committed());
    const retry = try flush_test_frame(&previous, &sink, .{ .surface_shadow = movement.post_movement });
    try std.testing.expect(retry.is_committed());
    var physical = try @import("../resize_tests.zig").PhysicalHistoryProbe.init(8, 4);
    defer physical.deinit();
    try physical.feed(seed);
    try physical.feed(sink.bytes.items);
    try std.testing.expectEqualStrings("A\nB\nC\n12345678\nX\n", physical.history.items);
}

const restore_transition: FrameTerminalTransition = .{
    .restore_normal_screen = .{ .mouse_tracking_active = true },
};

fn seedAlternateScreen(grid: *vt_emulator.Grid) !void {
    try grid.feed("normal\x1b[?1049halternate");
}

fn prepareNormalScreenRestore(grid: *const vt_emulator.Grid) !PreparedTerminalMovement {
    return prepareTerminalMovementForFrame(std.testing.allocator, grid, .{}, 0, 0, 8, 4, 0, restore_transition, .none, &.{});
}

test "normal-screen restore and inline repaint commit in one sink write" {
    for ([_]bool{ false, true }) |synchronized_update| {
        var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer previous.deinit();
        try seedAlternateScreen(&previous);
        var movement = try prepareNormalScreenRestore(&previous);
        defer movement.deinit(std.testing.allocator);
        var sink = TestSink{};
        defer sink.deinit(std.testing.allocator);

        const result = try flush_test_frame(&previous, &sink, .{
            .surface_shadow = movement.post_movement,
            .terminal_transition = restore_transition,
            .prepared_movement = &movement,
            .synchronized_update = synchronized_update,
        });

        try std.testing.expect(result.is_committed());
        try std.testing.expectEqual(@as(usize, 1), sink.write_calls);
        const restore_start = std.mem.find(
            u8,
            sink.bytes.items,
            ui_terminal.alternateScreenFrameRestoreSequence(true),
        ) orelse return error.TestExpectedNormalScreenRestore;
        if (synchronized_update) {
            const sync_start = std.mem.find(u8, sink.bytes.items, "\x1b[?2026h") orelse
                return error.TestExpectedSyncStart;
            const sync_end = std.mem.find(u8, sink.bytes.items, "\x1b[?2026l") orelse
                return error.TestExpectedSyncEnd;
            try std.testing.expect(sync_start < restore_start);
            try std.testing.expect(restore_start < sync_end);
        } else {
            try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[?2026h") == null);
            try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[?2026l") == null);
        }

        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(std.testing.allocator);
        try previous.rowTextTrimmed(1, &row);
        try std.testing.expectEqualStrings("normal", row.items);
    }
}

test "normal-screen restore partial write retries to the committed frame" {
    const alloc = std.testing.allocator;
    var uninterrupted = try vt_emulator.Grid.init(alloc, 8, 4);
    defer uninterrupted.deinit();
    try seedAlternateScreen(&uninterrupted);
    var uninterrupted_movement = try prepareNormalScreenRestore(&uninterrupted);
    defer uninterrupted_movement.deinit(alloc);
    var uninterrupted_sink = TestSink{};
    defer uninterrupted_sink.deinit(alloc);
    const uninterrupted_result = try flush_test_frame(&uninterrupted, &uninterrupted_sink, .{
        .surface_shadow = uninterrupted_movement.post_movement,
        .terminal_transition = restore_transition,
        .prepared_movement = &uninterrupted_movement,
    });
    try std.testing.expect(uninterrupted_result.is_committed());

    var authoritative = try vt_emulator.Grid.init(alloc, 8, 4);
    defer authoritative.deinit();
    try seedAlternateScreen(&authoritative);
    var physical = try authoritative.clone(alloc);
    defer physical.deinit();
    try physical.copySavedNormalScreenFrom(authoritative);

    var movement = try prepareNormalScreenRestore(&authoritative);
    defer movement.deinit(alloc);
    const cut = "\x1b[?2026h".len + "\x1b[?25l".len +
        ui_terminal.alternateScreenFrameRestoreSequence(true).len + 3;
    var failing_sink = TestSink{ .fail_after_prefix = cut };
    defer failing_sink.deinit(alloc);
    const failed = try flush_test_frame(&authoritative, &failing_sink, .{
        .surface_shadow = movement.post_movement,
        .terminal_transition = restore_transition,
        .prepared_movement = &movement,
    });
    try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, failed.shadow_state);
    try physical.feed(failing_sink.bytes.items);

    var retry_plan = testPlan();
    try retry_plan.invalidation.append(failed.retry_invalidation().?);
    retry_plan.footer_clean_allowed = false;
    var retry_movement = try prepareNormalScreenRestore(&authoritative);
    defer retry_movement.deinit(alloc);
    var retry_sink = TestSink{};
    defer retry_sink.deinit(alloc);
    const retry = try flush_test_frame(&authoritative, &retry_sink, .{
        .plan = retry_plan,
        .surface_shadow = retry_movement.post_movement,
        .terminal_transition = restore_transition,
        .prepared_movement = &retry_movement,
    });
    try std.testing.expect(retry.is_committed());
    try physical.feed(retry_sink.bytes.items);
    try expect_grid_and_cursor_equal(uninterrupted, authoritative);
    try expect_grid_and_cursor_equal(uninterrupted, physical);
}

test "normal-screen reset replay recovers interrupted controls and accepted document bytes" {
    const alloc = std.testing.allocator;
    const document_append: frame_scroll_plan.FrameDocumentAppend = .{
        .bytes = "one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix\r\n",
        .start_row = 1,
        .start_col = 1,
        .reset_replay = true,
    };
    const reset_sequence = "\x1b[0m\x1b[2J\x1b[3J\x1b[H";
    var seed = try vt_emulator.Grid.init(alloc, 8, 4);
    defer seed.deinit();
    seed.autowrap = false;
    try seed.feed("normal\x1b[?1049happroval");

    for ([_]FrameReset{ .clear, .ris }) |reset| {
        var plan = testPlan();
        plan.reset_terminal = true;
        var uninterrupted = try cloneAuthoritativeShadow(alloc, &seed, 8, 4);
        defer uninterrupted.deinit();
        var movement = try prepareTerminalMovementForFrame(alloc, &uninterrupted, document_append, 0, 0, 8, 4, 0, restore_transition, reset, &.{});
        defer movement.deinit(alloc);
        var sink = TestSink{};
        defer sink.deinit(alloc);
        const complete = try flush_test_frame(&uninterrupted, &sink, .{
            .plan = plan,
            .surface_shadow = movement.post_movement,
            .document_append = document_append,
            .terminal_transition = restore_transition,
            .prepared_movement = &movement,
            .history_reset_uses_ris = reset == .ris,
        });
        try std.testing.expect(complete.is_committed());
        const restore = std.mem.find(u8, sink.bytes.items, ui_terminal.alternate_screen_leave_sequence).?;
        const clear = std.mem.find(u8, sink.bytes.items, reset_sequence).?;
        const document = std.mem.find(u8, sink.bytes.items, document_append.bytes).?;
        const content_end = document + document_append.bytes.len;
        try std.testing.expect(std.mem.startsWith(u8, sink.bytes.items[content_end..], "\x1b[?7l"));
        const append_end = content_end + "\x1b[?7l".len;
        try std.testing.expect(restore < clear and clear < document);
        if (reset == .ris) {
            const ris = std.mem.find(u8, sink.bytes.items, "\x1bc").?;
            const sync = std.mem.find(u8, sink.bytes.items, "\x1b[?2026h").?;
            try std.testing.expect(restore < ris and ris < sync and sync < clear);
        }
        try std.testing.expect(!uninterrupted.autowrap);
        try std.testing.expectEqual(
            @as(usize, 1),
            std.mem.count(u8, sink.bytes.items, ui_terminal.alternate_screen_leave_sequence),
        );
        const sync_begin = std.mem.find(u8, sink.bytes.items, "\x1b[?2026h").?;
        try std.testing.expect(std.mem.startsWith(u8, sink.bytes.items[sync_begin..], "\x1b[?2026h\x1b[?25l"));
        try std.testing.expect(sync_begin < clear);

        const ris = std.mem.find(u8, sink.bytes.items, "\x1bc");
        const cuts = [_]?usize{
            restore,
            restore + ui_terminal.alternate_screen_leave_sequence.len - 1,
            clear + reset_sequence.len - 1,
            document + 3,
            append_end,
            if (ris) |offset| offset + 1 else null,
            if (ris) |offset| offset + 2 else null,
        };
        for (cuts) |maybe_cut| {
            const cut = maybe_cut orelse continue;
            var authoritative = try cloneAuthoritativeShadow(alloc, &seed, 8, 4);
            defer authoritative.deinit();
            var physical = try cloneAuthoritativeShadow(alloc, &seed, 8, 4);
            defer physical.deinit();
            var failing_sink = TestSink{ .fail_after_prefix = cut };
            defer failing_sink.deinit(alloc);
            const failure = flush_test_frame(&authoritative, &failing_sink, .{
                .plan = plan,
                .surface_shadow = movement.post_movement,
                .document_append = document_append,
                .terminal_transition = restore_transition,
                .prepared_movement = &movement,
                .history_reset_uses_ris = reset == .ris,
            });
            if (cut == document + 3) {
                try std.testing.expectError(error.DocumentAppendInterrupted, failure);
                try physical.feed(failing_sink.bytes.items);
                try std.testing.expect(!physical.sync_active and physical.cursor_visible);
                try std.testing.expectEqual(seed.autowrap, physical.autowrap);
                continue;
            }
            const failed = try failure;
            try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, failed.state());
            try std.testing.expectEqual(failing_sink.bytes.items.len, failed.bytes_written);
            try std.testing.expectEqual(cut >= append_end, failed.document_append_applied());
            try std.testing.expect(failed.terminal_scroll_rows_applied() <= complete.terminal_scroll_rows_applied());
            try physical.feed(failing_sink.bytes.items);

            var retry_plan = plan;
            try retry_plan.invalidation.append(failed.retry_invalidation().?);
            retry_plan.footer_clean_allowed = false;
            var retry_movement = try prepareTerminalMovementForFrame(alloc, &authoritative, document_append, 0, 0, 8, 4, 0, restore_transition, reset, &.{});
            defer retry_movement.deinit(alloc);
            var retry_sink = TestSink{};
            defer retry_sink.deinit(alloc);
            const retried = try flush_test_frame(&authoritative, &retry_sink, .{
                .plan = retry_plan,
                .surface_shadow = retry_movement.post_movement,
                .document_append = document_append,
                .terminal_transition = restore_transition,
                .prepared_movement = &retry_movement,
                .history_reset_uses_ris = reset == .ris,
            });
            try std.testing.expect(retried.is_committed());
            try physical.feed(retry_sink.bytes.items);
            try expect_grid_and_cursor_equal(uninterrupted, authoritative);
            try expect_grid_and_cursor_equal(uninterrupted, physical);
            try std.testing.expectEqual(uninterrupted.autowrap, physical.autowrap);
            try std.testing.expectEqual(uninterrupted.autowrap, authoritative.autowrap);
        }
    }
}

fn expect_grid_and_cursor_equal(expected: vt_emulator.Grid, actual: vt_emulator.Grid) !void {
    try std.testing.expectEqual(expected.cols, actual.cols);
    try std.testing.expectEqual(expected.rows, actual.rows);
    try std.testing.expectEqual(expected.cursor_row, actual.cursor_row);
    try std.testing.expectEqual(expected.cursor_col, actual.cursor_col);
    try std.testing.expectEqual(expected.cursor_visible, actual.cursor_visible);
    try std.testing.expectEqual(expected.autowrap, actual.autowrap);
    try std.testing.expectEqual(expected.pending_wrap, actual.pending_wrap);
    try std.testing.expectEqual(expected.sync_active, actual.sync_active);
    try std.testing.expect(expected.current_style.eql(actual.current_style));

    var row: u16 = 1;
    while (row <= expected.rows) : (row += 1) {
        var col: u16 = 1;
        while (col <= expected.cols) : (col += 1) {
            const expected_cell = expected.cellAt(row, col).?;
            const actual_cell = actual.cellAt(row, col).?;
            try std.testing.expect(frame_cell_match.gridCellsEqual(
                expected,
                expected_cell,
                actual,
                actual_cell,
            ));
        }
    }
}

const RecoveryScenario = enum {
    resize,
    external_clear,
    reset,
};

fn recovery_scenario_plan(scenario: RecoveryScenario) !paint_plan.PaintPlan {
    var plan = testPlan();
    switch (scenario) {
        .resize => {
            plan.layout.rows = 5;
            plan.layout.content_bottom = 3;
            plan.layout.divider_top_row = 4;
            plan.layout.input_row = 4;
            plan.layout.divider_bottom_row = 4;
            plan.layout.hint_row = 5;
            plan.viewport.bottom_row = 3;
            plan.viewport.last_visible_row = 3;
            plan.transcript_band.bottom = 3;
            plan.footer.top = 4;
            plan.footer.top_divider = 4;
            plan.footer.banner = 4;
            plan.footer.input_base = 4;
            plan.footer.picker_divider = 4;
            plan.footer.picker_start = 5;
            plan.footer.bottom_divider = 4;
            plan.footer.hint = 5;
            plan.footer_band = .{ .top = 4, .bottom = 5, .owner = .footer };
            plan.cursor_target = .{ .row = 4, .col = 2, .visible = true };
        },
        .external_clear => {
            try plan.invalidation.append(.{
                .reason = .external_clear,
                .top = 2,
                .bottom = 4,
            });
            plan.footer_clean_allowed = false;
        },
        .reset => plan.reset_terminal = true,
    }
    try plan.validate();
    return plan;
}

fn prepare_physical_grid_for_scenario(grid: *vt_emulator.Grid, scenario: RecoveryScenario) !void {
    try grid.feed("\x1b[1;1Hold\x1b[2;1Hstate");
    switch (scenario) {
        .resize => try grid.resize(8, 5),
        .external_clear => try grid.feed("\x1b[2;1H\x1b[2K\x1b[3;1H\x1b[2K\x1b[4;1H\x1b[2K"),
        .reset => {},
    }
}

fn makeCombiningSurface(alloc: Allocator, previous: vt_emulator.Grid, plan: paint_plan.PaintPlan) !frame_surface.FrameSurface {
    var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, previous);
    errdefer surface.deinit();
    _ = try surface.writeAnsiBand(2, 1, "e\u{0301}", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(3, 1, ">", .footer, .same_owner);
    surface.cursor_target = .{ .row = 3, .col = 2, .visible = true };
    return surface;
}

test "flushFrame brackets the repaint with cursor hide, final cursor position, and visibility restore" {
    const cases = [_]struct { synchronized_update: bool, cursor: paint_plan.FrameCursorTarget }{
        .{ .synchronized_update = false, .cursor = .{ .row = 3, .col = 2, .visible = true } },
        .{ .synchronized_update = true, .cursor = .{ .row = 3, .col = 2, .visible = true } },
        .{ .synchronized_update = true, .cursor = .{ .row = 4, .col = 8, .visible = false } },
    };
    for (cases) |case| {
        var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer previous.deinit();
        var plan = testPlan();
        plan.cursor_target = case.cursor;
        var surface = try makeSurface(std.testing.allocator, previous, plan);
        defer surface.deinit();
        surface.cursor_target = case.cursor;
        var sink = TestSink{};
        defer sink.deinit(std.testing.allocator);

        const result = try flush_test_frame(&previous, &sink, .{
            .plan = plan,
            .surface = &surface,
            .synchronized_update = case.synchronized_update,
        });

        const bytes = sink.bytes.items;
        try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
        try std.testing.expectEqual(case.cursor.row, previous.cursor_row);
        try std.testing.expectEqual(case.cursor.col, previous.cursor_col);
        try std.testing.expectEqual(case.cursor.visible, previous.cursor_visible);
        try std.testing.expectEqual(@as(usize, 1), sink.write_calls);
        try std.testing.expectEqual(@as(u21, 'h'), previous.cellAt(2, 1).?.codepoint);
        try std.testing.expect(std.mem.find(u8, bytes, "\x1b[3J") == null);
        try std.testing.expect(std.mem.startsWith(
            u8,
            bytes,
            if (case.synchronized_update) "\x1b[?2026h\x1b[?25l" else "\x1b[?25l",
        ));

        var cursor_buf: [32]u8 = undefined;
        const cursor_sequence = try ui_terminal.moveCursorSequence(&cursor_buf, case.cursor.row, case.cursor.col);
        const final_cursor = std.mem.findLast(u8, bytes, cursor_sequence) orelse return error.TestExpectedFinalCursor;
        const sync_end = std.mem.find(u8, bytes, "\x1b[?2026l");
        try std.testing.expectEqual(case.synchronized_update, sync_end != null);
        if (case.cursor.visible) {
            const cursor_show = std.mem.findLast(u8, bytes, "\x1b[?25h") orelse return error.TestExpectedCursorShow;
            try std.testing.expect(final_cursor < cursor_show);
            if (sync_end) |end| try std.testing.expect(end < cursor_show);
            try std.testing.expect(std.mem.endsWith(u8, bytes, "\x1b[?25h"));
        } else {
            try std.testing.expect(std.mem.find(u8, bytes, "\x1b[?25h") == null);
            try std.testing.expect(std.mem.endsWith(u8, bytes, "\x1b[?2026l"));
        }
    }
}

test "flushFrame skips unchanged frames, including combining suffixes, without toggling cursor visibility" {
    inline for (.{ makeSurface, makeCombiningSurface }) |make| {
        var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer previous.deinit();

        var first_surface = try make(std.testing.allocator, previous, testPlan());
        defer first_surface.deinit();
        var first_sink = TestSink{};
        defer first_sink.deinit(std.testing.allocator);
        _ = try flush_test_frame(&previous, &first_sink, .{ .surface = &first_surface });

        var no_op_surface = try make(std.testing.allocator, previous, testPlan());
        defer no_op_surface.deinit();
        var no_op_sink = TestSink{};
        defer no_op_sink.deinit(std.testing.allocator);
        const result = try flush_test_frame(&previous, &no_op_sink, .{ .surface = &no_op_surface });

        try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
        try std.testing.expectEqual(@as(usize, 0), result.bytes_written);
        try std.testing.expectEqual(@as(usize, 0), result.changed_cells);
        try std.testing.expectEqual(@as(usize, 0), no_op_sink.write_calls);
        try std.testing.expectEqual(@as(usize, 0), no_op_sink.bytes.items.len);
        try std.testing.expectEqual(@as(u16, 3), previous.cursor_row);
        try std.testing.expectEqual(@as(u16, 2), previous.cursor_col);
        try std.testing.expect(previous.cursor_visible);
    }
}

test "flushFrame full repaints an externally cleared band and preserves combining suffix bytes" {
    inline for (.{ .{ makeSurface, "hi" }, .{ makeCombiningSurface, "e\u{0301}" } }) |case| {
        var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer previous.deinit();
        var plan = testPlan();
        try plan.invalidation.append(.{ .reason = .external_clear, .top = 2, .bottom = 2 });
        plan.footer_clean_allowed = false;
        var surface = try case[0](std.testing.allocator, previous, plan);
        defer surface.deinit();
        var sink = TestSink{};
        defer sink.deinit(std.testing.allocator);

        const result = try flush_test_frame(&previous, &sink, .{
            .plan = plan,
            .surface = &surface,
            .synchronized_update = false,
        });

        try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
        try std.testing.expect(result.full_repaint);
        try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[2;1H\x1b[2K") != null);
        try std.testing.expect(std.mem.find(u8, sink.bytes.items, case[1]) != null);
        var row_text: std.ArrayList(u8) = .empty;
        defer row_text.deinit(std.testing.allocator);
        try previous.rowTextTrimmed(2, &row_text);
        try std.testing.expectEqualStrings(case[1], row_text.items);
    }
}

test "flushFrame writes nonempty zero-scroll document append even when target already matches" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    previous.cursor_row = 3;
    previous.cursor_col = 1;

    const append = frame_scroll_plan.FrameDocumentAppend{
        .bytes = "\x1b]8;;https://append.example\x1b\\\x1b]8;;\x1b\\",
        .start_row = 3,
        .start_col = 1,
    };
    var movement = try prepareTerminalMovement(std.testing.allocator, &previous, append, 0, 8, 4);
    defer movement.deinit(std.testing.allocator);
    try std.testing.expect(movement.bytes.len > 0);
    try std.testing.expectEqual(@as(u16, 0), movement.scroll_rows.materialized_scroll_rows);

    var plan = testPlan();
    plan.cursor_target = .{ .row = 3, .col = 1, .visible = true };
    var surface = try frame_surface.FrameSurface.initFromShadow(std.testing.allocator, plan, movement.post_movement);
    defer surface.deinit();
    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);

    const result = try flush_test_frame(&previous, &sink, .{
        .plan = plan,
        .surface = &surface,
        .synchronized_update = false,
        .document_append = append,
        .prepared_movement = &movement,
    });

    try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
    try std.testing.expect(result.document_append_committed);
    try std.testing.expect(result.bytes_written > 0);
    try std.testing.expectEqual(@as(usize, 1), sink.write_calls);
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "https://append.example") != null);
    try std.testing.expectEqualStrings("https://append.example", previous.hyperlinkUrl(1).?);
}

test "terminal movement clears only bounded history rows before alignment" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[1;1Hone\x1b[2;1Htwo\x1b[3;1Hthree\x1b[4;1Hfour");

    const append = frame_scroll_plan.FrameDocumentAppend{
        .bytes = "\r\n",
        .start_row = 1,
        .start_col = 1,
        .clear = .{ .rows = 1 },
    };
    var movement = try prepareTerminalMovement(
        std.testing.allocator,
        &previous,
        append,
        1,
        8,
        4,
    );
    defer movement.deinit(std.testing.allocator);

    try std.testing.expect(movement.hasDocumentAppend());
    try std.testing.expectEqual(@as(u16, 1), movement.scroll_rows.alignment_scroll_rows);
    try std.testing.expect(std.mem.find(u8, movement.bytes, "\x1b[0J") == null);
    try std.testing.expect(std.mem.find(u8, movement.bytes, "\x1b[1;1H\x1b[2K") != null);
    try std.testing.expect(std.mem.find(u8, movement.bytes, "\x1b[2;1H\x1b[2K") == null);
}

test "flushFrame orders reset controls inside the synchronized frame and uses RIS only on request" {
    const reset_sequence = "\x1b[0m\x1b[2J\x1b[3J\x1b[H";
    const cases = [_]struct { ris: bool, autowrap: bool }{
        .{ .ris = false, .autowrap = true },
        .{ .ris = true, .autowrap = false },
    };
    for (cases) |case| {
        var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer previous.deinit();
        previous.autowrap = case.autowrap;
        try previous.feed("\x1b[1;1Hshell");
        var plan = testPlan();
        plan.reset_terminal = true;
        var sink = TestSink{};
        defer sink.deinit(std.testing.allocator);

        const result = try flush_test_frame(&previous, &sink, .{ .plan = plan, .history_reset_uses_ris = case.ris });

        const bytes = sink.bytes.items;
        const sync_begin = std.mem.find(u8, bytes, "\x1b[?2026h") orelse return error.TestExpectedSyncBegin;
        const cursor_hide = std.mem.find(u8, bytes, "\x1b[?25l") orelse return error.TestExpectedCursorHide;
        const reset = std.mem.find(u8, bytes, reset_sequence) orelse return error.TestExpectedResetSequence;
        const sync_end = std.mem.find(u8, bytes, "\x1b[?2026l") orelse return error.TestExpectedSyncEnd;
        const cursor_show = std.mem.find(u8, bytes, "\x1b[?25h") orelse return error.TestExpectedCursorShow;
        try std.testing.expect(result.full_repaint);
        try std.testing.expect(sync_begin < cursor_hide);
        try std.testing.expect(cursor_hide < reset);
        try std.testing.expect(sync_end < cursor_show);
        try std.testing.expect(std.mem.endsWith(u8, bytes, "\x1b[?25h"));

        const ris = std.mem.find(u8, bytes, "\x1bc");
        try std.testing.expectEqual(case.ris, ris != null);
        if (ris) |ris_start| {
            const interactive_modes = std.mem.find(
                u8,
                bytes,
                ui_terminal.interactive_mode_enable_sequence,
            ) orelse return error.TestExpectedInteractiveModes;
            try std.testing.expect(ris_start < interactive_modes);
            try std.testing.expect(interactive_modes < sync_begin);
        }
    }
}

test "flushFrame emits terminal scroll inside synchronized frame bytes and reports rows beyond terminal height" {
    for ([_]u16{ 1, 99 }) |scroll_rows| {
        var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer previous.deinit();
        var plan = testPlan();
        try plan.invalidation.append(.{ .reason = .terminal_scroll, .top = 2, .bottom = 4 });
        plan.footer_clean_allowed = false;
        var sink = TestSink{};
        defer sink.deinit(std.testing.allocator);

        const result = try flush_test_frame(&previous, &sink, .{ .plan = plan, .scroll_rows = scroll_rows });

        try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
        try std.testing.expectEqual(scroll_rows, result.terminal_scroll_rows_applied());
        const sync_begin = std.mem.find(u8, sink.bytes.items, "\x1b[?2026h") orelse return error.TestExpectedSyncBegin;
        const hide = std.mem.find(u8, sink.bytes.items, "\x1b[?25l") orelse return error.TestExpectedCursorHide;
        const scroll = std.mem.find(u8, sink.bytes.items, "\x1b[4;1H\n") orelse return error.TestExpectedScroll;
        const clear = std.mem.find(u8, sink.bytes.items, "\x1b[2;1H\x1b[2K") orelse return error.TestExpectedClear;
        const sync_end = std.mem.find(u8, sink.bytes.items, "\x1b[?2026l") orelse return error.TestExpectedSyncEnd;
        try std.testing.expect(sync_begin < hide);
        try std.testing.expect(hide < scroll);
        try std.testing.expect(scroll < clear);
        try std.testing.expect(clear < sync_end);
        try std.testing.expectEqual(@as(usize, 1), sink.write_calls);
    }
}

test "flushFrame attributes movement scroll and keeps repaint tail scroll neutral" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[1;1Ha\x1b[2;1Hb\x1b[3;1Hc\x1b[4;1Hd");

    const append = frame_scroll_plan.FrameDocumentAppend{ .bytes = "x\r\n", .start_row = 4, .start_col = 1 };
    var movement = try prepareTerminalMovement(std.testing.allocator, &previous, append, 2, 8, 4);
    defer movement.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 1), movement.scroll_rows.materialized_scroll_rows);
    try std.testing.expectEqual(@as(u16, 1), movement.scroll_rows.alignment_scroll_rows);

    var plan = testPlan();
    try plan.invalidation.append(.{ .reason = .terminal_scroll, .top = 2, .bottom = 4 });
    plan.footer_clean_allowed = false;
    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    const result = try flush_test_frame(&previous, &sink, .{
        .plan = plan,
        .surface_shadow = movement.post_movement,
        .scroll_rows = 2,
        .document_append = append,
        .prepared_movement = &movement,
    });

    try std.testing.expectEqual(@as(u16, 2), result.terminal_scroll_rows_applied());
    try std.testing.expectEqual(@as(u16, 1), result.scroll_attribution.document_append_scroll_rows);
    try std.testing.expectEqual(@as(u16, 1), result.scroll_attribution.alignment_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), result.scroll_attribution.paint_tail_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), result.scroll_attribution.neutralScrollRows());
    try std.testing.expectEqual(result.terminal_scroll_rows_applied(), result.scroll_attribution.totalScrollRows());
}

test "flushFrame diffs reserved gap clears and owned band growth without a full repaint wipe" {
    const cases = [_]struct {
        seed: []const u8,
        reason: paint_plan.FrameInvalidationReason,
        top: u16,
        bottom: u16,
        compact_footer: bool,
        absent: []const u8,
    }{
        .{ .seed = "\x1b[3;1Hstale", .reason = .reserved_gap_clear, .top = 3, .bottom = 3, .compact_footer = true, .absent = "\x1b[3;1H\x1b[2K" },
        .{ .seed = "\x1b[4;1Hshell", .reason = .owned_band_change, .top = 2, .bottom = 4, .compact_footer = false, .absent = "\x1b[2J" },
    };
    for (cases) |case| {
        var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer previous.deinit();
        try previous.feed(case.seed);

        var plan = testPlan();
        if (case.compact_footer) {
            plan.footer = .{
                .top = 4,
                .top_divider = 4,
                .banner = 4,
                .banner_active = false,
                .input_base = 4,
                .picker_divider = 4,
                .picker_start = 4,
                .bottom_divider = 4,
                .hint = 4,
                .total_rows = 1,
            };
            plan.footer_band = .{ .top = 4, .bottom = 4, .owner = .footer };
        }
        try plan.invalidation.append(.{ .reason = case.reason, .top = case.top, .bottom = case.bottom });
        plan.footer_clean_allowed = false;

        var surface = try frame_surface.FrameSurface.initFromShadow(std.testing.allocator, plan, previous);
        defer surface.deinit();
        _ = try surface.writeAnsiBand(2, 1, "hi", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(4, 1, ">", .footer, .same_owner);
        surface.cursor_target = .{ .row = 4, .col = 2, .visible = true };
        var sink = TestSink{};
        defer sink.deinit(std.testing.allocator);

        const result = try flush_test_frame(&previous, &sink, .{
            .plan = plan,
            .surface = &surface,
            .synchronized_update = false,
        });

        try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
        try std.testing.expect(!result.full_repaint);
        try std.testing.expect(std.mem.find(u8, sink.bytes.items, case.absent) == null);
        try std.testing.expectEqual(@as(u21, ' '), previous.cellAt(3, 1).?.codepoint);
    }
}

test "flushFrame leaves the shadow unfed and requests a bounded retry after rejected or partial sink writes" {
    const cases = [_]struct { sink: TestSink, include_transcript: bool, external_clear: bool, top: u16 }{
        .{ .sink = .{ .fail = true }, .include_transcript = true, .external_clear = false, .top = 2 },
        .{ .sink = .{ .fail_after_prefix = 4 }, .include_transcript = true, .external_clear = false, .top = 2 },
        // The retry range follows the repaint window, not the whole plan.
        .{ .sink = .{ .fail = true }, .include_transcript = false, .external_clear = true, .top = 3 },
    };
    for (cases) |case| {
        var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer previous.deinit();
        var plan = testPlan();
        if (case.external_clear) {
            try plan.invalidation.append(.{ .reason = .external_clear, .top = 3, .bottom = 4 });
            plan.footer_clean_allowed = false;
        }
        var sink = case.sink;
        defer sink.deinit(std.testing.allocator);

        const result = try flush_test_frame(&previous, &sink, .{
            .plan = plan,
            .synchronized_update = false,
            .include_transcript = case.include_transcript,
        });

        try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, result.shadow_state);
        try std.testing.expect(!result.is_committed());
        try std.testing.expect(result.retry_invalidation() != null);
        try std.testing.expectEqual(@as(u8, 1), result.next_invalidation.len);
        const range = result.next_invalidation.ranges()[0];
        try std.testing.expectEqual(paint_plan.FrameInvalidationReason.partial_write, range.reason);
        try std.testing.expectEqual(case.top, range.top);
        try std.testing.expectEqual(@as(u16, 4), range.bottom);
        try std.testing.expectEqual(@as(u21, ' '), previous.cellAt(2, 1).?.codepoint);
        const accepted = case.sink.fail_after_prefix orelse 0;
        try std.testing.expectEqualStrings(recoveryBytes(false, true), sink.bytes.items[accepted..]);
    }
}

test "flushFrame retries sink cuts and shadow feed failures to the uninterrupted grid and cursor" {
    var uninterrupted = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer uninterrupted.deinit();
    var uninterrupted_sink = TestSink{};
    defer uninterrupted_sink.deinit(std.testing.allocator);
    const uninterrupted_result = try flush_test_frame(&uninterrupted, &uninterrupted_sink, .{});
    try std.testing.expect(uninterrupted_result.is_committed());

    const sync_enable_end = "\x1b[?2026h".len;
    const cursor_hide_end = sync_enable_end + "\x1b[?25l".len;
    const paint_cut = (std.mem.find(u8, uninterrupted_sink.bytes.items, "hi") orelse return error.TestUnexpectedResult) + 1;
    const sync_disable_start = std.mem.find(u8, uninterrupted_sink.bytes.items, "\x1b[?2026l") orelse return error.TestUnexpectedResult;
    // A null cut accepts the whole write and fails the shadow feed instead.
    const cuts = [_]?usize{
        2,
        sync_enable_end,
        cursor_hide_end,
        paint_cut,
        sync_disable_start + 2,
        sync_disable_start + "\x1b[?2026l".len,
        null,
    };

    for (cuts) |maybe_cut| {
        var authoritative = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer authoritative.deinit();
        var physical = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer physical.deinit();
        var failing_sink = TestSink{ .fail_after_prefix = maybe_cut };
        defer failing_sink.deinit(std.testing.allocator);
        shadow_test_fault = if (maybe_cut == null) .normal_clone_feed else .none;
        defer shadow_test_fault = .none;

        const failed = try flush_test_frame(&authoritative, &failing_sink, .{});
        try std.testing.expect(!failed.is_committed());
        try std.testing.expect(failed.retry_invalidation() != null);
        if (maybe_cut == null) {
            try std.testing.expectEqual(ShadowCommitState.shadow_feed_failed, failed.state());
        } else {
            try std.testing.expect(std.mem.endsWith(u8, failing_sink.bytes.items, recoveryBytes(true, true)));
        }
        try physical.feed(failing_sink.bytes.items);
        try std.testing.expect(!physical.sync_active);
        try std.testing.expect(physical.cursor_visible);
        try std.testing.expect(physical.current_style.eql(.{}));

        var retry_plan = testPlan();
        try retry_plan.invalidation.append(failed.retry_invalidation().?);
        retry_plan.footer_clean_allowed = false;
        var retry_sink = TestSink{};
        defer retry_sink.deinit(std.testing.allocator);
        const retry = try flush_test_frame(&authoritative, &retry_sink, .{ .plan = retry_plan });
        try std.testing.expect(retry.is_committed());
        try physical.feed(retry_sink.bytes.items);
        try expect_grid_and_cursor_equal(uninterrupted, authoritative);
        try expect_grid_and_cursor_equal(uninterrupted, physical);
    }
}

fn flushWithMovement(authoritative: *vt_emulator.Grid, sink: *TestSink, plan: paint_plan.PaintPlan) !FrameCommitResult {
    const reset = FrameReset.fromPlan(plan.reset_terminal, false);
    var movement = try prepareTerminalMovementForFrame(std.testing.allocator, authoritative, .{}, 0, 0, plan.layout.cols, plan.layout.rows, 0, .none, reset, &.{});
    defer movement.deinit(std.testing.allocator);
    return flush_test_frame(authoritative, sink, .{
        .plan = plan,
        .surface_shadow = movement.post_movement,
        .prepared_movement = &movement,
    });
}

test "flushFrame retries resize external clear and reset to uninterrupted state" {
    inline for (std.meta.tags(RecoveryScenario)) |scenario| {
        const plan = try recovery_scenario_plan(scenario);

        var uninterrupted = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer uninterrupted.deinit();
        try uninterrupted.feed("\x1b[1;1Hold\x1b[2;1Hstate");
        var uninterrupted_physical = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer uninterrupted_physical.deinit();
        try prepare_physical_grid_for_scenario(&uninterrupted_physical, scenario);
        var uninterrupted_sink = TestSink{};
        defer uninterrupted_sink.deinit(std.testing.allocator);
        const uninterrupted_result = try flushWithMovement(&uninterrupted, &uninterrupted_sink, plan);
        try std.testing.expect(uninterrupted_result.is_committed());
        try uninterrupted_physical.feed(uninterrupted_sink.bytes.items);
        try expect_grid_and_cursor_equal(uninterrupted, uninterrupted_physical);

        var authoritative = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer authoritative.deinit();
        try authoritative.feed("\x1b[1;1Hold\x1b[2;1Hstate");
        var physical = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer physical.deinit();
        try prepare_physical_grid_for_scenario(&physical, scenario);
        var failing_sink = TestSink{ .fail_after_prefix = 3 };
        defer failing_sink.deinit(std.testing.allocator);
        const failed = try flushWithMovement(&authoritative, &failing_sink, plan);
        try std.testing.expect(!failed.is_committed());
        try physical.feed(failing_sink.bytes.items);

        var retry_plan = plan;
        try retry_plan.invalidation.append(failed.retry_invalidation().?);
        retry_plan.footer_clean_allowed = false;
        var retry_sink = TestSink{};
        defer retry_sink.deinit(std.testing.allocator);
        const retry = try flushWithMovement(&authoritative, &retry_sink, retry_plan);
        try std.testing.expect(retry.is_committed());
        try physical.feed(retry_sink.bytes.items);
        try expect_grid_and_cursor_equal(uninterrupted, authoritative);
        try expect_grid_and_cursor_equal(uninterrupted, physical);
    }
}

test "recoveryBytes restores steady terminal state from stranded autowrap and interrupted CSI, OSC, and hyperlink state" {
    const alloc = std.testing.allocator;
    var stranded = try vt_emulator.Grid.init(alloc, 8, 4);
    defer stranded.deinit();
    stranded.autowrap = false;
    stranded.defer_sync_updates = false;
    try stranded.feed("\x1b[?7h");
    try std.testing.expect(stranded.autowrap);
    try stranded.feed(recoveryBytes(false, false));
    try std.testing.expect(authoritativeShadowHasSteadyState(stranded, false, true));

    var csi = try vt_emulator.Grid.init(alloc, 8, 4);
    defer csi.deinit();
    csi.defer_sync_updates = false;
    try csi.feed("\x1b[?2026h\x1b[2;");
    try csi.feed(recoveryBytes(true, true));
    try std.testing.expect(authoritativeShadowHasSteadyState(csi, true, true));

    var osc = try vt_emulator.Grid.init(alloc, 8, 4);
    defer osc.deinit();
    osc.defer_sync_updates = false;
    try osc.feed("\x1b]8;;https://bad.example");
    try osc.feed(recoveryBytes(false, true));
    try osc.feed("plain");
    try std.testing.expect(authoritativeShadowHasSteadyState(osc, true, true));
    try std.testing.expectEqual(@as(u32, 0), osc.cellAt(1, 1).?.style.hyperlink_id);

    var linked = try vt_emulator.Grid.init(alloc, 8, 4);
    defer linked.deinit();
    linked.defer_sync_updates = false;
    try linked.feed("\x1b]8;;https://example.com\x1b\\\x1b[31mlinked");
    try linked.feed(recoveryBytes(false, true));
    try linked.feed("\x1b[2;1Hplain");
    const plain = linked.cellAt(2, 1).?;
    try std.testing.expectEqual(@as(u32, 0), plain.style.hyperlink_id);
    try std.testing.expect(plain.style.fg.eql(.default));
}

test "frame scroll attribution rejects repaint tail scroll rows" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    const no_movement: frame_scroll_plan.TerminalMovementRows = .{
        .planned_scroll_rows = 0,
        .materialized_scroll_rows = 0,
        .alignment_scroll_rows = 0,
        .expected_scroll_rows = 0,
    };
    try std.testing.expectError(
        error.InvalidFrameScrollPlan,
        validateFrameScrollAttribution(std.testing.allocator, &previous, 8, 4, "\x1b[4;1H\n", .{}, no_movement, null, false),
    );
}

test "terminal movement splits the planned scroll into materialized append rows and alignment rows" {
    const cases = [_]struct {
        cols: u16,
        append: frame_scroll_plan.FrameDocumentAppend,
        planned: u16,
        materialized: u16,
        alignment: u16,
    }{
        .{
            .cols = 8,
            .append = .{ .bytes = "new1\r\nnew2\r\nnew3\r\n", .start_row = 3, .start_col = 1 },
            .planned = 3,
            .materialized = 2,
            .alignment = 1,
        },
        // Decomposed text wraps by display width: five cells in four columns scroll one row.
        .{
            .cols = 4,
            .append = .{ .bytes = "e\u{0301}e\u{0301}e\u{0301}e\u{0301}e\u{0301}", .start_row = 4, .start_col = 1 },
            .planned = 1,
            .materialized = 1,
            .alignment = 0,
        },
    };
    for (cases) |case| {
        var previous = try vt_emulator.Grid.init(std.testing.allocator, case.cols, 4);
        defer previous.deinit();
        var movement = try prepareTerminalMovement(std.testing.allocator, &previous, case.append, case.planned, case.cols, 4);
        defer movement.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.materialized, movement.scroll_rows.materialized_scroll_rows);
        try std.testing.expectEqual(case.alignment, movement.scroll_rows.alignment_scroll_rows);
        try std.testing.expect(std.mem.find(u8, movement.bytes, case.append.bytes) != null);

        var terminal = try previous.clone(std.testing.allocator);
        defer terminal.deinit();
        var stats: vt_emulator.FeedStats = .{};
        try terminal.feedWithStats(movement.bytes, &stats);
        try std.testing.expectEqual(case.planned, stats.scroll_rows);
    }
}

test "terminal movement rejects bare LF, unplanned rows, and appends outside target geometry" {
    const cases = [_]struct { append: frame_scroll_plan.FrameDocumentAppend, scroll_rows: u16 }{
        .{ .append = .{ .bytes = "bad\n", .start_row = 4, .start_col = 1 }, .scroll_rows = 1 },
        .{ .append = .{ .bytes = "one\r\ntwo\r\n", .start_row = 4, .start_col = 1 }, .scroll_rows = 1 },
        .{ .append = .{ .bytes = "row\r\n", .start_row = 5, .start_col = 1 }, .scroll_rows = 0 },
    };
    for (cases) |case| {
        var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer previous.deinit();
        try std.testing.expectError(
            error.InvalidFrameScrollPlan,
            prepareTerminalMovement(std.testing.allocator, &previous, case.append, case.scroll_rows, 8, 4),
        );
    }
}

test "terminal movement brackets document append with temporary autowrap restoration" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    previous.autowrap = false;

    var movement = try prepareTerminalMovement(
        std.testing.allocator,
        &previous,
        .{ .bytes = "wrapped\r\n", .start_row = 4, .start_col = 1 },
        1,
        8,
        4,
    );
    defer movement.deinit(std.testing.allocator);

    const enable = std.mem.find(u8, movement.bytes, "\x1b[?7h") orelse return error.TestExpectedAutowrapEnable;
    const append = std.mem.find(u8, movement.bytes, "wrapped\r\n") orelse return error.TestExpectedAppendBytes;
    const disable = std.mem.find(u8, movement.bytes, "\x1b[?7l") orelse return error.TestExpectedAutowrapDisable;
    try std.testing.expect(enable < append);
    try std.testing.expect(append < disable);
    try std.testing.expect(!movement.post_movement.autowrap);
}

test "terminal movement keeps text before the append cursor and clears stale cells after it" {
    const cases = [_]struct { seed: []const u8, start_col: u16, kept: []const u8 }{
        .{ .seed = "\x1b[3;1Hprefix--\x1b[4;1Hfooter--", .start_col = 7, .kept = "prefix" },
        .{ .seed = "\x1b[3;1H12345678\x1b[4;1Hfooter--", .start_col = 8, .kept = "12345678" },
    };
    for (cases) |case| {
        var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer previous.deinit();
        try previous.feed(case.seed);

        var movement = try prepareTerminalMovement(
            std.testing.allocator,
            &previous,
            .{ .bytes = "\r\nnext\r\n", .start_row = 3, .start_col = case.start_col },
            1,
            8,
            4,
        );
        defer movement.deinit(std.testing.allocator);

        var row_text: std.ArrayList(u8) = .empty;
        defer row_text.deinit(std.testing.allocator);
        try movement.post_movement.rowTextTrimmed(2, &row_text);
        try std.testing.expectEqualStrings(case.kept, row_text.items);
        row_text.clearRetainingCapacity();
        try movement.post_movement.rowTextTrimmed(3, &row_text);
        try std.testing.expectEqualStrings("next", row_text.items);
    }
}

fn expectGridLacksText(grid: vt_emulator.Grid, needle: []const u8) !void {
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(std.testing.allocator);
    var row_index: u16 = 1;
    while (row_index <= grid.rows) : (row_index += 1) {
        row.clearRetainingCapacity();
        try grid.rowTextTrimmed(row_index, &row);
        try std.testing.expect(std.mem.find(u8, row.items, needle) == null);
    }
}

test "reset replay uses materialized append rows as the complete write expectation" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[3;1HSTALE");
    var plan = testPlan();
    plan.reset_terminal = true;

    const document_append: frame_scroll_plan.FrameDocumentAppend = .{
        .bytes = "replay\r\n",
        .start_row = 4,
        .start_col = 1,
        .reset_replay = true,
    };
    var movement = try prepareTerminalMovement(std.testing.allocator, &previous, document_append, 0, 8, 4);
    defer movement.deinit(std.testing.allocator);
    try expectGridLacksText(movement.post_movement, "STALE");
    try std.testing.expect(movement.scroll_rows.materialized_scroll_rows > 0);
    try std.testing.expectEqual(@as(u16, 0), movement.scroll_rows.alignment_scroll_rows);

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    const result = try flush_test_frame(&previous, &sink, .{
        .plan = plan,
        .document_append = document_append,
        .prepared_movement = &movement,
    });

    try std.testing.expect(result.terminal_scroll_rows_applied() > 0);
    const receipt = result.scroll_commit;
    try std.testing.expectEqual(@as(u16, 0), receipt.planned_terminal_scroll_rows);
    try std.testing.expectEqual(result.terminal_scroll_rows_applied(), receipt.expected_terminal_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), receipt.accepted_terminal_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), receipt.unplanned_terminal_scroll_rows);
    try std.testing.expect(receipt.complete());
    try std.testing.expect(std.mem.find(u8, sink.bytes.items, "\x1b[3J") != null);
}

test "reset replay permits an empty document append" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[3;1HSTALE");

    var movement = try prepareTerminalMovement(std.testing.allocator, &previous, .{ .reset_replay = true }, 0, 8, 4);
    defer movement.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u16, 0), movement.scroll_rows.materialized_scroll_rows);
    try std.testing.expectEqual(@as(u16, 0), movement.scroll_rows.alignment_scroll_rows);
    try expectGridLacksText(movement.post_movement, "STALE");
}

test "prepared movement keeps scrolled-out and visible append links before painted links" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 16, 4);
    defer previous.deinit();
    try previous.feed("\x1b]8;;https://old.example\x1b\\\x1b]8;;\x1b\\");

    const append = frame_scroll_plan.FrameDocumentAppend{
        .bytes = "\x1b]8;;https://a.example\x1b\\a\x1b]8;;\x1b\\\r\n" ++
            "1\r\n2\r\n3\r\n4\r\n" ++
            "\x1b]8;;https://b.example\x1b\\b\x1b]8;;\x1b\\",
        .start_row = 4,
        .start_col = 1,
    };
    var movement = try prepareTerminalMovement(std.testing.allocator, &previous, append, 5, 16, 4);
    defer movement.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 5), movement.scroll_rows.materialized_scroll_rows);
    try std.testing.expectEqualStrings("https://old.example", movement.post_movement.hyperlinkUrl(1).?);
    try std.testing.expectEqualStrings("https://a.example", movement.post_movement.hyperlinkUrl(2).?);
    try std.testing.expectEqualStrings("https://b.example", movement.post_movement.hyperlinkUrl(3).?);

    var plan = testPlan();
    plan.layout.cols = 16;
    var surface = try frame_surface.FrameSurface.initFromShadow(
        std.testing.allocator,
        plan,
        movement.post_movement,
    );
    defer surface.deinit();
    _ = try surface.writeAnsiBand(2, 1, "\x1b]8;;https://b.example\x1b\\B\x1b]8;;\x1b\\", .transcript, .same_owner);
    _ = try surface.writeAnsiBand(3, 1, "\x1b]8;;https://c.example\x1b\\C\x1b]8;;\x1b\\", .footer, .same_owner);
    surface.cursor_target = .{ .row = 3, .col = 2, .visible = true };

    var sink = TestSink{};
    defer sink.deinit(std.testing.allocator);
    const result = try flush_test_frame(&previous, &sink, .{
        .surface = &surface,
        .synchronized_update = false,
        .scroll_rows = 5,
        .document_append = append,
        .prepared_movement = &movement,
    });

    try std.testing.expectEqual(ShadowCommitState.committed, result.shadow_state);
    try std.testing.expectEqual(@as(u16, 5), result.terminal_scroll_rows_applied());
    try std.testing.expect(result.document_append_committed);
    try std.testing.expectEqualStrings("https://old.example", previous.hyperlinkUrl(1).?);
    try std.testing.expectEqualStrings("https://a.example", previous.hyperlinkUrl(2).?);
    try std.testing.expectEqualStrings("https://b.example", previous.hyperlinkUrl(3).?);
    try std.testing.expectEqualStrings("https://c.example", previous.hyperlinkUrl(4).?);
}

test "flushFrame rejects retry after interrupted document append" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    var sink = TestSink{ .fail_after_prefix = 10 };
    defer sink.deinit(std.testing.allocator);

    try std.testing.expectError(
        error.DocumentAppendInterrupted,
        flush_test_frame(&previous, &sink, .{
            .synchronized_update = false,
            .scroll_rows = 1,
            .document_append = .{ .bytes = "x\r\n", .start_row = 4, .start_col = 1 },
        }),
    );
}

test "flushFrame retry acknowledges document append and scroll exactly once" {
    const alloc = std.testing.allocator;
    const append = frame_scroll_plan.FrameDocumentAppend{ .bytes = "x\r\n", .start_row = 4, .start_col = 1 };
    const scroll_plan = frame_scroll_plan.merge(4, 1, 0, 1);

    var uninterrupted = try vt_emulator.Grid.init(alloc, 8, 4);
    defer uninterrupted.deinit();
    var uninterrupted_physical = try vt_emulator.Grid.init(alloc, 8, 4);
    defer uninterrupted_physical.deinit();
    var uninterrupted_movement = try prepareTerminalMovement(alloc, &uninterrupted, append, scroll_plan.terminal_scroll_rows, 8, 4);
    defer uninterrupted_movement.deinit(alloc);
    var uninterrupted_sink = TestSink{};
    defer uninterrupted_sink.deinit(alloc);
    const uninterrupted_result = try flush_test_frame(&uninterrupted, &uninterrupted_sink, .{
        .surface_shadow = uninterrupted_movement.post_movement,
        .scroll_rows = scroll_plan.terminal_scroll_rows,
        .document_append = append,
        .prepared_movement = &uninterrupted_movement,
    });
    try std.testing.expect(uninterrupted_result.is_committed());
    try uninterrupted_physical.feed(uninterrupted_sink.bytes.items);
    try expect_grid_and_cursor_equal(uninterrupted, uninterrupted_physical);

    var authoritative = try vt_emulator.Grid.init(alloc, 8, 4);
    defer authoritative.deinit();
    var physical = try vt_emulator.Grid.init(alloc, 8, 4);
    defer physical.deinit();
    var movement = try prepareTerminalMovement(alloc, &authoritative, append, scroll_plan.terminal_scroll_rows, 8, 4);
    defer movement.deinit(alloc);
    const frame_prefix_len = "\x1b[?2026h".len + "\x1b[?25l".len;
    var failing_sink = TestSink{ .fail_after_prefix = frame_prefix_len + movement.document_append_end };
    defer failing_sink.deinit(alloc);
    const failed = try flush_test_frame(&authoritative, &failing_sink, .{
        .surface_shadow = movement.post_movement,
        .scroll_rows = scroll_plan.terminal_scroll_rows,
        .document_append = append,
        .prepared_movement = &movement,
    });
    try std.testing.expect(!failed.is_committed());
    try std.testing.expect(failed.document_append_applied());
    try std.testing.expectEqual(@as(u16, 1), failed.scrollCommit(scroll_plan).physical_terminal_scroll_rows);
    try physical.feed(failing_sink.bytes.items);

    var retry_plan = testPlan();
    try retry_plan.invalidation.append(failed.retry_invalidation().?);
    retry_plan.footer_clean_allowed = false;
    var retry_movement = try prepareTerminalMovement(alloc, &authoritative, .{}, 0, 8, 4);
    defer retry_movement.deinit(alloc);
    var retry_sink = TestSink{};
    defer retry_sink.deinit(alloc);
    const retry = try flush_test_frame(&authoritative, &retry_sink, .{
        .plan = retry_plan,
        .surface_shadow = retry_movement.post_movement,
        .prepared_movement = &retry_movement,
    });
    try std.testing.expect(retry.is_committed());
    try std.testing.expect(std.mem.find(u8, retry_sink.bytes.items, append.bytes) == null);
    try physical.feed(retry_sink.bytes.items);
    try expect_grid_and_cursor_equal(uninterrupted, authoritative);
    try expect_grid_and_cursor_equal(uninterrupted, physical);
}

test "accepted frame write derives scroll and append state from accepted prefix" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    const prefix = "\x1b[?25l";
    const append_scroll_prefix = "\x1b[4;1H\n";
    const wire = prefix ++ append_scroll_prefix ++ "append";
    const append_range = DocumentAppendWireRange{ .start = prefix.len, .end = wire.len };
    const cases = [_]struct { accepted: ?usize, applied: u16, committed: bool, interrupted: bool }{
        .{ .accepted = prefix.len, .applied = 0, .committed = false, .interrupted = false },
        .{ .accepted = prefix.len + append_scroll_prefix.len, .applied = 1, .committed = false, .interrupted = true },
        .{ .accepted = null, .applied = 1, .committed = true, .interrupted = false },
    };
    for (cases) |case| {
        const sink_result: FrameSinkWriteResult = if (case.accepted) |accepted|
            .{ .partial = .{ .accepted_bytes = accepted, .err = error.TestFrameWriteFailure } }
        else
            .complete;
        const write = try acceptedFrameWrite(std.testing.allocator, &previous, 8, 4, wire, sink_result, append_range, .{}, null);
        try std.testing.expectEqual(case.accepted orelse wire.len, write.accepted_bytes);
        try std.testing.expectEqual(case.applied, write.applied_scroll_rows);
        try std.testing.expectEqual(case.committed, write.document_append_committed);
        try std.testing.expectEqual(case.interrupted, write.document_append_interrupted);
    }
}

test "accepted frame write attributes partial scroll to the accepted movement segment" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();

    const append = frame_scroll_plan.FrameDocumentAppend{ .bytes = "doc\r\n", .start_row = 4, .start_col = 1 };
    var movement = try prepareTerminalMovement(std.testing.allocator, &previous, append, 2, 8, 4);
    defer movement.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 1), movement.scroll_rows.materialized_scroll_rows);
    try std.testing.expectEqual(@as(u16, 1), movement.scroll_rows.alignment_scroll_rows);

    const prefix = "\x1b[?25l";
    const tail = "\x1b[2;1H\x1b[2K";
    var wire: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer wire.deinit();
    try wire.writer.writeAll(prefix);
    try wire.writer.writeAll(movement.bytes);
    try wire.writer.writeAll(tail);

    const frame_segments = FrameMovementSegments.fromPreparedMovement(prefix.len, movement);
    const append_range = movement.documentAppendWireRange(prefix.len);
    const cases = [_]struct { accepted: usize, applied: u16, document_rows: u16, alignment_rows: u16 }{
        .{ .accepted = prefix.len + movement.segments.document_append.end, .applied = 1, .document_rows = 1, .alignment_rows = 0 },
        .{ .accepted = prefix.len + movement.bytes.len, .applied = 2, .document_rows = 1, .alignment_rows = 1 },
    };
    for (cases) |case| {
        const write = try acceptedFrameWrite(
            std.testing.allocator,
            &previous,
            8,
            4,
            wire.written(),
            .{ .partial = .{ .accepted_bytes = case.accepted, .err = error.TestFrameWriteFailure } },
            append_range,
            frame_segments,
            null,
        );
        try std.testing.expectEqual(case.applied, write.applied_scroll_rows);
        try std.testing.expectEqual(case.document_rows, write.scroll_attribution.document_append_scroll_rows);
        try std.testing.expectEqual(case.alignment_rows, write.scroll_attribution.alignment_scroll_rows);
        try std.testing.expectEqual(@as(u16, 0), write.scroll_attribution.neutralScrollRows());
    }
}

test "flushFrame reports accepted scroll rows after partial writes and repairs the shadow to match" {
    const cases = [_]struct { sink: TestSink, scroll_rows: u16, applied: u16, row1: []const u8 }{
        .{ .sink = .{ .fail_after_prefix = 2 }, .scroll_rows = 1, .applied = 0, .row1 = "one" },
        .{ .sink = .{ .fail_after_scroll_rows = 1 }, .scroll_rows = 1, .applied = 1, .row1 = "two" },
        .{ .sink = .{ .fail_after_scroll_rows = 2 }, .scroll_rows = 2, .applied = 2, .row1 = "three" },
    };
    for (cases) |case| {
        var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer previous.deinit();
        try previous.feed("\x1b[1;1Hone\x1b[2;1Htwo\x1b[3;1Hthree");
        var sink = case.sink;
        defer sink.deinit(std.testing.allocator);

        const result = try flush_test_frame(&previous, &sink, .{ .scroll_rows = case.scroll_rows });

        try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, result.shadow_state);
        try std.testing.expectEqual(case.applied, result.terminal_scroll_rows_applied());
        try std.testing.expectEqual(@as(usize, 2), sink.write_calls);
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(std.testing.allocator);
        try previous.rowTextTrimmed(1, &row);
        try std.testing.expectEqualStrings(case.row1, row.items);
    }
}

test "flushFrame shadow verification failures repair accepted physical scroll and request a shadow retry" {
    const cases = [_]struct { fault: ShadowTestFault, autowrap: bool }{
        .{ .fault = .normal_clone_feed, .autowrap = false },
        .{ .fault = .normal_clone_invalid, .autowrap = true },
    };
    for (cases) |case| {
        var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer previous.deinit();
        previous.defer_sync_updates = false;
        previous.autowrap = case.autowrap;
        try previous.feed("\x1b[1;1Hone\x1b[2;1Htwo\x1b[3;1Hthree");
        var sink = TestSink{};
        defer sink.deinit(std.testing.allocator);
        shadow_test_fault = case.fault;
        defer shadow_test_fault = .none;

        const result = try flush_test_frame(&previous, &sink, .{ .scroll_rows = 2 });

        try std.testing.expectEqual(ShadowCommitState.shadow_feed_failed, result.shadow_state);
        try std.testing.expectEqual(@as(u16, 2), result.terminal_scroll_rows_applied());
        try std.testing.expectEqual(@as(u8, 1), result.next_invalidation.len);
        try std.testing.expectEqual(
            paint_plan.FrameInvalidationReason.shadow_feed_failure,
            result.next_invalidation.ranges()[0].reason,
        );
        try std.testing.expectEqual(@as(u21, 't'), previous.cellAt(1, 1).?.codepoint);
        try std.testing.expect(authoritativeShadowHasSteadyState(previous, case.autowrap, true));
    }
}

test "flushFrame fails closed on rejected cleanup and impossible sink progress" {
    const cases = [_]struct { sink: TestSink, scroll_rows: u16, synchronized_update: bool, err: anyerror, calls: usize }{
        .{ .sink = .{ .fail = true, .fail_on_call = 2 }, .scroll_rows = 1, .synchronized_update = true, .err = error.TerminalSyncRecoveryFailed, .calls = 2 },
        .{ .sink = .{ .invalid_progress = true }, .scroll_rows = 0, .synchronized_update = false, .err = error.InvalidFrameSinkProgress, .calls = 1 },
    };
    for (cases) |case| {
        var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer previous.deinit();
        var sink = case.sink;
        defer sink.deinit(std.testing.allocator);

        try std.testing.expectError(case.err, flush_test_frame(&previous, &sink, .{
            .scroll_rows = case.scroll_rows,
            .synchronized_update = case.synchronized_update,
        }));
        try std.testing.expectEqual(case.calls, sink.write_calls);
    }
}

test "repairAcceptedScroll resizes atomically and preserves authoritative modes" {
    var shrink = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer shrink.deinit();
    shrink.defer_sync_updates = false;
    shrink.autowrap = false;
    try shrink.feed("\x1b[1;1Hone\x1b[2;1Htwo\x1b[3;1Hthree");
    try repairAcceptedScroll(std.testing.allocator, &shrink, 8, 3, 1);
    try std.testing.expectEqual(@as(u16, 3), shrink.rows);
    try std.testing.expectEqual(@as(u21, 't'), shrink.cellAt(1, 1).?.codepoint);
    try std.testing.expect(authoritativeShadowHasSteadyState(shrink, false, true));

    var grow = try vt_emulator.Grid.init(std.testing.allocator, 8, 3);
    defer grow.deinit();
    grow.defer_sync_updates = false;
    try grow.feed("\x1b[1;1Hone\x1b[2;1Htwo");
    try repairAcceptedScroll(std.testing.allocator, &grow, 8, 5, 1);
    try std.testing.expectEqual(@as(u16, 5), grow.rows);
    try std.testing.expect(authoritativeShadowHasSteadyState(grow, true, true));
}

test "repairAcceptedScroll deterministic failures leave authoritative shadow unchanged" {
    inline for (.{ ShadowTestFault.repair_resize, ShadowTestFault.repair_canonical_feed }) |fault| {
        var shadow = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
        defer shadow.deinit();
        shadow.defer_sync_updates = false;
        try shadow.feed("\x1b[1;1Hone\x1b[2;1Htwo");
        shadow_test_fault = fault;
        defer shadow_test_fault = .none;

        try std.testing.expectError(
            error.ShadowScrollRepairFailed,
            repairAcceptedScroll(std.testing.allocator, &shadow, 8, 4, 1),
        );
        try std.testing.expectEqual(@as(u21, 'o'), shadow.cellAt(1, 1).?.codepoint);
    }
}

test "flushFrame accepted scroll repair preserves DECAWM off after successful commit" {
    var previous = try vt_emulator.Grid.init(std.testing.allocator, 8, 4);
    defer previous.deinit();
    previous.defer_sync_updates = false;
    previous.autowrap = false;

    var partial_sink = TestSink{ .fail_after_scroll_rows = 1 };
    defer partial_sink.deinit(std.testing.allocator);
    const partial = try flush_test_frame(&previous, &partial_sink, .{ .scroll_rows = 1 });
    try std.testing.expectEqual(ShadowCommitState.terminal_partial_write, partial.shadow_state);
    try std.testing.expect(authoritativeShadowHasSteadyState(previous, false, true));

    var retry_sink = TestSink{};
    defer retry_sink.deinit(std.testing.allocator);
    const retry = try flush_test_frame(&previous, &retry_sink, .{});
    try std.testing.expectEqual(ShadowCommitState.committed, retry.shadow_state);
    try std.testing.expect(authoritativeShadowHasSteadyState(previous, false, true));
}

test "flushFrame clones and emulates the shadow grid once per normal commit" {
    const alloc = std.testing.allocator;
    inline for (.{ true, false }) |use_scratch| {
        var previous = try vt_emulator.Grid.init(alloc, 8, 4);
        defer previous.deinit();
        var scratch: FrameScratch = .{};
        defer scratch.deinit(alloc);
        const maybe_scratch: ?*FrameScratch = if (use_scratch) &scratch else null;
        const plan = testPlan();

        var sink = TestSink{};
        defer sink.deinit(alloc);
        var metrics: Metrics = .{};

        var movement = try prepareTerminalMovementWithScratch(
            alloc,
            maybe_scratch,
            &previous,
            .{},
            0,
            0,
            plan.layout.cols,
            plan.layout.rows,
            0,
            .none,
            .none,
            &.{},
        );
        defer movement.deinit(alloc);

        var surface = try frame_surface.FrameSurface.initFromShadowReusing(
            alloc,
            plan,
            movement.post_movement,
            if (maybe_scratch) |value| &value.surface_cells else null,
        );
        defer surface.deinit();
        _ = try surface.writeAnsiBand(plan.transcript_band.top, 1, "hello", .transcript, .same_owner);
        _ = try surface.writeAnsiBand(plan.footer_band.top, 1, ">", .footer, .same_owner);
        surface.cursor_target = .{ .row = plan.footer_band.top, .col = 2, .visible = true };

        shadow_commit_test_stats = .{};
        defer shadow_commit_test_stats = .{};

        const result = try flushFrame(.{
            .previous = &previous,
            .surface = &surface,
            .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
            .synchronized_update = plan.synchronized_update,
            .scroll_plan = frame_scroll_plan.FrameScrollPlan.none(plan.layout.rows, 1),
            .prepared_movement = &movement,
            .sink = sink.frameSink(),
            .metrics = &metrics,
            .scratch = maybe_scratch,
        });

        try std.testing.expect(result.is_committed());
        try std.testing.expect(result.bytes_written > 0);
        try std.testing.expectEqual(@as(usize, 1), shadow_commit_test_stats.shadow_clones);
        try std.testing.expectEqual(result.bytes_written, shadow_commit_test_stats.wire_frame_bytes_emulated);
        try std.testing.expect(authoritativeShadowHasSteadyState(previous, true, true));

        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(alloc);
        try previous.rowTextTrimmed(plan.transcript_band.top, &row);
        try std.testing.expectEqualStrings("hello", row.items);
        if (use_scratch) {
            try std.testing.expect(scratch.spare_shadow != null);
        }
    }
}

test "validateFrameScrollAttribution retains empty-wire grid and returns scratch grid on error" {
    const alloc = std.testing.allocator;
    var previous = try vt_emulator.Grid.init(alloc, 8, 4);
    defer previous.deinit();
    try previous.feed("\x1b[1;1Hseed");

    var scratch: FrameScratch = .{};
    defer scratch.deinit(alloc);

    const no_movement: frame_scroll_plan.TerminalMovementRows = .{
        .planned_scroll_rows = 0,
        .materialized_scroll_rows = 0,
        .alignment_scroll_rows = 0,
        .expected_scroll_rows = 0,
    };

    {
        const empty_result = try validateFrameScrollAttribution(
            alloc,
            &previous,
            8,
            4,
            "",
            .{},
            no_movement,
            &scratch.spare_shadow,
            true,
        );
        var retained = empty_result.simulated.?;
        defer returnScratchGrid(&scratch.spare_shadow, &retained);
        try std.testing.expectEqual(@as(u16, 8), retained.cols);
        try std.testing.expectEqual(@as(u16, 4), retained.rows);
        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(alloc);
        try retained.rowTextTrimmed(1, &row);
        try std.testing.expectEqualStrings("seed", row.items);
    }
    try std.testing.expect(scratch.spare_shadow != null);

    try std.testing.expectError(
        error.InvalidFrameScrollPlan,
        validateFrameScrollAttribution(alloc, &previous, 8, 4, "\x1b[4;1H\n", .{}, no_movement, &scratch.spare_shadow, true),
    );
    try std.testing.expect(scratch.spare_shadow != null);
}
