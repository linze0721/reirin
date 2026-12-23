const std = @import("std");
const mem_utils = @import("../core/shared/mem_utils.zig");
const motion_level = @import("../core/config/motion_level.zig");
const paint_plan = @import("render_engine/paint_plan.zig");
const motion = @import("motion.zig");

pub const MotionLevel = motion_level.MotionLevel;

pub const Reason = enum {
    first_frame,
    transcript,
    footer,
    modal,
    subagent_panel,
    animation,
    notification,
    resize,
    external_damage,
};

pub const ReasonSet = std.EnumSet(Reason);

pub const AttemptSnapshot = struct {
    reasons: ReasonSet = .empty,
    invalidations: paint_plan.FrameInvalidationSet = paint_plan.FrameInvalidationSet.empty(),
};

/// One frame-owned live indicator, chosen before any painter runs.
pub const LiveIndicator = enum { none, turn, decision, background, welcome };

pub fn liveIndicator(turn_running: bool, decision_open: bool, background_running: bool, welcome_visible: bool) LiveIndicator {
    if (decision_open) return .decision;
    if (turn_running) return .turn;
    if (background_running) return .background;
    if (welcome_visible) return .welcome;
    return .none;
}

/// Motion facts of a committed frame.
pub const CommittedMotion = struct {
    /// The sample every painter of the frame read; null for frames that
    /// paint no motion surface (they cancel loop deadlines).
    sample: ?motion.Sample = null,
    /// Adaptive deadline over the effects the frame left visible.
    deadline: motion.clock.Deadline = .{},
    /// One-shot effects the frame painted; their first commit stamps start.
    painted: motion.effects.Painted = .{},
    /// Terminal bytes the commit wrote; over budget engages backpressure.
    bytes_written: usize = 0,
    /// Decision, background, and welcome loops remain eligible without a turn.
    independent_loop: bool = false,
};

const BeginAttemptError = error{AttemptInProgress};
/// Owns the captured request until commit. Deinit restores unfinished work.
pub const FrameAttempt = struct {
    state: *RenderRequestState,
    snapshot: AttemptSnapshot,
    active: bool = true,

    pub fn deinit(self: *FrameAttempt) void {
        if (self.active) self.restore();
    }

    pub fn restore(self: *FrameAttempt) void {
        std.debug.assert(self.active);
        self.state.restoreAttemptAssumeActive(self.snapshot);
        self.active = false;
    }

    pub fn commit(self: *FrameAttempt, committed: CommittedMotion) void {
        std.debug.assert(self.active);
        self.state.commitAttemptAssumeActive(committed);
        self.active = false;
    }
};

pub const max_consecutive_input_pending_aborts: u8 = 4;

/// A presentation-only cell a frame paints over transcript text, such as a
/// spinner, marker, or stipple. Restored before movement to protect scrollback.
pub const TransientCell = @import("render_engine/terminal_diff.zig").TransientErase;

/// Bounded list of a frame's transient overlay cells.
pub const OverlayList = struct {
    pub const capacity = 96;

    cells: [capacity]TransientCell = undefined,
    len: u8 = 0,

    pub fn append(self: *OverlayList, cell: TransientCell) void {
        self.cells[self.len] = cell;
        self.len += 1;
    }

    pub fn full(self: *const OverlayList) bool {
        return self.len == capacity;
    }

    pub fn slice(self: *const OverlayList) []const TransientCell {
        return self.cells[0..self.len];
    }

    pub fn find(self: *const OverlayList, codepoint: u21) ?TransientCell {
        for (self.slice()) |cell| if (cell.codepoint == codepoint) return cell;
        return null;
    }
};

/// Motion state a frame committed. Published only through
/// `noteCommittedPresentation` after a successful commit, so a failed frame
/// never moves the overlay or completion bookkeeping.
pub const CommittedPresentation = struct {
    /// Active tool the activity band showed; its settlement starts a
    /// completion marker.
    tool_entry_id: ?u32 = null,
    /// Running code call (or card) whose spinner the frame painted.
    code_spinner_entry_id: ?u32 = null,
    /// Every transient overlay cell the frame painted.
    overlays: OverlayList = .{},
    /// Origin of the elapsed counter the visible activity label shows.
    label_clock_origin_ms: ?i64 = null,
    /// Hash of the thinking row's activity text; a change starts
    /// `label_crossfade`. Null when no thinking row was painted.
    activity_text_hash: ?u32 = null,
    /// The welcome has appeared once, even if the first commit was static.
    welcome_committed: bool = false,
    /// Streamed text this frame showed and its streamed-tail feedback runs.
    stream_tail: StreamTail = .{},
    /// Logical selections shown by this frame, used as departure origins.
    selection_indices: @import("footer/selection_motion.zig").Indices = .{},
    /// Active inline catalog panel + tab signature for `panel_reveal`.
    panel_signature: ?u64 = null,
    /// Active `/usage` scope signature for `bar_fill`.
    usage_bar_signature: ?u64 = null,
};

/// The live assistant entry's text length as of a committed frame, and the
/// streamed-tail fade runs its newest deltas started.
/// A run is text a frame found appended since the previous commit while streaming.
/// Each run animates under the `stream_tail` effect key `seq`, so a retired
/// or evicted run simply stops painting and its cells show their final style.
pub const StreamTail = struct {
    pub const max_runs = 4;

    pub const Run = struct {
        /// Delta sequence: the run's `stream_tail` effect key.
        seq: u32,
        /// Entry text bytes `[start_len, end_len)` the delta appended.
        start_len: usize,
        end_len: usize,
    };

    /// A committed frame recorded the tail; until then nothing is "new".
    tracked: bool = false,
    /// Tail assistant entry (null when the tail is anything else).
    entry_id: ?u32 = null,
    text_len: usize = 0,
    next_seq: u32 = 0,
    /// Newest first.
    runs: [max_runs]Run = undefined,
    run_count: u8 = 0,

    pub fn slice(self: *const StreamTail) []const Run {
        return self.runs[0..self.run_count];
    }
};

fn nextElapsedSecondBoundary(origin_ms: i64, now_ms: i64) i64 {
    if (now_ms < origin_ms) return origin_ms;
    return origin_ms + (@divTrunc(now_ms - origin_ms, 1000) + 1) * 1000;
}

pub const RenderRequestState = struct {
    pending_reasons: ReasonSet = .empty,
    pending_invalidations: paint_plan.FrameInvalidationSet = paint_plan.FrameInvalidationSet.empty(),
    attempt_active: bool = false,
    attempt_has_invalidations: bool = false,
    attempt_affects_approval: bool = false,
    /// The in-flight attempt carries an animation request.
    attempt_has_animation: bool = false,
    frame_admission_block_depth: usize = 0,
    resize_dirty: bool = false,
    resize_apply_after_ms: i64 = 0,
    pending_settled_width_reflow: bool = false,
    consecutive_input_pending_aborts: u8 = 0,
    observed_compaction_revision: u64 = 0,
    /// Live `animations` setting. Changes take effect on the next frame.
    motion_level: MotionLevel = .full,
    color: motion.ColorCapability = .ansi256,
    /// Awake-clock deadlines the last committed frame armed.
    motion_deadline: motion.clock.Deadline = .{},
    /// Awake-clock origin every loop samples from.
    loop_origin_ms: i64 = 0,
    /// The last committed frame left a loop visible; while false, the next
    /// sample starts loops at its own time (frame 0).
    loops_visible: bool = false,
    independent_loop_visible: bool = false,
    backpressure: motion.clock.Backpressure = .{},
    effects: motion.effects.ActiveSet = .{},
    committed_presentation: CommittedPresentation = .{},
    label_refresh_deadline_ms: i64 = 0,

    pub fn observeCompactionRevision(self: *RenderRequestState, revision: u64) void {
        if (self.observed_compaction_revision == revision) return;
        self.observed_compaction_revision = revision;
        self.request(.footer);
    }

    pub fn request(self: *RenderRequestState, reason: Reason) void {
        self.pending_reasons.insert(reason);
    }

    pub fn requestInvalidation(
        self: *RenderRequestState,
        range: paint_plan.FrameInvalidationRange,
    ) void {
        _ = self.pending_invalidations.appendOrCollapse(range);
        self.request(switch (range.reason) {
            .resize => .resize,
            else => .external_damage,
        });
    }

    pub fn hasPending(self: RenderRequestState) bool {
        return self.pending_reasons.count() > 0 or
            !self.pending_invalidations.isEmpty();
    }

    pub fn hasReason(self: RenderRequestState, reason: Reason) bool {
        return self.pending_reasons.contains(reason);
    }

    pub fn clearReason(self: *RenderRequestState, reason: Reason) void {
        self.pending_reasons.remove(reason);
    }

    pub fn attemptHasInvalidations(self: RenderRequestState) bool {
        return self.attempt_has_invalidations;
    }

    pub fn pendingReasonCount(self: RenderRequestState) usize {
        return self.pending_reasons.count();
    }

    pub fn pendingInvalidations(self: RenderRequestState) paint_plan.FrameInvalidationSet {
        return self.pending_invalidations;
    }

    pub fn permitsInputPendingAbort(self: RenderRequestState) bool {
        return self.consecutive_input_pending_aborts < max_consecutive_input_pending_aborts;
    }

    pub fn noteInputPendingAbort(self: *RenderRequestState) void {
        self.consecutive_input_pending_aborts +|= 1;
    }

    pub fn resetInputPendingAbortStreak(self: *RenderRequestState) void {
        self.consecutive_input_pending_aborts = 0;
    }

    pub fn settledForApproval(self: RenderRequestState) bool {
        return !reasonsAffectApproval(self.pending_reasons) and
            self.pending_invalidations.isEmpty() and
            !self.attempt_affects_approval and
            !self.resizeLifecyclePending();
    }

    pub fn replacePendingInvalidation(
        self: *RenderRequestState,
        range: paint_plan.FrameInvalidationRange,
    ) void {
        self.pending_invalidations.replaceWith(range);
        self.request(switch (range.reason) {
            .resize => .resize,
            else => .external_damage,
        });
    }

    /// Drop deferred row ranges without clearing other pending reasons.
    /// Used when a full terminal reset makes prior geometry obsolete.
    pub fn clearPendingInvalidations(self: *RenderRequestState) void {
        self.pending_invalidations = paint_plan.FrameInvalidationSet.empty();
    }

    pub fn observeResizeSignal(self: *RenderRequestState, now_ms: i64, debounce_ms: i64) void {
        self.resize_dirty = true;
        self.resize_apply_after_ms = now_ms + debounce_ms;
        self.request(.resize);
    }

    pub fn completeResizeGeometry(
        self: *RenderRequestState,
        requires_settled_replay: bool,
    ) void {
        self.resize_dirty = false;
        if (requires_settled_replay) {
            self.pending_settled_width_reflow = true;
        }
    }

    pub fn acknowledgeSettledResizeCommit(self: *RenderRequestState) void {
        self.pending_settled_width_reflow = false;
    }

    pub fn resizeLifecyclePending(self: RenderRequestState) bool {
        return self.resize_dirty or self.pending_settled_width_reflow;
    }

    pub fn shouldApplyDeferredResize(self: RenderRequestState, now_ms: i64) bool {
        return self.resize_dirty and now_ms >= self.resize_apply_after_ms;
    }

    pub fn blocksFrameCommit(self: RenderRequestState) bool {
        return self.resize_dirty or self.frame_admission_block_depth > 0;
    }

    pub fn beginFrameAdmissionBlock(self: *RenderRequestState) void {
        self.frame_admission_block_depth += 1;
    }

    pub fn endFrameAdmissionBlock(self: *RenderRequestState) void {
        std.debug.assert(self.frame_admission_block_depth > 0);
        self.frame_admission_block_depth -= 1;
    }

    /// One frame attempt's motion sample at awake-clock `now_ms`.
    pub fn sampleAt(self: RenderRequestState, now_ms: i64) motion.Sample {
        return .{
            .now_ms = now_ms,
            .level = self.motion_level,
            .color = self.color,
            .loop_origin_ms = if (self.loops_visible) self.loop_origin_ms else now_ms,
            .smooth = !self.backpressure.active(now_ms),
        };
    }

    /// Restarts every loop at frame 0 (tool focus changed) on the next frame.
    pub fn resetLoopOrigin(self: *RenderRequestState, now_ms: i64) void {
        self.loop_origin_ms = now_ms;
        self.loops_visible = true;
        self.request(.animation);
    }

    /// An input-pending abort degrades smooth cadence for a short window.
    pub fn noteMotionBackpressure(self: *RenderRequestState, now_ms: i64) void {
        self.backpressure.note(now_ms);
    }

    /// Awake-clock ms at which the next animation frame is due; null when
    /// nothing animated is visible or motion is off. `loops_eligible` gates
    /// activity loops; a committed visible decision, background ring, or
    /// welcome glint owns its own eligibility. One-shot tweens still finish.
    pub fn nextAnimationDeadline(self: RenderRequestState, loops_eligible: bool) ?i64 {
        if (self.motion_level == .off) return null;
        return if (loops_eligible or self.independent_loop_visible) self.motion_deadline.at() else self.motion_deadline.tweens_ms;
    }

    pub fn animationPending(self: RenderRequestState) bool {
        return self.hasReason(.animation) or self.attempt_has_animation;
    }

    /// Requests an animation frame once the armed deadline is due.
    pub fn requestAnimationDue(self: *RenderRequestState, now_ms: i64, loops_eligible: bool) bool {
        if (self.animationPending()) return false;
        const deadline = self.nextAnimationDeadline(loops_eligible) orelse return false;
        if (now_ms < deadline) return false;
        self.request(.animation);
        return true;
    }

    /// Real-clock ms at which the visible elapsed counter next changes. Armed
    /// only when no visible loop repaints the label: under `off`, and on
    /// animated levels while the committed frame shows a clock but no loop.
    pub fn nextLabelRefreshDeadline(self: RenderRequestState) ?i64 {
        if (self.label_refresh_deadline_ms == 0) return null;
        return self.label_refresh_deadline_ms;
    }

    /// Requests the footer repaint for a due elapsed-counter change and disarms
    /// the deadline until the next committed frame re-arms it.
    pub fn requestLabelRefreshDue(self: *RenderRequestState, now_ms: i64) bool {
        const deadline = self.nextLabelRefreshDeadline() orelse return false;
        if (now_ms < deadline) return false;
        self.label_refresh_deadline_ms = 0;
        self.request(.footer);
        return true;
    }

    /// Publishes the presentation of a successfully committed frame, after
    /// its motion deadline. `committed_at_ms` is real-clock, like the label
    /// clock origins.
    pub fn noteCommittedPresentation(
        self: *RenderRequestState,
        presentation: *const CommittedPresentation,
        committed_at_ms: i64,
    ) void {
        const welcome_committed = self.committed_presentation.welcome_committed or presentation.welcome_committed;
        self.committed_presentation = presentation.*;
        self.committed_presentation.welcome_committed = welcome_committed;
        const loop_repaints = self.motion_level != .off and self.motion_deadline.loops_ms != null;
        self.label_refresh_deadline_ms = if (loop_repaints)
            0
        else if (presentation.label_clock_origin_ms) |origin|
            nextElapsedSecondBoundary(origin, committed_at_ms)
        else
            0;
    }

    pub fn beginAttempt(self: *RenderRequestState) BeginAttemptError!?FrameAttempt {
        if (self.attempt_active) return error.AttemptInProgress;
        if (self.blocksFrameCommit() or !self.hasPending()) return null;

        self.attempt_active = true;
        const snapshot = AttemptSnapshot{
            .reasons = self.pending_reasons,
            .invalidations = self.pending_invalidations,
        };
        self.attempt_has_invalidations = !snapshot.invalidations.isEmpty();
        self.attempt_affects_approval =
            reasonsAffectApproval(snapshot.reasons) or
            self.attempt_has_invalidations;
        self.attempt_has_animation = snapshot.reasons.contains(.animation);
        self.pending_reasons = .empty;
        self.pending_invalidations = paint_plan.FrameInvalidationSet.empty();
        return .{ .state = self, .snapshot = snapshot };
    }

    fn commitAttemptAssumeActive(self: *RenderRequestState, committed: CommittedMotion) void {
        std.debug.assert(self.attempt_active);
        if (committed.sample) |sample| {
            const loops_visible = committed.deadline.loops_ms != null;
            // A reset during the attempt already moved the origin forward.
            if (loops_visible and !self.loops_visible) self.loop_origin_ms = sample.loop_origin_ms;
            self.loops_visible = loops_visible;
            self.independent_loop_visible = loops_visible and committed.independent_loop;
            self.motion_deadline = committed.deadline;
            self.effects.commit(&committed.painted, sample.now_ms);
            self.backpressure.noteCommit(sample.now_ms, committed.bytes_written);
        } else {
            self.loops_visible = false;
            self.independent_loop_visible = false;
            self.motion_deadline = .{};
        }

        self.attempt_has_animation = false;
        self.attempt_has_invalidations = false;
        self.attempt_affects_approval = false;
        self.attempt_active = false;
        self.resetInputPendingAbortStreak();
    }

    fn restoreAttemptAssumeActive(
        self: *RenderRequestState,
        snapshot: AttemptSnapshot,
    ) void {
        std.debug.assert(self.attempt_active);
        self.pending_reasons.setUnion(snapshot.reasons);
        for (snapshot.invalidations.ranges()) |range| {
            _ = self.pending_invalidations.appendOrCollapse(range);
        }
        self.attempt_has_animation = false;
        self.attempt_has_invalidations = false;
        self.attempt_affects_approval = false;
        self.attempt_active = false;
    }
};

fn reasonsAffectApproval(reasons: ReasonSet) bool {
    var relevant = reasons;
    relevant.remove(.animation);
    relevant.remove(.notification);
    return relevant.count() > 0;
}

test "committing an attempt acknowledges only its captured work" {
    var state = RenderRequestState{};
    state.request(.footer);

    var attempt = (try state.beginAttempt()).?;
    try std.testing.expect(attempt.snapshot.reasons.contains(.footer));
    try std.testing.expect(!state.hasPending());
    try std.testing.expectError(error.AttemptInProgress, state.beginAttempt());

    state.request(.transcript);
    attempt.commit(.{});

    try std.testing.expect(!state.hasReason(.footer));
    try std.testing.expect(state.hasReason(.transcript));
}

fn failFramePreparation(
    state: *RenderRequestState,
    alloc: std.mem.Allocator,
) !void {
    var attempt = (try state.beginAttempt()).?;
    defer attempt.deinit();

    state.request(.modal);
    const scratch = try alloc.alloc(u8, 1);
    defer mem_utils.free(alloc, scratch);
}

test "restoring an attempt, explicitly or on failed preparation, returns captured work ahead of facts requested meanwhile" {
    var state = RenderRequestState{};
    state.request(.footer);
    state.requestInvalidation(.{
        .reason = .partial_write,
        .top = 2,
        .bottom = 3,
    });

    var attempt = (try state.beginAttempt()).?;
    state.request(.modal);
    attempt.restore();

    try std.testing.expect(state.hasReason(.footer));
    try std.testing.expect(state.hasReason(.modal));
    try std.testing.expect(state.hasReason(.external_damage));
    try std.testing.expectEqual(@as(u8, 1), state.pending_invalidations.len);
    try std.testing.expectEqual(
        paint_plan.FrameInvalidationReason.partial_write,
        state.pending_invalidations.ranges()[0].reason,
    );

    // An unfinished attempt restores the same way when preparation fails.
    var unfinished = RenderRequestState{};
    unfinished.request(.footer);
    unfinished.requestInvalidation(.{
        .reason = .external_clear,
        .top = 2,
        .bottom = 4,
    });
    var failing = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = 0 },
    );
    try std.testing.expectError(
        error.OutOfMemory,
        failFramePreparation(&unfinished, failing.allocator()),
    );
    try std.testing.expect(unfinished.hasReason(.footer));
    try std.testing.expect(unfinished.hasReason(.modal));
    try std.testing.expect(unfinished.hasReason(.external_damage));
    try std.testing.expectEqual(@as(u8, 1), unfinished.pendingInvalidations().len);
}

test "resize signals extend the deadline and block frame attempts until cleared" {
    var state = RenderRequestState{};
    state.observeResizeSignal(100, 80);

    try std.testing.expect(state.blocksFrameCommit());
    try std.testing.expect(!state.shouldApplyDeferredResize(179));
    try std.testing.expect(state.shouldApplyDeferredResize(180));

    state.observeResizeSignal(170, 80);
    try std.testing.expect(!state.shouldApplyDeferredResize(249));
    try std.testing.expect(state.shouldApplyDeferredResize(250));
    try std.testing.expect((try state.beginAttempt()) == null);

    state.completeResizeGeometry(false);
    try std.testing.expect(!state.blocksFrameCommit());
    try std.testing.expect(state.hasReason(.resize));
}

test "resize lifecycle stays pending until the settled reset commits" {
    var state = RenderRequestState{};

    state.observeResizeSignal(100, 80);
    try std.testing.expect(state.resizeLifecyclePending());
    try std.testing.expect(state.blocksFrameCommit());

    state.completeResizeGeometry(true);
    try std.testing.expect(state.resizeLifecyclePending());
    try std.testing.expect(!state.blocksFrameCommit());

    state.observeResizeSignal(170, 80);
    try std.testing.expect(state.resizeLifecyclePending());
    try std.testing.expect(state.blocksFrameCommit());

    state.completeResizeGeometry(false);
    try std.testing.expect(state.resizeLifecyclePending());
    try std.testing.expect(!state.blocksFrameCommit());

    state.acknowledgeSettledResizeCommit();
    try std.testing.expect(!state.resizeLifecyclePending());
}

test "frame admission block defers attempts without dropping pending work" {
    var state = RenderRequestState{};
    state.request(.footer);

    state.beginFrameAdmissionBlock();
    try std.testing.expect(state.blocksFrameCommit());
    try std.testing.expect((try state.beginAttempt()) == null);

    state.request(.transcript);
    state.endFrameAdmissionBlock();
    try std.testing.expect(!state.blocksFrameCommit());

    var attempt = (try state.beginAttempt()).?;
    try std.testing.expect(attempt.snapshot.reasons.contains(.footer));
    try std.testing.expect(attempt.snapshot.reasons.contains(.transcript));
    attempt.restore();
}

test "approval settlement ignores animation and notification presentation work" {
    var state = RenderRequestState{};
    try std.testing.expect(state.settledForApproval());

    state.request(.animation);
    try std.testing.expect(state.settledForApproval());
    state.clearReason(.animation);

    state.request(.notification);
    try std.testing.expect(state.settledForApproval());
    state.clearReason(.notification);

    state.request(.modal);
    try std.testing.expect(!state.settledForApproval());
    var attempt = (try state.beginAttempt()).?;
    try std.testing.expect(!state.settledForApproval());
    attempt.commit(.{});
    try std.testing.expect(state.settledForApproval());

    state.requestInvalidation(.{
        .reason = .external_clear,
        .top = 2,
        .bottom = 4,
    });
    try std.testing.expect(!state.settledForApproval());
    var invalidated = (try state.beginAttempt()).?;
    try std.testing.expect(!state.settledForApproval());
    invalidated.restore();
    try std.testing.expect(!state.settledForApproval());

    var retry = (try state.beginAttempt()).?;
    retry.commit(.{});
    try std.testing.expect(state.settledForApproval());

    state.observeResizeSignal(1_200, 80);
    try std.testing.expect(!state.settledForApproval());
}

test "animation requests publish the deadline only after a committed attempt" {
    var state = RenderRequestState{ .motion_deadline = .{ .loops_ms = 1_000 } };

    try std.testing.expect(!state.requestAnimationDue(999, true));
    try std.testing.expect(state.requestAnimationDue(1_000, true));
    try std.testing.expect(!state.requestAnimationDue(1_001, true));

    var attempt = (try state.beginAttempt()).?;
    try std.testing.expect(attempt.snapshot.reasons.contains(.animation));
    // The in-flight attempt already owns the request.
    try std.testing.expect(!state.requestAnimationDue(1_050, true));

    const sample = state.sampleAt(1_200);
    var deadline: motion.clock.Deadline = .{};
    deadline.loop(sample, .spinner);
    attempt.commit(.{ .sample = sample, .deadline = deadline });
    try std.testing.expectEqual(@as(?i64, 1_280), state.nextAnimationDeadline(true));
}

test "restored animation attempts retry without publishing motion" {
    var state = RenderRequestState{ .motion_deadline = .{ .loops_ms = 1_000 } };
    try std.testing.expect(state.requestAnimationDue(1_000, true));

    var first = (try state.beginAttempt()).?;
    state.request(.footer);
    first.restore();
    try std.testing.expectEqual(@as(?i64, 1_000), state.nextAnimationDeadline(true));
    try std.testing.expect(!state.loops_visible);

    var retry = (try state.beginAttempt()).?;
    try std.testing.expect(retry.snapshot.reasons.contains(.animation));
    try std.testing.expect(retry.snapshot.reasons.contains(.footer));
    retry.restore();
}

test "committed frames stamp one-shot effects and restored frames do not" {
    var state = RenderRequestState{};
    const key: motion.effects.Key = .{ .surface = .transcript_row, .id = 9 };
    state.effects.queue(.marker_hold, key);
    var painted: motion.effects.Painted = .{};
    painted.add(key);

    state.request(.footer);
    var failed = (try state.beginAttempt()).?;
    failed.restore();
    try std.testing.expectEqual(@as(?i64, null), state.effects.find(key).?.start_ms);

    var retry = (try state.beginAttempt()).?;
    retry.commit(.{ .sample = state.sampleAt(3_000), .painted = painted });
    try std.testing.expectEqual(@as(?i64, 3_000), state.effects.find(key).?.start_ms);
}

test "motion off refreshes the elapsed label once per whole second" {
    var state = RenderRequestState{ .motion_level = .off };
    state.noteCommittedPresentation(&.{ .label_clock_origin_ms = 1_000 }, 3_400);
    try std.testing.expectEqual(@as(?i64, 4_000), state.nextLabelRefreshDeadline());
    try std.testing.expect(!state.requestLabelRefreshDue(3_999));
    try std.testing.expect(state.requestLabelRefreshDue(4_000));
    try std.testing.expect(state.hasReason(.footer));
    // Disarmed until the next committed frame re-arms it: no busy wake.
    try std.testing.expectEqual(@as(?i64, null), state.nextLabelRefreshDeadline());
    try std.testing.expect(!state.requestLabelRefreshDue(4_500));

    state.noteCommittedPresentation(&.{ .label_clock_origin_ms = 1_000 }, 4_010);
    try std.testing.expectEqual(@as(?i64, 5_000), state.nextLabelRefreshDeadline());
    // Nothing timed visible: no deadline.
    state.noteCommittedPresentation(&.{}, 4_020);
    try std.testing.expectEqual(@as(?i64, null), state.nextLabelRefreshDeadline());
}

test "an animated frame showing an elapsed counter but no loop still refreshes it each second" {
    // A visible elapsed counter (status band, progress panel) with no running
    // spinner arms no animation deadline; without its own refresh the clock
    // froze until an unrelated event repainted the footer (seen after a
    // resize during a long tool call).
    var state = RenderRequestState{ .motion_level = .full };
    state.request(.footer);
    var attempt = (try state.beginAttempt()).?;
    attempt.commit(.{ .sample = state.sampleAt(3_400) });
    state.noteCommittedPresentation(&.{ .label_clock_origin_ms = 1_000 }, 3_400);
    try std.testing.expectEqual(@as(?i64, null), state.nextAnimationDeadline(true));
    try std.testing.expectEqual(@as(?i64, 4_000), state.nextLabelRefreshDeadline());
    try std.testing.expect(state.requestLabelRefreshDue(4_000));
    try std.testing.expect(state.hasReason(.footer));

    // A visible loop repaints the counter with every tick; no second clock.
    var looping = RenderRequestState{ .motion_level = .full };
    looping.request(.footer);
    var looped = (try looping.beginAttempt()).?;
    looped.commit(.{ .sample = looping.sampleAt(3_400), .deadline = .{ .loops_ms = 3_480 } });
    looping.noteCommittedPresentation(&.{ .label_clock_origin_ms = 1_000 }, 3_400);
    try std.testing.expectEqual(@as(?i64, null), looping.nextLabelRefreshDeadline());
}
