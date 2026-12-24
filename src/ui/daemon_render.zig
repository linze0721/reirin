//! Daemon client presentation: projects the host's session snapshot and
//! events onto the existing transcript engine and commits terminal frames.
//! Product state comes only from the wire; this module never executes
//! tools, providers, or session writers.
const std = @import("std");
const telemetry = @import("../core/telemetry/telemetry.zig");
const types = @import("../core/shared/types.zig");
const io_mod = @import("../core/shared/io.zig");
const mem_utils = @import("../core/shared/mem_utils.zig");
const i18n = @import("../core/i18n/i18n.zig");
const footer_messages = @import("../core/i18n/messages/ui_footer.zig");
const session_messages = @import("../core/i18n/messages/app_sessions.zig");
const runtime_messages = @import("../core/i18n/messages/app_runtime.zig");
const skill_contract = @import("../core/skills/skill_contract.zig");
const input_visual_layout = @import("input/visual_layout.zig");
const shared_theme = @import("../core/shared/theme.zig");
const input_action = @import("../core/input/input_action.zig");
const diff_mod = @import("../core/output/diff.zig");
const activity_runtime = @import("../core/output/activity_runtime.zig");
const assistant_presentation = @import("../core/agent/assistant_presentation.zig");
const app_lifecycle = @import("../core/app/app_lifecycle.zig");
const progress_panel_focus = @import("../core/app/progress_panel_focus.zig");
const progress_graph = @import("../core/progress/progress_graph.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const tool_presentation = @import("../core/tooling/tool_presentation.zig");
const progress_panel_presentation = @import("footer/progress_panel_presentation.zig");
const resume_projection = @import("transcript/resume_projection.zig");
const evidence_card_notice = @import("transcript/evidence_card_notice.zig");
const turn_evidence = @import("../core/agent/turn_evidence.zig");
const event_loop = @import("event_loop.zig");
const shell_runtime = @import("shell_runtime.zig");
const ui_render = @import("render.zig");
const render_request = @import("render_request.zig");
const render_engine = @import("render_engine.zig");
const build_checkpoint = @import("render_engine/build_checkpoint.zig");
const motion = @import("motion.zig");
const approval_screen = @import("approval_screen.zig");
const full_transcript_screen = @import("full_transcript_screen.zig");
const assistant_pacer = @import("assistant/pacer.zig");
const transcript_runtime = @import("transcript/runtime.zig");
const transcript_presentation = @import("../core/output/transcript_presentation.zig");
const transcript_painter = @import("transcript/painter.zig");
const shimmer_runtime = @import("transcript/shimmer_runtime.zig");
const surface_frame = @import("footer/surface_frame.zig");
const surface_invalidation = @import("footer/surface_invalidation.zig");
const interaction_state = @import("footer/interaction_state.zig");
const render_input = @import("footer/render_input.zig");
const footer_viewport = @import("footer/viewport.zig");
const selection_motion = @import("footer/selection_motion.zig");
const transcript_viewer = @import("footer/transcript_viewer_presentation.zig");
const daemon_footer = @import("daemon_footer.zig");
const daemon_input = @import("daemon_input.zig");
const daemon_surfaces = @import("daemon_surfaces.zig");
const question_ui = @import("footer/question_ui.zig");
const question_prompt = @import("../core/agent/question_prompt.zig");

const tsp_bridge = @import("tsp/app_bridge.zig");
const client_store = @import("../client/store.zig");
const blob_fetch = @import("../client/blob_fetch.zig");
const subagent_detail = @import("../core/subagent/detail_view.zig");
const payload_compression = @import("transcript/payload_compression.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub const VisualEpochResetTrigger = enum {
    native_clear_probe,
    ctrl_l,
};

/// Terminal rows reserved below the transcript; matches the bootstrap.
const footer_rows: u16 = 4;
const resize_debounce_ms: i64 = 100;
/// Minimum interval between frames whose only reason is streamed text.
pub const stream_frame_budget_ms: i64 = 16;

/// Motion deadlines come from the committed frame, not provider traffic.
/// In particular, a settled marker must get its final resting frame after
/// the root stops publishing events.
fn schedule_presentation_wake(requests: *render_request.RenderRequestState, schedule: *event_loop.WakeSchedule, now_awake_ms: i64, now_ms: i64) void {
    if (requests.requestAnimationDue(now_awake_ms, requests.loops_visible)) {
        schedule.wakeNow();
    } else if (requests.nextAnimationDeadline(requests.loops_visible)) |deadline| {
        schedule.dueAt(deadline, now_awake_ms);
    }
    if (requests.requestLabelRefreshDue(now_ms)) {
        schedule.wakeNow();
    } else if (requests.nextLabelRefreshDeadline()) |deadline| {
        schedule.dueAt(deadline, now_ms);
    }
}

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------

const BlockKind = enum {
    user,
    assistant,
    tool,
    command_output,
    diff,
    notice,
    question_resolution,
    code_action,
    subagent,
    turn_summary,
    checklist,
    context,
    welcome,
    visual,
    unknown,

    fn parse(kind: []const u8) BlockKind {
        inline for (std.meta.fields(BlockKind)) |tag| {
            if (std.mem.eql(u8, kind, tag.name)) return @enumFromInt(tag.value);
        }
        return .unknown;
    }
};

const ToolPhase = enum { none, started, settled };

/// Projection cursor of one host block. Identity is the opaque block id;
/// the entry id is assigned by the transcript engine when first projected.
const BlockState = struct {
    kind: BlockKind,
    /// First transcript entry this block produced; null while deferred
    /// (queued user prompts) or for blocks that never render (context).
    entry_id: ?u32 = null,
    /// The block has been projected (even when it produced no entry).
    projected: bool = false,
    /// Bytes of `text` / `output` already handed to the engine.
    text_len: usize = 0,
    output_len: usize = 0,
    command_offset: u64 = 0,
    output_elided: u64 = 0,
    streaming: bool = false,
    tool_phase: ToolPhase = .none,
    /// Fingerprint of non-incremental fields; a change forces a rebuild.
    fingerprint: u64 = 0,
    markdown: ?*assistant_presentation.MarkdownProcessor = null,

    fn deinit(self: *BlockState, alloc: Allocator) void {
        if (self.markdown) |processor| {
            processor.deinit(alloc);
            alloc.destroy(processor);
        }
        self.* = undefined;
    }
};

/// A notice authored by this client. It survives host rebuilds and is
/// replayed after the host block it followed when it was raised.
const LocalNotice = struct {
    topic: []u8,
    tone: types.NoticeTone,
    body: []u8,
    /// Host block the notice followed; null before any host block.
    anchor: ?[]u8,
    /// Shown inline; hidden notices remain in the Ctrl+O transcript only.
    inline_visible: bool = true,
    /// An inline notice anchored to an open assistant block waits for its end.
    pending: bool = false,
    /// Deferred preview rows borrow the body unless controls need escaping.
    preview_rows: usize = 0,
    safe_preview: ?[]u8 = null,
    /// Written before a Ctrl+L clear; a rebuild keeps it out of the view.
    cleared: bool = false,

    fn preview_body(self: *const LocalNotice) []const u8 {
        return self.safe_preview orelse std.mem.trim(u8, self.body, "\r\n");
    }

    fn prepare_preview(self: *LocalNotice, alloc: Allocator) !void {
        if (self.preview_rows != 0) return;
        const body = self.preview_body();
        if (body.len == 0) return;
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |line| {
            if (text_utils.isTerminalSafe(std.mem.trimEnd(u8, line, "\r"))) continue;
            var safe: std.Io.Writer.Allocating = .init(alloc);
            defer safe.deinit();
            lines.reset();
            while (lines.next()) |raw| {
                var encoded = try text_utils.encodeTerminalSafePlainInline(alloc, std.mem.trimEnd(u8, raw, "\r"), 512);
                defer encoded.deinit(alloc);
                if (safe.written().len != 0) try safe.writer.writeByte('\n');
                try safe.writer.writeAll(encoded.bytes);
            }
            self.safe_preview = try safe.toOwnedSlice();
            break;
        }
        const preview = self.preview_body();
        self.preview_rows = if (preview.len == 0) 0 else std.mem.count(u8, preview, "\n") + 1;
    }

    fn deinit(self: *LocalNotice, alloc: Allocator) void {
        alloc.free(self.topic);
        alloc.free(self.body);
        if (self.anchor) |anchor| alloc.free(anchor);
        if (self.safe_preview) |preview| alloc.free(preview);
        self.* = undefined;
    }
};

const DiffRecord = struct {
    id: u32,
    full: ?[]u8 = null,
    compressed_full: ?payload_compression.CompressedBytes = null,
    turn: u64,
    call_id: ?[]u8,

    fn init(alloc: Allocator, id: u32, full: []u8, turn: u64, call_id: ?[]u8) !DiffRecord {
        if (try payload_compression.CompressedBytes.compress(alloc, full)) |compressed| {
            alloc.free(full);
            return .{
                .id = id,
                .compressed_full = compressed,
                .turn = turn,
                .call_id = call_id,
            };
        }
        return .{
            .id = id,
            .full = full,
            .turn = turn,
            .call_id = call_id,
        };
    }

    fn deinit(self: *DiffRecord, alloc: Allocator) void {
        if (self.full) |text| alloc.free(text);
        if (self.compressed_full) |*compressed| compressed.deinit(alloc);
        if (self.call_id) |call| alloc.free(call);
        self.* = undefined;
    }
};

/// Block ids are session-local, including inside a child conversation.
const DetailKey = struct {
    session_id: []const u8,
    block_id: []const u8,
};

const DetailKeyContext = struct {
    pub fn hash(_: @This(), key: DetailKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&key.session_id.len));
        hasher.update(key.session_id);
        hasher.update(key.block_id);
        return hasher.final();
    }

    pub fn eql(_: @This(), a: DetailKey, b: DetailKey) bool {
        return std.mem.eql(u8, a.session_id, b.session_id) and std.mem.eql(u8, a.block_id, b.block_id);
    }
};

/// App resolves every BlobRef before handing these exact UTF-8 fields over.
const ToolDetail = struct {
    output: ?[]u8 = null,
    compressed_output: ?payload_compression.CompressedBytes = null,
    raw_input: ?[]u8 = null,
    compressed_raw_input: ?payload_compression.CompressedBytes = null,
    raw_result: ?[]u8 = null,
    compressed_raw_result: ?payload_compression.CompressedBytes = null,
    /// Child state of a root subagent call, as of this response.
    subagent: ?subagent_detail.ChildActivity = null,
    /// The host could not read the saved result; outputs are its preview.
    result_unavailable: bool = false,
    loaded: bool = false,
    inflight: bool = false,
    settled: bool = false,
    last_used: u64 = 0,

    fn retained_bytes(self: *const ToolDetail) usize {
        var total: usize = 0;
        if (self.output) |text| total += text.len;
        if (self.compressed_output) |compressed| total += compressed.data.len;
        if (self.raw_input) |text| total += text.len;
        if (self.compressed_raw_input) |compressed| total += compressed.data.len;
        if (self.raw_result) |text| total += text.len;
        if (self.compressed_raw_result) |compressed| total += compressed.data.len;
        if (self.subagent) |activity| {
            for (activity.calls) |row| total += row.label.len;
            if (activity.answer) |text| total += text.len;
        }
        return total;
    }

    fn deinit(self: *ToolDetail, alloc: Allocator) void {
        if (self.output) |text| alloc.free(text);
        if (self.compressed_output) |*compressed| compressed.deinit(alloc);
        if (self.raw_input) |text| alloc.free(text);
        if (self.compressed_raw_input) |*compressed| compressed.deinit(alloc);
        if (self.raw_result) |text| alloc.free(text);
        if (self.compressed_raw_result) |*compressed| compressed.deinit(alloc);
        if (self.subagent) |*activity| activity.deinit(alloc);
        self.* = .{};
    }

    fn store_field(alloc: Allocator, text: []const u8, plain_slot: *?[]u8, compressed_slot: *?payload_compression.CompressedBytes) !void {
        if (try payload_compression.CompressedBytes.compress(alloc, text)) |compressed| {
            compressed_slot.* = compressed;
        } else {
            plain_slot.* = try alloc.dupe(u8, text);
        }
    }

    fn load_field(alloc: Allocator, plain: ?[]const u8, compressed: ?payload_compression.CompressedBytes) !?payload_compression.BorrowedOrOwned {
        if (plain) |text| return .{ .bytes = text, .owned = false };
        if (compressed) |value| return .{ .bytes = try value.decompress(alloc), .owned = true };
        return null;
    }

    fn load_raw_input(self: *const ToolDetail, alloc: Allocator) !?payload_compression.BorrowedOrOwned {
        return load_field(alloc, self.raw_input, self.compressed_raw_input);
    }

    fn load_output_or_result(self: *const ToolDetail, alloc: Allocator) !?payload_compression.BorrowedOrOwned {
        // raw_result retains the original result even when output is a
        // distinct, model-facing presentation of that result.
        if (try load_field(alloc, self.raw_result, self.compressed_raw_result)) |loaded| return loaded;
        return load_field(alloc, self.output, self.compressed_output);
    }

    fn from_wire(alloc: Allocator, result: Value) !ToolDetail {
        inline for (.{ "output_blob", "raw_input_blob", "raw_result_blob" }) |name| {
            if (field(result, name)) |blob| if (blob != .null) return error.DetailBlobNotMaterialized;
        }
        var detail: ToolDetail = .{ .loaded = true };
        errdefer detail.deinit(alloc);
        if (string(field(result, "output"))) |text| try store_field(alloc, text, &detail.output, &detail.compressed_output);
        if (string(field(result, "raw_input"))) |text| try store_field(alloc, text, &detail.raw_input, &detail.compressed_raw_input);
        if (string(field(result, "raw_result"))) |text| try store_field(alloc, text, &detail.raw_result, &detail.compressed_raw_result);
        detail.result_unavailable = boolean(field(result, "raw_result_unavailable")) orelse false;
        if (field(result, "subagent")) |activity| if (activity == .object) {
            detail.subagent = try child_activity_from_wire(alloc, activity);
        };
        return detail;
    }
};

fn child_activity_from_wire(alloc: Allocator, value: Value) !subagent_detail.ChildActivity {
    var activity: subagent_detail.ChildActivity = .{
        .running = boolean(field(value, "running")) orelse false,
        .omitted_calls = unsigned(field(value, "omitted_calls")) orelse 0,
        .settled = if (string(field(value, "settled"))) |name| std.meta.stringToEnum(tool_presentation.SubagentRowState, name) else null,
        .user_cancelled = boolean(field(value, "user_cancelled")) orelse false,
    };
    errdefer activity.deinit(alloc);
    const calls = array(field(value, "calls"));
    if (calls.len > 0) {
        const rows = try alloc.alloc(subagent_detail.CallRow, calls.len);
        var filled: usize = 0;
        errdefer {
            for (rows[0..filled]) |row| alloc.free(row.label);
            alloc.free(rows);
        }
        for (calls) |call| {
            rows[filled] = .{
                .label = try alloc.dupe(u8, string(field(call, "label")) orelse ""),
                .state = std.meta.stringToEnum(subagent_detail.CallState, string(field(call, "state")) orelse "") orelse .completed,
            };
            filled += 1;
        }
        activity.calls = rows;
    }
    if (string(field(value, "answer"))) |text| activity.answer = try alloc.dupe(u8, text);
    return activity;
}

fn clone_child_activity(alloc: Allocator, source: subagent_detail.ChildActivity) !subagent_detail.ChildActivity {
    var copy = source;
    copy.calls = &.{};
    copy.answer = null;
    errdefer copy.deinit(alloc);
    if (source.calls.len > 0) {
        const rows = try alloc.alloc(subagent_detail.CallRow, source.calls.len);
        var filled: usize = 0;
        errdefer {
            for (rows[0..filled]) |row| alloc.free(row.label);
            alloc.free(rows);
        }
        for (source.calls) |row| {
            rows[filled] = .{ .label = try alloc.dupe(u8, row.label), .state = row.state, .locale = row.locale };
            filled += 1;
        }
        copy.calls = rows;
    }
    if (source.answer) |text| copy.answer = try alloc.dupe(u8, text);
    return copy;
}

/// Adapt the wire child identity to the engine's selectable conversation row.
fn child_row_arguments(alloc: Allocator, block: Value) ![]u8 {
    return std.json.Stringify.valueAlloc(alloc, .{
        .action = if (string(field(block, "name")) != null) "message" else "run",
        .agent = string(field(block, "name")),
        .message = string(field(block, "title")),
        .task = string(field(block, "title")),
    }, .{ .emit_null_optional_fields = false });
}

const DetailTarget = union(enum) {
    none,
    /// Root background turn fetched through its authorized snapshot/subscription.
    background: []u8,
    /// Child session fetched through `_reirin/session/child_snapshot`.
    child: []u8,

    fn deinit(self: *DetailTarget, alloc: Allocator) void {
        switch (self.*) {
            .none => {},
            .background, .child => |id| alloc.free(id),
        }
        self.* = .none;
    }
};

/// The parent call behind an open child view, kept as main's view kept it:
/// its `agent N`/name identity, and the call whose host child activity
/// supplies the view's state and in-progress calls.
const ChildCall = struct {
    root_turn_id: u64,
    call_id: []u8,
    name: []u8,

    fn init(alloc: Allocator, locale: i18n.Locale, shell: *const transcript_runtime.TranscriptRuntime, selected: transcript_runtime.TranscriptRuntime.SelectedSubagent) !ChildCall {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const loaded_args = try selected.loadArguments(arena.allocator());
        const request = if (loaded_args) |args| try subagent_detail.parseRequest(arena.allocator(), args.bytes) else null;
        var name_buf: [32]u8 = undefined;
        const name = tool_presentation.subagentDisplayName(&name_buf, locale, if (request) |value| value.agent else null, shell.anonymousSubagentOrdinal(selected.entry_id));
        const owned_name = try alloc.dupe(u8, name);
        errdefer alloc.free(owned_name);
        return .{ .root_turn_id = selected.root_turn_id, .call_id = try alloc.dupe(u8, selected.call_id), .name = owned_name };
    }

    fn deinit(self: *ChildCall, alloc: Allocator) void {
        alloc.free(self.call_id);
        alloc.free(self.name);
        self.* = undefined;
    }
};

const PendingCancel = union(enum) {
    none,
    background: []u8,
    /// `name` is main's `agent N`/agent display name for the confirmation.
    child: struct { session_id: []u8, child_id: []u8, name: []u8 },

    fn deinit(self: *PendingCancel, alloc: Allocator) void {
        switch (self.*) {
            .none => {},
            .background => |id| alloc.free(id),
            .child => |child| {
                alloc.free(child.session_id);
                alloc.free(child.child_id);
                alloc.free(child.name);
            },
        }
        self.* = .none;
    }
};

pub const State = struct {
    footer: daemon_footer.State = .{},
    /// Local intent identity whose pending card reached a committed frame.
    pending_submission_frame_id: ?u64 = null,
    /// Opaque block id -> projection cursor. Keys are owned.
    blocks: std.StringHashMapUnmanaged(BlockState) = .empty,
    /// Projected host block ids in transcript order; borrow map keys.
    order: std.ArrayList([]const u8) = .empty,
    /// Only a committed interrupted attempt forces a new assistant response.
    assistant_attempt_boundary: bool = false,
    /// Whether any user turn has already been projected into the transcript.
    has_user_turn: bool = false,
    /// Opaque turn id -> local engine turn number (lifecycle identity only).
    turns: std.StringHashMapUnmanaged(u64) = .empty,
    next_turn: u64 = 1,
    /// Detached/background presentation never advances the inline watermark.
    detail_turns: std.StringHashMapUnmanaged(u64) = .empty,
    next_detail_turn: u64 = 1,
    /// Opaque child id -> child session id from subagent blocks. Both owned.
    child_sessions: std.StringHashMapUnmanaged([]u8) = .empty,
    notices: std.ArrayList(LocalNotice) = .empty,
    pending_local_rows: usize = 0,
    diffs: std.ArrayList(DiffRecord) = .empty,
    diff_decode_id: ?u32 = null,
    diff_decode_buf: ?[]u8 = null,
    next_diff_id: u32 = 1,
    /// Lazy authoritative detail keyed by session and block. All bytes owned.
    details: std.HashMapUnmanaged(DetailKey, ToolDetail, DetailKeyContext, 80) = .empty,
    detail_clock: u64 = 0,
    /// Per-target flags set when `request_details_for` deferred uncached blocks due to concurrency bounds.
    root_details_throttled: bool = false,
    child_details_throttled: bool = false,
    background_details_throttled: bool = false,
    detail_target: DetailTarget = .none,
    /// Snapshot of the open child view, retained for live replacement.
    child_snapshot: ?std.json.Parsed(Value) = null,
    child_call: ?ChildCall = null,
    background_store: ?client_store.BackgroundStore = null,
    background_events: std.ArrayList(Value) = .empty,
    background_event_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    /// Exhausted once the in-flight detail buffered too much; it then refetches.
    background_budget: blob_fetch.EventBudget = .{},
    detail_inflight: bool = false,
    pending_cancel: PendingCancel = .none,
    progress_focus: progress_panel_focus.State = .{},
    /// Wire `progress` projected into the panel engine's snapshot.
    progress: progress_graph.Snapshot = .{},
    progress_generation: u64 = 0,
    /// Host block ids already projected into the open background view.
    rebuild_pending: bool = false,
    /// True while `rebuild` is replaying a full session snapshot.
    rebuilding: bool = false,
    /// The pending rebuild installs another session's projection.
    session_changed: bool = false,
    /// A terminal summary and its following blocks wait behind paced answer
    /// bytes; the store remains authoritative and owns those deferred blocks.
    deferred_terminal_blocks: bool = false,
    /// Snapshot index of the held summary. Every snapshot change syncs from
    /// the first block, so a resume continues here instead of rescanning
    /// the history it already projected.
    deferred_block_index: usize = 0,
    /// Paced answer bytes emitted since the last committed transcript frame;
    /// the turn summary waits until they have painted.
    assistant_bytes_unpainted: bool = false,
    /// An auth notice skipped while a pending card owns its presentation.
    pending_notices_deferred: bool = false,
    launch_header_visible: bool = false,
    /// Host blocks a visual clear hid. A rebuild re-projects them hidden so
    /// the clear stays durable, as main's display epoch does. Keys owned.
    cleared_blocks: std.StringHashMapUnmanaged(void) = .empty,
    /// Local number of the newest host turn opened as a transcript turn;
    /// a later number starts main's next `Turn N` ordinal.
    transcript_turn: u64 = 0,

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.footer.deinit(alloc);
        self.clear_blocks(alloc);
        self.blocks.deinit(alloc);
        self.order.deinit(alloc);
        self.clear_turns(alloc);
        self.turns.deinit(alloc);
        var detail_turns = self.detail_turns.iterator();
        while (detail_turns.next()) |entry| alloc.free(entry.key_ptr.*);
        self.detail_turns.deinit(alloc);
        var children = self.child_sessions.iterator();
        while (children.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            alloc.free(entry.value_ptr.*);
        }
        self.child_sessions.deinit(alloc);
        for (self.notices.items) |*notice| notice.deinit(alloc);
        self.notices.deinit(alloc);
        for (self.diffs.items) |*record| record.deinit(alloc);
        self.diffs.deinit(alloc);
        if (self.diff_decode_buf) |buf| alloc.free(buf);
        self.diff_decode_buf = null;
        self.diff_decode_id = null;
        var details = self.details.iterator();
        while (details.next()) |entry| {
            alloc.free(entry.key_ptr.session_id);
            alloc.free(entry.key_ptr.block_id);
            entry.value_ptr.deinit(alloc);
        }
        self.details.deinit(alloc);
        self.detail_target.deinit(alloc);
        if (self.child_snapshot) |*parsed| parsed.deinit();
        if (self.child_call) |*call| call.deinit(alloc);
        if (self.background_store) |*store| store.deinit();
        self.background_events.deinit(alloc);
        self.background_event_arena.deinit();
        self.pending_cancel.deinit(alloc);
        self.progress.deinit(alloc);
        var cleared = self.cleared_blocks.keyIterator();
        while (cleared.next()) |key| alloc.free(key.*);
        self.cleared_blocks.deinit(alloc);
        self.* = undefined;
    }

    const max_retained_collection_capacity: usize = 64;

    fn clear_blocks(self: *State, alloc: Allocator) void {
        var iterator = self.blocks.iterator();
        while (iterator.next()) |entry| {
            entry.value_ptr.deinit(alloc);
            alloc.free(entry.key_ptr.*);
        }
        if (self.blocks.capacity() > max_retained_collection_capacity) {
            self.blocks.clearAndFree(alloc);
        } else {
            self.blocks.clearRetainingCapacity();
        }
        if (self.order.capacity > max_retained_collection_capacity) {
            self.order.clearAndFree(alloc);
        } else {
            self.order.clearRetainingCapacity();
        }
        self.assistant_attempt_boundary = false;
        self.has_user_turn = false;
        for (self.diffs.items) |*record| record.deinit(alloc);
        if (self.diffs.capacity > max_retained_collection_capacity) {
            self.diffs.clearAndFree(alloc);
        } else {
            self.diffs.clearRetainingCapacity();
        }
        if (self.diff_decode_buf) |buf| {
            alloc.free(buf);
            self.diff_decode_buf = null;
        }
        self.diff_decode_id = null;
    }

    fn clear_turns(self: *State, alloc: Allocator) void {
        var iterator = self.turns.iterator();
        while (iterator.next()) |entry| alloc.free(entry.key_ptr.*);
        if (self.turns.capacity() > max_retained_collection_capacity) {
            self.turns.clearAndFree(alloc);
        } else {
            self.turns.clearRetainingCapacity();
        }
    }

    /// Engine turn number for an opaque turn id, stable for the process.
    fn turn_number(self: *State, alloc: Allocator, turn_id: ?[]const u8) !u64 {
        const id = turn_id orelse return 0;
        if (self.turns.get(id)) |number| return number;
        const owned = try alloc.dupe(u8, id);
        errdefer alloc.free(owned);
        try self.turns.put(alloc, owned, self.next_turn);
        self.next_turn += 1;
        return self.next_turn - 1;
    }

    fn detail_turn_number(self: *State, alloc: Allocator, turn_id: ?[]const u8) !u64 {
        const id = turn_id orelse return 0;
        if (self.detail_turns.get(id)) |number| return number;
        const owned = try alloc.dupe(u8, id);
        errdefer alloc.free(owned);
        try self.detail_turns.put(alloc, owned, self.next_detail_turn);
        self.next_detail_turn += 1;
        return self.next_detail_turn - 1;
    }

    fn full_diff(self: *State, alloc: Allocator, id: u32) ?[]const u8 {
        for (self.diffs.items) |record| {
            if (record.id != id) continue;
            if (record.full) |text| return text;
            if (record.compressed_full) |compressed| {
                if (self.diff_decode_id == id) {
                    if (self.diff_decode_buf) |buf| return buf;
                }
                const decoded = compressed.decompress(alloc) catch return null;
                if (self.diff_decode_buf) |old| alloc.free(old);
                self.diff_decode_buf = decoded;
                self.diff_decode_id = id;
                return decoded;
            }
            return null;
        }
        return null;
    }
};

// ---------------------------------------------------------------------------
// JSON helpers
// ---------------------------------------------------------------------------

fn field(value: Value, key: []const u8) ?Value {
    return if (value == .object) value.object.get(key) else null;
}

fn string(value: ?Value) ?[]const u8 {
    const present = value orelse return null;
    return if (present == .string) present.string else null;
}

fn boolean(value: ?Value) ?bool {
    const present = value orelse return null;
    return if (present == .bool) present.bool else null;
}

fn unsigned(value: ?Value) ?u64 {
    const present = value orelse return null;
    return switch (present) {
        .integer => |number| std.math.cast(u64, number),
        .float => |number| if (number >= 0) @intFromFloat(number) else null,
        .number_string => |number| std.fmt.parseInt(u64, number, 10) catch null,
        else => null,
    };
}

fn command_elision(alloc: Allocator, locale: i18n.Locale, bytes: u64) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll(ui_render.dim_style);
    try i18n.ui_transcript.format(&out.writer, locale, .output_elided, .{bytes});
    try out.writer.writeAll(ui_render.reset_style);
    return out.toOwnedSlice();
}

fn signed(value: ?Value) ?i64 {
    const present = value orelse return null;
    return switch (present) {
        .integer => |number| number,
        .number_string => |number| std.fmt.parseInt(i64, number, 10) catch null,
        else => null,
    };
}

fn array(value: ?Value) []const Value {
    const present = value orelse return &.{};
    return if (present == .array) present.array.items else &.{};
}

fn eql(a: ?[]const u8, b: []const u8) bool {
    return if (a) |value| std.mem.eql(u8, value, b) else false;
}

/// Copies a UTF-8 prefix that fits a fixed node buffer.
fn copy_bounded(buf: anytype, len: *u8, text: []const u8) void {
    const capacity = @min(buf.len, std.math.maxInt(u8));
    const prefix = text_utils.utf8PrefixByBytes(text, capacity);
    @memcpy(buf[0..prefix.len], prefix);
    len.* = @intCast(prefix.len);
}

fn wire_notice(block: Value) types.SemanticNotice {
    return .{
        .topic = string(field(block, "code")) orelse "reirin",
        .tone = tone_for_level(string(field(block, "level")) orelse "info"),
        .body = .{ .literal = string(field(block, "text")) orelse "" },
        .visibility = std.meta.stringToEnum(types.NoticeVisibility, string(field(block, "visibility")) orelse "") orelse .compact_and_full,
    };
}

const PlanReport = struct { diagram: ?[]const u8 = null, outline: []const u8 };

/// Splits a `plan_report` notice text into its leading ```mermaid fence body
/// and the outline after it. Text without that fence is all outline.
fn split_plan_report(text: []const u8) PlanReport {
    const open = "```mermaid\n";
    const trimmed = std.mem.trimStart(u8, text, "\r\n");
    if (!std.mem.startsWith(u8, trimmed, open)) return .{ .outline = std.mem.trim(u8, text, "\r\n") };
    const body = trimmed[open.len..];
    const close = std.mem.find(u8, body, "\n```") orelse return .{ .outline = std.mem.trim(u8, text, "\r\n") };
    const rest = body[close + "\n```".len ..];
    return .{ .diagram = body[0 .. close + 1], .outline = std.mem.trim(u8, rest, "\r\n") };
}

test "plan notices split into the mermaid diagram and the outline" {
    const plan = split_plan_report("```mermaid\nflowchart TD\n  a --> b\n```\n\nGoal: ship\n- a\n");
    try std.testing.expectEqualStrings("flowchart TD\n  a --> b\n", plan.diagram.?);
    try std.testing.expectEqualStrings("Goal: ship\n- a", plan.outline);
    const plain = split_plan_report("Goal: ship\n");
    try std.testing.expect(plain.diagram == null);
    try std.testing.expectEqualStrings("Goal: ship", plain.outline);
}

fn tool_outcome(block: Value) ?types.ToolOutcomeKind {
    if (string(field(block, "outcome"))) |outcome| return std.meta.stringToEnum(types.ToolOutcomeKind, outcome);
    const status = string(field(block, "status")) orelse "pending";
    if (std.mem.eql(u8, status, "completed")) return .completed;
    if (std.mem.eql(u8, status, "failed")) return .failed;
    if (std.mem.eql(u8, status, "held")) return .deferred;
    return null;
}

fn project_cancellation(shell: *transcript_runtime.TranscriptRuntime, alloc: Allocator, metrics: *types.Metrics, turn_id: ?u64) !?u32 {
    if (turn_id) |turn| {
        for (shell.tool_details.items) |detail| {
            const id = detail.lifecycle_id orelse continue;
            if (id.turn_id == turn and detail.outcome == .cancelled) return null;
        }
        if (shell.lifecycle_state.focusedRecord()) |focused| {
            if (focused.id.turn_id == turn and try shell.presentActiveToolCancellation(alloc)) return null;
        }
    }
    try shell.writeTurnCancellation(alloc, metrics, true);
    return shell.replaceableEntryId();
}

fn child_outcome(state: []const u8) ?types.ToolOutcomeKind {
    if (std.mem.eql(u8, state, "completed")) return .completed;
    if (std.mem.eql(u8, state, "failed")) return .failed;
    if (std.mem.eql(u8, state, "cancelled") or std.mem.eql(u8, state, "interrupted")) return .cancelled;
    return null;
}

/// The host owns wording. Raw argument detail is never needed to paint a row.
fn tool_status_text(alloc: Allocator, block: Value) ![]u8 {
    const presentation = field(block, "presentation");
    const title = string(field(presentation orelse block, "title")) orelse string(field(block, "name")) orelse "";
    const summary = if (presentation) |value| string(field(value, "summary")) orelse "" else string(field(block, "args_summary")) orelse "";
    const gap = if (eql(string(field(block, "name")), "subagent")) "  " else " ";
    if (presentation) |value| if (field(value, "subagent")) |child| {
        const outcome = string(field(child, "outcome")) orelse "running";
        const state: tool_presentation.SubagentRowState = if (std.mem.eql(u8, outcome, "running")) .running else if (std.mem.eql(u8, outcome, "cancelled")) .cancelled else if (std.mem.eql(u8, outcome, "failed") or std.mem.eql(u8, outcome, "not_executed")) .failed else .done;
        return std.fmt.allocPrint(alloc, "● {s} {s}{s}{s}", .{ state.glyph(), title, if (summary.len > 0) "  " else "", summary });
    };
    if (summary.len > 0 and !std.mem.eql(u8, summary, title)) return std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ title, gap, summary });
    return alloc.dupe(u8, title);
}

fn tool_command(block: Value) ?[]const u8 {
    return string(field(field(block, "presentation") orelse return null, "command"));
}

/// A shell `run` the host presents with its command. Its arguments arrive
/// only with lazy detail, so this is the projection-time captured mark; a
/// tty run never streams captured output, so the mark is inert for it.
fn captured_shell_run(block: Value) bool {
    return eql(string(field(block, "name")), "shell") and
        eql(string(field(field(block, "presentation") orelse return false, "terminal_action")), "run");
}

fn tool_reflow_command(block: Value) ?[]const u8 {
    // Failed process labels are complete host wording (for example, Exited 7),
    // not an action prefix onto which the launch command should be appended.
    if (types.CommandProcessPresentation.displayed(wire_process(block)) != null) return null;
    return tool_command(block);
}

fn tool_title(block: Value) []const u8 {
    return string(field(field(block, "presentation") orelse block, "title")) orelse string(field(block, "name")) orelse "";
}

fn wire_presentation_group(block: Value, id: types.ToolLifecycleId) ?types.ToolPresentationGroupId {
    const group = field(block, "presentation_group_id") orelse return null;
    return .{ .turn_id = id.turn_id, .anchor_step_id = unsigned(field(group, "anchor_step_id")) orelse return null };
}

fn wire_activity_kind(block: Value) types.ToolActivityKind {
    if (field(block, "presentation")) |presentation| {
        if (string(field(presentation, "activity_kind"))) |kind| {
            if (std.meta.stringToEnum(types.ToolActivityKind, kind)) |value| return value;
        }
    }
    return activity_kind(string(field(block, "tool_kind")), string(field(block, "name")) orelse "tool");
}

fn wire_process(block: Value) ?types.CommandProcessPresentation {
    const presentation = field(block, "presentation") orelse return null;
    const process = field(presentation, "process") orelse return null;
    const kind = string(field(process, "kind")) orelse return null;
    if (eql(kind, "exit_code")) return .{ .exit_code = signed(field(process, "code")) orelse return null };
    if (eql(kind, "signal")) return .{ .signal = std.math.cast(u32, unsigned(field(process, "code")) orelse return null) orelse return null };
    if (eql(kind, "timed_out")) return .timed_out;
    if (eql(kind, "output_capture_failed")) return .output_capture_failed;
    return null;
}

fn wire_subagent_result(block: Value) types.SubagentResult {
    const presentation = field(block, "presentation") orelse return .settled;
    const child = field(presentation, "subagent") orelse return .settled;
    return if (eql(string(field(child, "outcome")), "background")) .pending else .settled;
}

fn tool_times_from_wire(block: Value) struct { created_at_ms: i64, settled_at_ms: i64 } {
    const started = signed(field(block, "created_at_ms")) orelse 0;
    const settled = if (unsigned(field(block, "duration_ms"))) |duration|
        started +| @as(i64, @intCast(@min(duration, std.math.maxInt(i64))))
    else
        0;
    return .{ .created_at_ms = started, .settled_at_ms = settled };
}

fn wire_tool_times(shell: *transcript_runtime.TranscriptRuntime, entry_id: u32, block: Value) void {
    const detail = shell.toolDetailForEntry(entry_id) orelse return;
    // These records belong to the shell; the accessor intentionally lends a
    // const view to general renderers, while this adapter owns projection.
    const projected = @constCast(detail);
    const times = tool_times_from_wire(block);
    projected.created_at_ms = times.created_at_ms;
    projected.settled_at_ms = times.settled_at_ms;
}

test "daemon tool wording uses semantic terminal and child receipts without raw arguments" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { wire: []const u8, expected: []const u8 }{
        .{ .wire = "{\"name\":\"shell\",\"title\":\"Running\",\"args_summary\":\"DO_NOT_RENDER_JSON\",\"presentation\":{\"title\":\"Observed\",\"summary\":\"sleep 2\",\"terminal_action\":\"interact\",\"command\":\"sleep 2\"}}", .expected = "Observed sleep 2" },
        .{ .wire = "{\"name\":\"subagent\",\"presentation\":{\"title\":\"reviewer\",\"summary\":\"Review config  started in background\",\"subagent\":{\"name\":\"reviewer\",\"action\":\"message\",\"outcome\":\"background\"}}}", .expected = "● ✓ reviewer  Review config  started in background" },
        .{ .wire = "{\"name\":\"read_file\",\"title\":\"Read\",\"args_summary\":\"notes.txt\"}", .expected = "Read notes.txt" },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(Value, alloc, case.wire, .{});
        defer parsed.deinit();
        const text = try tool_status_text(alloc, parsed.value);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.expected, text);
        if (field(field(parsed.value, "presentation") orelse parsed.value, "subagent") != null) {
            const composed = try transcript_runtime.formatHistoricalToolStatusLine(alloc, .en, .completed, text);
            defer alloc.free(composed);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, composed, "✓"));
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, composed, "●"));
            try std.testing.expect(std.mem.find(u8, composed, "reviewer  Review config  started in background") != null);
        }
    }
}

fn turn_summary_of(block: Value) types.TurnSummary {
    const usage = field(block, "usage") orelse Value.null;
    const elapsed = unsigned(field(block, "elapsed_ms")) orelse 0;
    const completed = signed(field(block, "created_at_ms")) orelse 0;
    return .{
        .started_at_ms = if (completed > 0) completed -| @as(i64, @intCast(@min(elapsed, std.math.maxInt(i64)))) else 0,
        .completed_at_ms = completed,
        .turn_duration_ms = elapsed,
        .token_progress = .{
            .input_tokens = unsigned(field(usage, "input_tokens")) orelse 0,
            .output_tokens = unsigned(field(usage, "output_tokens")) orelse 0,
            .input_exact = boolean(field(usage, "input_exact")) orelse false,
            .output_exact = field(usage, "output_tokens") != null,
            .cache_read_tokens = unsigned(field(usage, "cache_read_tokens")),
            .cache_write_tokens = unsigned(field(usage, "cache_write_tokens")),
        },
    };
}

test "daemon turn summary preserves the submitted input estimate marker" {
    for ([_]struct { json: []const u8, expected: []const u8 }{
        .{ .json = "{\"usage\":{\"input_tokens\":8,\"output_tokens\":20,\"input_exact\":false}}", .expected = "~8 from you" },
        .{ .json = "{\"usage\":{\"input_tokens\":8,\"output_tokens\":20,\"input_exact\":true}}", .expected = "  8 from you" },
        .{ .json = "{\"usage\":{\"input_tokens\":8,\"output_tokens\":20}}", .expected = "~8 from you" },
    }) |case| {
        const parsed = try std.json.parseFromSlice(Value, std.testing.allocator, case.json, .{});
        defer parsed.deinit();
        const summary = turn_summary_of(parsed.value);
        var rendered = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer rendered.deinit();
        try @import("../core/output/activity_status.zig").appendTokenProgressSuffix(&rendered.writer, summary.token_progress, .en);
        try std.testing.expect(std.mem.find(u8, rendered.written(), case.expected) != null);
    }
}

/// The wire evidence card through the existing card notice renderer.
/// The caller owns the returned notice.
fn evidence_notice(alloc: Allocator, evidence: Value) !?types.SemanticNotice {
    return decode_evidence_notice(alloc, evidence) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            telemetry.log(.warn, "terminal", .{}, "evidence_notice_decode_failed err={s}", .{@errorName(err)});
            return null;
        },
    };
}

fn decode_evidence_notice(alloc: Allocator, evidence: Value) !?types.SemanticNotice {
    // The wire uses {kind, code}, not Zig's single-key tagged-union JSON.
    const WireCard = struct {
        commands: []const struct {
            command: []const u8,
            exit: struct { kind: std.meta.Tag(@FieldType(turn_evidence.CommandRun, "exit")), code: ?i32 = null },
            after_last_edit: bool,
        } = &.{},
        files_changed: []const []const u8 = &.{},
    };
    var parsed = try std.json.parseFromValue(WireCard, alloc, evidence, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const commands = try alloc.alloc(turn_evidence.CommandRun, parsed.value.commands.len);
    defer alloc.free(commands);
    for (parsed.value.commands, commands) |wire, *command| command.* = .{
        .command = wire.command,
        .exit = switch (wire.exit.kind) {
            .code => .{ .code = wire.exit.code orelse return error.InvalidEvidenceExit },
            .signal => .signal,
            .timeout => .timeout,
            .unknown => .unknown,
        },
        .after_last_edit = wire.after_last_edit,
    };
    return evidence_card_notice.build_card_notice(alloc, &.{
        .commands = commands,
        .files_changed = parsed.value.files_changed,
    });
}

test "daemon tool detail decodes the host's subagent child activity" {
    const alloc = std.testing.allocator;
    const value = try std.json.parseFromSlice(Value, alloc,
        \\{"raw_input":"{}","subagent":{"running":false,"calls":[{"label":"Read a.txt","state":"failed","locale":"en"}],"omitted_calls":0,"settled":"done","user_cancelled":false,"answer":"FIRST_DONE"}}
    , .{});
    defer value.deinit();
    var detail = try ToolDetail.from_wire(alloc, value.value);
    defer detail.deinit(alloc);
    var activity = try clone_child_activity(alloc, detail.subagent.?);
    defer activity.deinit(alloc);
    try std.testing.expect(!activity.running);
    try std.testing.expectEqual(@as(?tool_presentation.SubagentRowState, .done), activity.settled);
    try std.testing.expectEqualStrings("FIRST_DONE", activity.answer.?);
    try std.testing.expectEqual(@as(usize, 1), activity.calls.len);
    try std.testing.expectEqualStrings("Read a.txt", activity.calls[0].label);
    try std.testing.expectEqual(subagent_detail.CallState.failed, activity.calls[0].state);
}

test "daemon evidence notice decodes canonical command exit variants" {
    const alloc = std.testing.allocator;
    var json: std.Io.Writer.Allocating = .init(alloc);
    defer json.deinit();
    try turn_evidence.writeJson(.{ .commands = &.{
        .{ .command = "true", .exit = .{ .code = 0 }, .after_last_edit = true },
        .{ .command = "false", .exit = .{ .code = 1 }, .after_last_edit = false },
        .{ .command = "killed", .exit = .signal, .after_last_edit = true },
        .{ .command = "sleep", .exit = .timeout, .after_last_edit = true },
        .{ .command = "other", .exit = .unknown, .after_last_edit = true },
    } }, &json.writer);
    const value = try std.json.parseFromSlice(Value, alloc, json.written(), .{});
    defer value.deinit();
    const notice = (try evidence_notice(alloc, value.value)).?;
    defer types.freeSemanticNotice(alloc, notice);
    const body = try notice.body.render(alloc, .en);
    defer alloc.free(body);
    try std.testing.expectEqualStrings(
        "Turn evidence\nCommands\n" ++
            "  ✓ exit 0  true\n" ++
            "  ✗ exit 1, before last edit  false\n" ++
            "  ✗ signal  killed\n" ++
            "  ✗ timed out  sleep\n" ++
            "  ! exit unknown  other\n",
        body,
    );
}

test "daemon evidence notice skips malformed and unknown presentation exits" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "{\"commands\":[{\"command\":\"true\",\"exit\":{\"kind\":\"code\"},\"after_last_edit\":true}]}",
        "{\"commands\":[{\"command\":\"true\",\"exit\":{\"kind\":\"future\"},\"after_last_edit\":true}]}",
        "{\"commands\":\"malformed\"}",
    }) |json| {
        const value = try std.json.parseFromSlice(Value, alloc, json, .{});
        defer value.deinit();
        try std.testing.expectEqual(@as(?types.SemanticNotice, null), try evidence_notice(alloc, value.value));
    }
}

/// A wire checklist as the engine's turn outline; labels borrow the block.
const ChecklistProjection = struct {
    steps: []types.TurnChecklistStep,
    keys: [][]u8,

    fn init(alloc: Allocator, block: Value) !ChecklistProjection {
        const items = array(field(block, "items"));
        const steps = try alloc.alloc(types.TurnChecklistStep, items.len);
        errdefer alloc.free(steps);
        const keys = try alloc.alloc([]u8, items.len);
        errdefer alloc.free(keys);
        var filled: usize = 0;
        errdefer for (keys[0..filled]) |key| alloc.free(key);
        for (items, steps, keys, 0..) |item, *step, *key, index| {
            key.* = try std.fmt.allocPrint(alloc, "{d}", .{index});
            filled += 1;
            step.* = .{
                .key = key.*,
                .label = string(field(item, "text")) orelse "",
                .state = std.meta.stringToEnum(types.TurnChecklistState, string(field(item, "state")) orelse "pending") orelse .pending,
            };
        }
        return .{ .steps = steps, .keys = keys };
    }

    fn value(self: *const ChecklistProjection) types.TurnChecklist {
        return .{ .goal = "", .steps = self.steps };
    }

    fn deinit(self: *ChecklistProjection, alloc: Allocator) void {
        for (self.keys) |key| alloc.free(key);
        alloc.free(self.keys);
        alloc.free(self.steps);
    }
};

/// Unknown blocks stay visible as one muted terminal-safe raw line.
fn muted_raw_line(alloc: Allocator, block: Value) ![]u8 {
    var raw = std.Io.Writer.Allocating.init(alloc);
    defer raw.deinit();
    if (string(field(block, "raw"))) |text| {
        try raw.writer.writeAll(text);
    } else {
        try std.json.Stringify.value(block, .{}, &raw.writer);
    }
    const safe = try text_utils.encodeTerminalSafeInline(alloc, raw.written(), 4096);
    defer alloc.free(safe.bytes);
    return std.fmt.allocPrint(alloc, "{s}{s}{s}\n", .{ ui_render.dim_style, safe.bytes, ui_render.reset_style });
}

/// Arrays belong to this temporary arena; text and correction strings borrow
/// the wire block until the transcript synchronously makes its owned copy.
const WireUserCard = struct {
    arena: std.heap.ArenaAllocator,
    turn: types.UserTurn,
    skill_tokens: []const input_visual_layout.SkillTokenSpan,

    fn init(alloc: Allocator, block: Value, image_field: []const u8) !WireUserCard {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        const text = string(field(block, "text")) orelse "";
        var images: std.ArrayList(types.ImageAttachment) = .empty;
        for (array(field(block, image_field)), 0..) |image, index| {
            const image_id = if (field(image, "image_id")) |value| if (value != .null)
                std.math.cast(usize, unsigned(value) orelse continue) orelse continue
            else
                index + 1 else index + 1;
            if (image_id == 0) continue;
            try images.append(a, .{ .id = image_id, .path = @constCast(string(field(image, "source_path")) orelse ""), .media_type = @constCast(string(field(image, "mime_type")) orelse "") });
        }
        var skills: std.ArrayList([]const u8) = .empty;
        for (array(field(block, "skills"))) |skill| if (skill == .string) try skills.append(a, skill.string);
        var tokens: std.ArrayList(input_visual_layout.SkillTokenSpan) = .empty;
        for (array(field(block, "skill_tokens"))) |token| {
            const start = std.math.cast(usize, unsigned(field(token, "start")) orelse continue) orelse continue;
            const end = std.math.cast(usize, unsigned(field(token, "end")) orelse continue) orelse continue;
            const name = string(field(token, "name")) orelse continue;
            const path = string(field(token, "path")) orelse continue;
            if (start >= end or end > text.len or text[start] != '$' or !std.mem.eql(u8, text[start + 1 .. end], name)) continue;
            try tokens.append(a, .{
                .raw_start = start,
                .raw_end = end,
                .name = name,
                .path = path,
                .display_source = if (string(field(token, "display_source"))) |source| std.meta.stringToEnum(skill_contract.SkillSource, source) else null,
                .owns_trailing_separator = boolean(field(token, "owns_trailing_separator")) orelse false,
            });
        }
        std.mem.sort(input_visual_layout.SkillTokenSpan, tokens.items, {}, struct {
            fn less(_: void, left: input_visual_layout.SkillTokenSpan, right: input_visual_layout.SkillTokenSpan) bool {
                return left.raw_start < right.raw_start;
            }
        }.less);
        var correction: ?types.PromptCorrection = null;
        if (field(block, "correction")) |value| if (value == .object) {
            var edits: std.ArrayList(types.PromptEdit) = .empty;
            for (array(field(value, "edits"))) |edit| try edits.append(a, .{ .from = string(field(edit, "from")) orelse "", .to = string(field(edit, "to")) orelse "" });
            correction = .{ .original = string(field(value, "original")) orelse text, .edits = edits.items };
        };
        return .{ .arena = arena, .turn = .{ .text = @constCast(text), .images = images.items, .skills = skills.items, .correction = correction }, .skill_tokens = tokens.items };
    }

    fn deinit(self: *WireUserCard) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

fn hash_json_value(hasher: *std.hash.Wyhash, value: Value) void {
    const tag: u8 = @intCast(@intFromEnum(std.meta.activeTag(value)));
    hasher.update(&.{tag});
    switch (value) {
        .string, .number_string => |text| {
            std.hash.autoHash(hasher, text.len);
            hasher.update(text);
        },
        .integer => |number| std.hash.autoHash(hasher, number),
        .float => |number| hasher.update(std.mem.asBytes(&number)),
        .bool => |flag| hasher.update(if (flag) "1" else "0"),
        .array => |items| {
            std.hash.autoHash(hasher, items.items.len);
            for (items.items) |item| hash_json_value(hasher, item);
        },
        .object => |object| {
            std.hash.autoHash(hasher, object.count());
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                std.hash.autoHash(hasher, entry.key_ptr.len);
                hasher.update(entry.key_ptr.*);
                hash_json_value(hasher, entry.value_ptr.*);
            }
        },
        .null => {},
    }
}

/// Command output only appends at a fixed elision offset, so the projected
/// suffix identifies it; hashing the whole 1 MiB tail per delta stalls input.
fn output_fingerprint(output: []const u8) u64 {
    return std.hash.Wyhash.hash(0, output[output.len -| 256..]);
}

/// Bounded O(1) prefix+suffix+length digest for append-only assistant text.
fn text_fingerprint(text: []const u8) u64 {
    var hasher = std.hash.Wyhash.init(0);
    std.hash.autoHash(&hasher, text.len);
    const head = @min(text.len, 256);
    hasher.update(text[0..head]);
    if (text.len > head) {
        const tail_start = @max(head, text.len -| 256);
        hasher.update(text[tail_start..]);
    }
    return hasher.final();
}

/// Stable hash of the fields that are rendered whole (not appended).
fn fingerprint(block: Value, kind: BlockKind) u64 {
    var hasher = std.hash.Wyhash.init(0);
    const keys: []const []const u8 = switch (kind) {
        .user => &.{ "text", "queued", "steering" },
        .assistant, .tool, .command_output, .code_action => &.{},
        .diff => &.{ "path", "patch", "status" },
        .notice => &.{ "code", "level", "text", "visibility" },
        .question_resolution => &.{"cancelled"},
        .subagent => &.{ "title", "state", "outcome" },
        .turn_summary => &.{"elapsed_ms"},
        .checklist, .context, .welcome, .visual, .unknown => &.{},
    };
    for (keys) |key| {
        if (field(block, key)) |value| switch (value) {
            .string => |text| hasher.update(text),
            .integer => |number| hasher.update(std.mem.asBytes(&number)),
            .bool => |flag| hasher.update(if (flag) "1" else "0"),
            else => hasher.update("?"),
        } else hasher.update("\x00");
    }
    if (kind == .user) {
        inline for (.{ "images", "skills", "skill_tokens", "correction" }) |key| {
            hash_json_value(&hasher, field(block, key) orelse .null);
        }
    }
    if (kind == .question_resolution) hash_json_value(&hasher, field(block, "questions") orelse .null);
    if (kind == .checklist or kind == .welcome or kind == .visual or kind == .unknown or kind == .turn_summary) {
        hash_json_value(&hasher, block);
    }
    return hasher.final();
}

/// Caller owns the shared question renderer's terminal text.
fn render_wire_question_resolution(alloc: Allocator, locale: i18n.Locale, block: Value, cols: u16) ![]u8 {
    if (boolean(field(block, "cancelled")) orelse false) {
        const prompt: question_prompt.QuestionPrompt = .{};
        const text = try question_ui.composeQuestionResolutionsText(alloc, &prompt, true, cols);
        defer text.deinit(alloc);
        return text.render(alloc, locale);
    }
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const scratch = arena.allocator();
    const questions = array(field(block, "questions"));
    const answers = try scratch.alloc(types.QuestionAnswer, questions.len);
    for (questions, answers) |question, *answer| {
        answer.* = .{
            .question = string(field(question, "prompt")) orelse "",
            .answer = blk: {
                const labels = array(field(question, "answers"));
                const other = string(field(question, "other_text"));
                if (labels.len == 0) break :blk other orelse "";
                if (labels.len == 1 and other == null) break :blk string(labels[0]) orelse "";
                const selected = try scratch.alloc([]const u8, labels.len + @as(usize, if (other != null) 1 else 0));
                for (labels, selected[0..labels.len]) |label, *text| text.* = string(label) orelse "";
                if (other) |text| selected[labels.len] = text;
                break :blk try std.mem.join(scratch, ", ", selected);
            },
        };
    }
    return question_ui.composeResolvedQuestionAnswers(alloc, answers, cols);
}

fn tone_for_level(level: []const u8) types.NoticeTone {
    if (std.mem.eql(u8, level, "warning")) return .warning;
    if (std.mem.eql(u8, level, "error")) return .@"error";
    if (std.mem.eql(u8, level, "cancel")) return .cancelled;
    if (std.mem.eql(u8, level, "success")) return .success;
    if (std.mem.eql(u8, level, "neutral")) return .neutral;
    return .information;
}

fn activity_kind(tool_kind: ?[]const u8, name: []const u8) types.ToolActivityKind {
    if (std.mem.eql(u8, name, "subagent")) return .subagent;
    if (std.mem.eql(u8, name, "visual")) return .visual;
    const kind = tool_kind orelse return .read;
    if (std.mem.eql(u8, kind, "search")) return .list;
    if (std.mem.eql(u8, kind, "fetch")) return .open;
    if (std.mem.eql(u8, kind, "edit")) return .edit;
    if (std.mem.eql(u8, kind, "execute")) return .command;
    return .read;
}

// ---------------------------------------------------------------------------
// Runtime
// ---------------------------------------------------------------------------

pub fn Runtime(comptime App: type) type {
    return struct {
        const Footer = daemon_footer.Runtime(App);
        const Input = daemon_input.Runtime(App);
        const Surfaces = daemon_surfaces.Runtime(App);

        // -- notices ------------------------------------------------------

        pub fn notice(app: *App, level: []const u8, text: []const u8) !void {
            try add_local_notice(app, "reirin", tone_for_level(level), text, true);
        }

        pub fn domain_notice(app: *App, topic: []const u8, tone: types.NoticeTone, body: []const u8) !void {
            try add_local_notice(app, topic, tone, body, true);
        }

        /// Actual `record_tape` capture status. A hidden note stays in Ctrl+O.
        pub fn recording_notice(app: *App, path: []const u8, show_inline: bool) !void {
            var out = std.Io.Writer.Allocating.init(app.alloc);
            defer out.deinit();
            try runtime_messages.Messages.format(&out.writer, app.locale, .recording_notice, .{path});
            try add_local_notice(app, "recording", .warning, out.written(), show_inline);
        }

        fn add_local_notice(app: *App, topic: []const u8, tone: types.NoticeTone, body: []const u8, inline_visible: bool) !void {
            if (comptime @hasField(App, "tsp")) {
                if (app.tsp != null and inline_visible) {
                    try tsp_bridge.Runtime(App).emitLocalNotice(app, @tagName(tone), topic, body);
                    return;
                }
            }
            var local: LocalNotice = .{
                .topic = try app.alloc.dupe(u8, topic),
                .tone = tone,
                .body = undefined,
                .anchor = null,
                .inline_visible = inline_visible,
            };
            errdefer app.alloc.free(local.topic);
            local.body = try app.alloc.dupe(u8, body);
            errdefer app.alloc.free(local.body);
            if (app.render.order.items.len > 0) {
                const order = app.render.order.items;
                var anchor = order[order.len - 1];
                if (inline_visible) {
                    // Full-only host records may follow a still-mutable reply
                    // without taking the tail of the inline transcript.
                    var index = order.len;
                    while (index > 0) {
                        index -= 1;
                        const id = order[index];
                        const state = app.render.blocks.get(id) orelse continue;
                        if (state.kind == .assistant and state.streaming) {
                            anchor = id;
                            break;
                        }
                        if (state.entry_id != null) break;
                    }
                }
                local.anchor = try app.alloc.dupe(u8, anchor);
            }
            errdefer if (local.anchor) |anchor| app.alloc.free(anchor);
            try app.render.notices.append(app.alloc, local);
            // A failed write hands the strings back to the errdefers above.
            errdefer _ = app.render.notices.pop();
            try write_local_notice(app, &app.render.notices.items[app.render.notices.items.len - 1]);
            app.shell.render_requests.request(.transcript);
        }

        fn write_local_notice(app: *App, local: *LocalNotice) !void {
            if (local.inline_visible) if (local.anchor) |id| {
                if (app.render.blocks.get(id)) |state| if (state.kind == .assistant and state.streaming) {
                    if (!local.pending) {
                        try local.prepare_preview(app.alloc);
                        local.pending = true;
                        app.render.pending_local_rows += local.preview_rows;
                    }
                    return;
                };
            };
            const semantic: types.SemanticNotice = .{
                .topic = local.topic,
                .tone = local.tone,
                .body = .{ .literal = local.body },
                .visibility = if (local.inline_visible) .compact_and_full else .full_only,
            };
            if (local.inline_visible) {
                try boundary(app);
                const first = app.shell.next_entry_id;
                _ = try app.shell.appendSemanticNotice(app.alloc, semantic);
                if (local.cleared) hide_entries_from(app, first);
            } else try app.shell.appendFullDetailRecord(app.alloc, semantic, null);
            if (local.pending) {
                local.pending = false;
                app.render.pending_local_rows -= local.preview_rows;
            }
            if (local.safe_preview) |preview| app.alloc.free(preview);
            local.safe_preview = null;
            local.preview_rows = 0;
        }

        /// Hides every entry written since `first` from the inline view;
        /// Ctrl+O keeps them, like entries a visual clear hid.
        fn hide_entries_from(app: *App, first: u32) void {
            var index = app.shell.entries.items.len;
            while (index > 0) {
                index -= 1;
                const entry = &app.shell.entries.items[index];
                if (entry.id() < first) break;
                entry.hideInline();
            }
        }

        /// Remembers what a visual clear hid, so a later rebuild from the
        /// host snapshot keeps it hidden instead of replaying it. Live rows
        /// the clear kept (running tools) and a streaming answer stay visible.
        fn remember_cleared(app: *App) !void {
            for (app.render.order.items) |id| {
                const state = app.render.blocks.get(id) orelse continue;
                if (state.entry_id == null or state.kind == .welcome or state.tool_phase == .started or state.streaming) continue;
                const entry = try app.render.cleared_blocks.getOrPut(app.alloc, id);
                if (entry.found_existing) continue;
                entry.key_ptr.* = app.alloc.dupe(u8, id) catch |err| {
                    app.render.cleared_blocks.removeByPtr(entry.key_ptr);
                    return err;
                };
            }
            for (app.render.notices.items) |*local| if (!local.pending) {
                local.cleared = true;
            };
        }

        // -- visual epoch / theme ------------------------------------------

        fn append_deferred_history(_: *anyopaque, _: *const types.FinishedPrompt) anyerror!assistant_pacer.DeferredFinishCommit {
            // Host blocks are already durable transcript; nothing is deferred.
            return .committed;
        }

        pub fn reset_visual_epoch(app: *App, trigger: VisualEpochResetTrigger) !bool {
            const welcome = try ui_render.welcomeMessage(app.alloc, app.locale);
            defer app.alloc.free(welcome);
            const committed = try app.pacer.discardDeferredPresentationForVisualEpoch(app.alloc, .{
                .ctx = app,
                .append_history = append_deferred_history,
            });
            if (!committed) {
                switch (trigger) {
                    .native_clear_probe => telemetry.log(.debug, "native_clear", .{}, "native_clear_recovery_skipped reason=history_uncommitted", .{}),
                    .ctrl_l => telemetry.log(.debug, "render", .{}, "visual_epoch_reset_skipped trigger=ctrl_l reason=history_uncommitted", .{}),
                }
                return false;
            }
            try remember_cleared(app);
            try app.shell.resetVisualEpoch(app.alloc, welcome);
            try app.shell.requestTerminalReset(&app.metrics);
            switch (trigger) {
                .native_clear_probe => telemetry.log(.debug, "native_clear", .{}, "native_clear_recovery_requested", .{}),
                .ctrl_l => telemetry.log(.debug, "render", .{}, "visual_epoch_reset_requested trigger=ctrl_l", .{}),
            }
            return true;
        }

        pub fn apply_theme_update(app: *App, light: bool, rgb: ?ui_render.TerminalRgb) !void {
            if (!ui_render.themeNeedsUpdate(light, rgb)) return;
            var resolved_target: ?shared_theme.Theme = null;
            if (shared_theme.sourceName()) |name| {
                resolved_target = shared_theme.resolveNamed(app.alloc, name, light, .{ .truecolor = ui_render.truecolorIsEnabled() }) catch null;
            }
            try retheme(app, resolved_target orelse shared_theme.builtin(light), rgb);
        }

        /// The profile's Theme choice changed: Light and Dark pin the builtin
        /// variant at once; Auto releases a pin and asks the terminal for its
        /// appearance, which then settles through `collect_theme_facts`. A
        /// custom theme file keeps following the terminal.
        pub fn apply_theme_hint(app: *App, hint: []const u8) !void {
            if (std.mem.eql(u8, hint, "light") or std.mem.eql(u8, hint, "dark")) {
                const light = std.mem.eql(u8, hint, "light");
                const already_builtin = shared_theme.sourceName() == null and ui_render.is_light == light;
                shared_theme.setSource(null, true);
                if (!already_builtin) try retheme(app, shared_theme.builtin(light), null);
                return;
            }
            if (!std.mem.eql(u8, hint, "auto")) return;
            if (!shared_theme.variantPinned() and shared_theme.sourceName() == null) return;
            shared_theme.setSource(null, false);
            try retheme(app, shared_theme.builtin(ui_render.is_light), null);
            // A pinned theme never enabled appearance notifications.
            app.terminal.enableThemeNotifications(app.shell.stdout_file) catch |err| {
                telemetry.log(.warn, "theme", .{}, "theme_notification_enable_failed err={s}", .{@errorName(err)});
            };
            app.terminal.requestThemeColorScheme(app.shell.stdout_file) catch |err| {
                telemetry.log(.warn, "theme", .{}, "theme_color_scheme_query_failed err={s}", .{@errorName(err)});
            };
            app.terminal_input_runtime.terminal_theme_monitor.requestRefresh();
            app.shell.render_requests.request(.footer);
        }

        fn retheme(app: *App, target: shared_theme.Theme, rgb: ?ui_render.TerminalRgb) !void {
            try app.shell.retintEntriesForTheme(app.alloc, shared_theme.current(), target);
            try app.pacer.rethemeInlineCode(app.alloc, target.light);
            ui_render.applyTheme(target, rgb);
            app.shell.setCommandOutputRenderPolicy(shell_styles(app));
            try app.shell.requestTerminalReset(&app.metrics);
            app.shell.render_requests.request(.transcript);
        }

        pub fn shell_styles(app: *const App) transcript_runtime.Styles {
            return .{
                .locale = app.locale,
                .system_notice_label_style = ui_render.system_notice_label_style,
                .system_notice_text_style = ui_render.system_notice_text_style,
                .reset_style = ui_render.reset_style,
                .dim_style = ui_render.dim_style,
                .red_style = ui_render.red_style,
                .notice_information_style = ui_render.system_notice_label_style,
                .notice_success_style = ui_render.green_style,
                .notice_warning_style = ui_render.warning_style,
                .notice_error_style = ui_render.red_style,
                .notice_cancelled_style = ui_render.dim_style,
                .code_highlight_theme = if (ui_render.is_light) .light else .dark,
            };
        }

        pub fn request(app: *App, reason: render_request.Reason) void {
            app.shell.render_requests.request(reason);
        }

        // -- resize --------------------------------------------------------

        pub fn admit_resize(app: *App, interlock: *shell_runtime.ResizeApprovalInterlock, source: []const u8) bool {
            return shell_runtime.admitResizeSignal(&app.shell, interlock, io_mod.milliTimestamp(), resize_debounce_ms, source);
        }

        // -- pacer ---------------------------------------------------------

        fn pacer_emit(ctx: *anyopaque, text: []const u8) anyerror!void {
            const app: *App = @ptrCast(@alignCast(ctx));
            // The replacement attempt gets its own entry so the interrupted
            // block stays settled, but like main it continues the same reply:
            // no second `●`.
            if (app.render.assistant_attempt_boundary and app.shell.tailAssistantSegments() != null) {
                _ = try app.shell.appendAssistantTurnEntry(app.alloc);
            }
            _ = try app.shell.streamAssistantChunk(app.alloc, &app.metrics, text);
            app.render.assistant_bytes_unpainted = true;
            app.render.assistant_attempt_boundary = false;
        }

        fn pacer_finish(_: *anyopaque, _: types.FinishedPrompt) anyerror!assistant_pacer.FinishResult {
            return .committed;
        }

        fn pacer_callbacks(app: *App) assistant_pacer.TickCallbacks {
            return .{ .emit_ctx = app, .emit_fn = pacer_emit, .finish_ctx = app, .finish_fn = pacer_finish };
        }

        /// Drains paced assistant text before any non-assistant entry so
        /// transcript order matches block order.
        fn boundary(app: *App) !void {
            try app.pacer.flushPresentationAtBoundary(app.alloc, io_mod.nanoTimestamp(), pacer_callbacks(app));
        }

        pub fn interaction_boundary(app: *App) !void {
            try boundary(app);
        }

        /// A startup resume attached before the first frame: like main's
        /// resume projection, publish the whole restored history as a pending
        /// resume flow. The first frames scroll it into native scrollback from
        /// the launch cursor instead of painting only the viewport tail.
        pub fn publish_startup_history(app: *App) !void {
            std.debug.assert(!app.shell.has_committed_frame);
            // Restored answers are history, not a live stream: show them whole.
            // Each paced answer holds back the blocks after it, so drain turn
            // by turn until every snapshot block is projected.
            if (app.render.deferred_terminal_blocks) {
                const prev_rebuilding = app.render.rebuilding;
                const prev_defer = app.shell.defer_cache_rebuild;
                app.render.rebuilding = true;
                app.shell.defer_cache_rebuild = true;
                defer {
                    app.render.rebuilding = prev_rebuilding;
                    app.shell.defer_cache_rebuild = prev_defer;
                }
                while (true) {
                    try boundary(app);
                    // Nothing is on screen yet: restored answers need no paint first.
                    app.render.assistant_bytes_unpainted = false;
                    if (!app.render.deferred_terminal_blocks or app.pacer.hasPending()) break;
                    try resume_terminal_blocks(app);
                }
                app.shell.defer_cache_rebuild = prev_defer;
                try app.shell.rebuildTranscriptCacheFromEntries(app.alloc, "startup history");
                app.shell.recomputeCursorFromTranscript();
            } else {
                try boundary(app);
                app.render.assistant_bytes_unpainted = false;
            }
            try settle_finished_turns(app);
            if (app.shell.pending_resume_source != null) return;
            var source = try app.shell.prepareTranscriptSource(app.alloc, null);
            const flow = source.bytes;
            source.bytes = &.{};
            source.deinit(app.alloc);
            app.shell.pending_resume_source = try app.shell.prepareFullTranscriptViewportSource(app.alloc, flow);
            app.shell.reconcileDetachedInstallSource(app.shell.pendingResumeFlow());
            app.shell.markTranscriptDirty();
        }

        /// An attach snapshot carries no turn events. A turn whose summary is
        /// already recorded has finished, so its tool rows are final and may
        /// release into native scrollback; otherwise the finality hold keeps
        /// them in the viewport and the next frames repaint over them.
        fn settle_finished_turns(app: *App) !void {
            const snapshot = app.snapshot() orelse return;
            for (array(field(snapshot, "blocks"))) |block| {
                if (BlockKind.parse(string(field(block, "kind")) orelse "") != .turn_summary) continue;
                const turn_id = string(field(block, "turn_id")) orelse continue;
                if (is_background_turn(app, turn_id)) continue;
                const local_turn = app.render.turns.get(turn_id) orelse continue;
                _ = try app.shell.applyToolLifecycle(app.alloc, .{ .turn_finished = .{ .turn_id = local_turn, .outcome = .completed } });
            }
            try app.shell.finishLifecycleBatch(app.alloc);
        }

        // -- projection ------------------------------------------------------

        /// Projects wire `progress` into the panel engine's snapshot. Node
        /// identity is the host's opaque id; parents index earlier nodes.
        fn sync_progress(app: *App, snapshot: Value) !void {
            const progress = field(snapshot, "progress") orelse Value.null;
            const nodes = array(field(progress, "nodes"));
            const target = &app.render.progress;
            target.nodes.clearRetainingCapacity();
            target.deps.clearRetainingCapacity();
            target.done = 0;
            target.failed = 0;
            target.known = 0;
            target.hidden = 0;
            const plan_status = string(field(progress, "plan_status")) orelse "disabled";
            target.plan_status = std.meta.stringToEnum(progress_graph.PlanStatus, plan_status) orelse .disabled;
            var hasher = std.hash.Wyhash.init(0);
            hasher.update(plan_status);
            const turn_started_ms = if (nodes.len > 0) signed(field(nodes[0], "started_ms")) orelse 0 else 0;
            for (nodes, 0..) |node, index| {
                if (index >= progress_graph.max_nodes) {
                    target.hidden +|= 1;
                    continue;
                }
                const id = string(field(node, "id")) orelse "";
                const parent_id = string(field(node, "parent"));
                const title = string(field(node, "title")) orelse "";
                const detail = string(field(node, "detail")) orelse "";
                const state_name = string(field(node, "state")) orelse "pending";
                hasher.update(id);
                hasher.update(state_name);
                hasher.update(title);
                hasher.update(detail);
                var parent: ?u16 = null;
                var depth: u8 = 0;
                if (parent_id) |wanted| {
                    for (nodes[0..index], 0..) |earlier, earlier_index| {
                        if (!eql(string(field(earlier, "id")), wanted)) continue;
                        parent = @intCast(earlier_index);
                        depth = @min(target.nodes.items[earlier_index].depth +| 1, 2);
                        break;
                    }
                }
                const kind_name = string(field(node, "kind")) orelse "intent";
                const kind = std.meta.stringToEnum(progress_graph.NodeKind, kind_name) orelse .intent;
                const started_ms = signed(field(node, "started_ms")) orelse 0;
                hasher.update(kind_name);
                hasher.update(std.mem.asBytes(&started_ms));
                const readiness = string(field(node, "readiness"));
                const ended_ms = signed(field(node, "ended_ms"));
                const layer: u16 = @intCast(@min(unsigned(field(node, "layer")) orelse 0, std.math.maxInt(u16)));
                const points = if (unsigned(field(node, "points"))) |value| std.math.cast(u8, value) else null;
                if (parent_id) |value| hasher.update(value);
                if (readiness) |value| hasher.update(value);
                if (ended_ms) |value| hasher.update(std.mem.asBytes(&value));
                hasher.update(std.mem.asBytes(&layer));
                if (points) |value| hasher.update(std.mem.asBytes(&value));
                const state: progress_graph.NodeState = if (std.mem.eql(u8, state_name, "done"))
                    .done
                else if (std.mem.eql(u8, state_name, "failed"))
                    .failed
                else if (std.mem.eql(u8, state_name, "active"))
                    .active
                else
                    .queued;
                var entry: progress_graph.Node = .{
                    .kind = kind,
                    .state = state,
                    .parent = parent,
                    .depth = depth,
                    .started_ms = started_ms,
                    .ended_ms = ended_ms,
                    .layer = layer,
                    .points = points,
                    .readiness = if (readiness) |value| std.meta.stringToEnum(progress_graph.Readiness, value) else null,
                };
                copy_bounded(&entry.label_buf, &entry.label_len, title);
                copy_bounded(&entry.detail_buf, &entry.detail_len, detail);
                copy_bounded(&entry.key_buf, &entry.key_len, id);
                try target.append(app.alloc, entry);
                if (kind == .intent) {
                    target.known +|= 1;
                    switch (state) {
                        .done => target.done +|= 1,
                        .failed => target.failed +|= 1,
                        else => {},
                    }
                }
            }
            for (target.nodes.items, 0..) |*node, index| {
                node.deps_start = @intCast(target.deps.items.len);
                for (array(field(nodes[index], "deps"))) |dependency| {
                    const dependency_id = string(dependency) orelse continue;
                    hasher.update(dependency_id);
                    for (nodes[0..target.nodes.items.len], 0..) |candidate, candidate_index| {
                        if (!eql(string(field(candidate, "id")), dependency_id)) continue;
                        try target.deps.append(app.alloc, @intCast(candidate_index));
                        node.deps_len += 1;
                        break;
                    }
                }
            }
            const turn_key = if (nodes.len > 0) string(field(nodes[0], "id")) orelse "" else "";
            target.turn_id = if (turn_key.len > 0) std.hash.Wyhash.hash(1, turn_key) | 1 else 0;
            target.turn_started_ms = turn_started_ms;
            const digest = hasher.final();
            if (digest != app.render.progress_generation) {
                app.render.progress_generation = digest;
                target.generation +%= 1;
                if (target.generation == 0) target.generation = 1;
            }
            if (app.render.progress_focus.sync(target)) app.shell.render_requests.request(.footer);
        }

        /// The live plan panel above the footer band; hidden behind decisions.
        fn compose_progress_panel(app: *App, sample: motion.Sample, now_ms: i64, decision_open: bool) !progress_panel_presentation.PanelRows {
            if (decision_open) return .{};
            const requests = &app.shell.render_requests;
            var toggled: [progress_panel_focus.max_toggles][]const u8 = undefined;
            const view_state = &app.render.progress_focus;
            _ = view_state.sync(&app.render.progress);
            const view = view_state.view(&toggled);
            const max_rows = progress_panel_focus.rowBudget(view_state, &app.render.progress, app.shell.layout.rows);
            const transitions = view_state.tracker.observe(&app.render.progress, sample);
            for (transitions.slice()) |transition| requests.effects.queue(transition.effect, transition.key);
            return progress_panel_presentation.compose(app.alloc, &app.render.progress, .{
                .locale = app.locale,
                .width = app.shell.layout.cols,
                .max_rows = max_rows,
                .now_ms = now_ms,
                .sample = sample,
                .view = view,
                .effects = requests.effects.slice(),
                .bar_from = view_state.tracker.bar_from,
                // The turn row or idle background ring owns the sole indicator.
                .animate_loops = false,
            });
        }

        pub fn sync(app: *App) !void {
            const snapshot = app.snapshot() orelse return;
            try sync_progress(app, snapshot);
            const blocks = array(field(snapshot, "blocks"));
            try remember_children(app, snapshot);
            const initial_history_load = app.render.order.items.len == 0 and !app.shell.has_committed_frame and has_recorded_summary(app, blocks) and !has_streaming_assistant(app, blocks) and !has_running_tool(app, blocks);
            if (app.render.rebuild_pending or initial_history_load or diverged(app, blocks)) {
                try rebuild(app, blocks);
            } else {
                // Incremental sync keeps local notices where they were written.
                try project_incremental(app, blocks, 0);
            }
            try sync_pending_tail(app);
            try refresh_detail_view(app);
            app.shell.render_requests.request(.transcript);
            app.shell.render_requests.request(.footer);
        }

        /// Targeted O(1) projection path for streaming `block_text_delta`.
        /// Projects only the modified block without scanning historical blocks.
        pub fn on_block_text_delta(app: *App, event: Value) !void {
            if (boolean(field(event, "background")) orelse false) {
                try apply_background_event(app, event);
                return;
            }
            if (app.render.rebuild_pending) {
                try sync(app);
                return;
            }
            const block_id = string(field(event, "block_id")) orelse return;
            const block = find_block(app, block_id) orelse {
                try sync(app);
                return;
            };
            if (is_background_turn(app, string(field(block, "turn_id")))) return;
            const state = app.render.blocks.getPtr(block_id) orelse {
                try sync(app);
                return;
            };
            if (!state.projected) {
                try sync(app);
                return;
            }
            const delta_field = string(field(event, "field")) orelse "";
            switch (state.kind) {
                .assistant => {
                    if (std.mem.eql(u8, delta_field, "text")) {
                        try project_assistant(app, state, block);
                        app.shell.render_requests.request(.transcript);
                        app.shell.render_requests.request(.footer);
                    } else if (std.mem.eql(u8, delta_field, "thinking")) {
                        app.shell.render_requests.request(.footer);
                    } else {
                        try sync(app);
                    }
                },
                .command_output => {
                    if (std.mem.eql(u8, delta_field, "output")) {
                        const elided = unsigned(field(block, "elided_bytes")) orelse 0;
                        if (elided > state.command_offset) {
                            try sync(app);
                            return;
                        }
                        try apply_command_delta(app, event);
                        app.shell.render_requests.request(.transcript);
                        app.shell.render_requests.request(.footer);
                    } else {
                        try sync(app);
                    }
                },
                else => try sync(app),
            }
        }

        fn find_block(app: *App, block_id: []const u8) ?Value {
            if (comptime @hasField(App, "store")) {
                if (app.store.block_by_id(block_id)) |block| return block;
            }
            const snapshot = app.snapshot() orelse return null;
            const blocks = array(field(snapshot, "blocks"));
            var index = blocks.len;
            while (index > 0) {
                index -= 1;
                if (eql(string(field(blocks[index], "block_id")), block_id)) return blocks[index];
            }
            return null;
        }

        fn project_incremental(app: *App, blocks: []const Value, start: usize) !void {
            app.render.deferred_terminal_blocks = false;
            const live_summary = trailing_summary_index(app, blocks);
            for (blocks[@min(start, blocks.len)..], @min(start, blocks.len)..) |block, index| {
                if (eql(string(field(block, "kind")), "turn_summary")) {
                    const id = string(field(block, "block_id")) orelse continue;
                    const projected = if (app.render.blocks.get(id)) |state| state.projected else false;
                    if (!projected and (app.pacer.hasPending() or app.render.assistant_bytes_unpainted)) {
                        app.render.deferred_terminal_blocks = true;
                        app.render.deferred_block_index = index;
                        return;
                    }
                    // The host adds the summary before it publishes the idle
                    // status. Painting it above the live activity row, which
                    // idle then removes, scrolls the reply out of a short
                    // viewport. The status event's sync projects it. Only a
                    // summary that no newer foreground block follows can be
                    // the live turn's; earlier ones are history an attaching
                    // client paints at once.
                    if (!projected and index == live_summary and !is_background_turn(app, string(field(block, "turn_id"))) and turn_status_active(app)) return;
                }
                try project(app, block);
            }
        }

        /// Index of the last foreground block when it is a turn summary.
        fn trailing_summary_index(app: *App, blocks: []const Value) ?usize {
            var index = blocks.len;
            while (index > 0) {
                index -= 1;
                if (is_background_turn(app, string(field(blocks[index], "turn_id")))) continue;
                return if (eql(string(field(blocks[index], "kind")), "turn_summary")) index else null;
            }
            return null;
        }

        fn turn_status_active(app: *App) bool {
            const phase = string(field(field(app.snapshot() orelse return false, "status") orelse return false, "phase")) orelse return false;
            return !eql(phase, "idle") and !eql(phase, "compacting") and !eql(phase, "cancelling");
        }

        /// The host publishes a rejected submission's auth notice before its
        /// reply. Like the former composer, which committed the prompt and then
        /// the notice, it paints below the frozen card until the submission
        /// settles; then a sync places it in snapshot order.
        fn waits_behind_pending_card(app: *App, block: Value) bool {
            if (pending_submission(app) == null) return false;
            if (!eql(string(field(block, "kind")), "notice") or !eql(string(field(block, "code")), "auth")) return false;
            const id = string(field(block, "block_id")) orelse return false;
            return if (app.render.blocks.get(id)) |state| !state.projected else true;
        }

        /// Rows painted after the pending card: each deferred auth notice,
        /// separated by the ordinary transcript block gaps.
        fn pending_notice_tail(app: *App) ![]u8 {
            const transcript_blocks = render_engine.transcript_blocks;
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(app.alloc);
            var previous: transcript_blocks.TranscriptBlockKind = .user_turn;
            for (array(field(app.snapshot() orelse .null, "blocks"))) |block| {
                if (!waits_behind_pending_card(app, block)) continue;
                const wire_value = wire_notice(block);
                const kind = transcript_blocks.blockKindForNoticeTone(wire_value.tone);
                try out.appendNTimes(app.alloc, '\n', transcript_blocks.blockGapRowsBetween(previous, kind));
                const rendered = try transcript_blocks.renderSemanticNotice(app.alloc, wire_value, app.shell.retainedTranscriptStyles(), app.shell.layout.cols);
                defer app.alloc.free(rendered);
                try out.appendSlice(app.alloc, rendered);
                try out.append(app.alloc, '\n');
                previous = kind;
            }
            return out.toOwnedSlice(app.alloc);
        }

        /// Ctrl+O lists the held notices after the stored transcript, as
        /// main's viewer showed them below the committed prompt.
        fn sync_pending_tail(app: *App) !void {
            if (!app.render.pending_notices_deferred and app.shell.full_transcript_pending_tail.items.len == 0) return;
            var entries: std.ArrayList(transcript_runtime.TranscriptEntry) = .empty;
            defer {
                for (entries.items) |*entry| entry.deinit(app.alloc);
                entries.deinit(app.alloc);
            }
            for (array(field(app.snapshot() orelse .null, "blocks"))) |block| {
                if (!waits_behind_pending_card(app, block)) continue;
                try entries.ensureUnusedCapacity(app.alloc, 1);
                const held = try types.dupeSemanticNotice(app.alloc, wire_notice(block));
                entries.appendAssumeCapacity(.{ .semantic_notice = .{
                    .id = 0,
                    .created_at_ms = std.math.cast(i64, unsigned(field(block, "created_at_ms")) orelse 0) orelse 0,
                    .topic = held.topic,
                    .tone = held.tone,
                    .body = held.body,
                    .visibility = held.visibility,
                } });
            }
            // An unchanged tail keeps the prepared viewer page current.
            const current = app.shell.full_transcript_pending_tail.items;
            if (current.len == entries.items.len) {
                for (current, entries.items) |old, new| {
                    if (!std.mem.eql(u8, old.semantic_notice.body.literal, new.semantic_notice.body.literal)) break;
                } else return;
            }
            const owned = try entries.toOwnedSlice(app.alloc);
            app.shell.replaceFullTranscriptPendingTail(app.alloc, owned);
        }

        fn resume_terminal_blocks(app: *App) !void {
            if (!app.render.deferred_terminal_blocks) return;
            // At a known terminal boundary an incomplete UTF-8/control tail
            // cannot receive another chunk; use the pacer's existing recovery.
            if (!app.pacer.readyToEmit()) try boundary(app);
            if (app.pacer.hasPending()) return;
            const snapshot = app.snapshot() orelse return;
            try project_incremental(app, array(field(snapshot, "blocks")), app.render.deferred_block_index);
        }

        fn is_background_turn(app: *App, turn_id: ?[]const u8) bool {
            const id = turn_id orelse return false;
            const snapshot = app.snapshot() orelse return false;
            for (array(field(snapshot, "background"))) |turn| {
                if (eql(string(field(turn, "turn_id")), id)) return true;
            }
            return false;
        }

        /// True when the snapshot no longer extends what was projected.
        fn diverged(app: *App, blocks: []const Value) bool {
            const order = app.render.order.items;
            var index: usize = 0;
            for (blocks) |block| {
                if (is_background_turn(app, string(field(block, "turn_id"))) or waits_behind_pending_card(app, block)) continue;
                if (index == order.len) return false;
                const id = order[index];
                if (!eql(string(field(block, "block_id")), id)) return true;
                const state = app.render.blocks.getPtr(id) orelse return true;
                const kind = BlockKind.parse(string(field(block, "kind")) orelse "unknown");
                if (kind != state.kind) return true;
                if (needs_rebuild(app, state, block, index)) return true;
                index += 1;
            }
            return index != order.len;
        }

        /// A rendered whole block changed, or a deferred one became visible
        /// behind entries that were already written.
        fn needs_rebuild(app: *App, state: *const BlockState, block: Value, index: usize) bool {
            switch (state.kind) {
                .assistant => {
                    const text = string(field(block, "text")) orelse "";
                    return text.len < state.text_len or
                        (state.text_len > 0 and text_fingerprint(text[0..state.text_len]) != state.fingerprint);
                },
                .command_output => {
                    const output = string(field(block, "output")) orelse "";
                    const elided = unsigned(field(block, "elided_bytes")) orelse 0;
                    if (elided +| @as(u64, @intCast(output.len)) < state.command_offset) return true;
                    if (elided != state.output_elided) return elided < state.output_elided;
                    return output.len < state.output_len or
                        (state.output_len > 0 and output_fingerprint(output[0..state.output_len]) != state.fingerprint);
                },
                .tool => {
                    if (string(field(block, "turn_id")) == null) return false;
                    const entry = state.entry_id orelse return false;
                    const detail = app.shell.toolDetailForEntry(entry) orelse return false;
                    // Durable history carries no group; only a differing
                    // authoritative group invalidates the live projection.
                    const incoming = unsigned(field(field(block, "presentation_group_id") orelse .null, "anchor_step_id")) orelse return false;
                    const current: ?u64 = if (detail.presentation_group_id) |group| group.anchor_step_id else null;
                    // Streamed provisional admission may use a temporary group.
                    // Rebuild from the authoritative snapshot instead of mutating
                    // an engine lifecycle record's immutable group identity.
                    return incoming != current;
                },
                // Its lifecycle advances in place; the host keeps the live group.
                .subagent, .code_action => return false,
                .user => {
                    if (state.entry_id == null and field(block, "queued") != null and field(block, "queued").? == .null) {
                        // Promotion is in place only while nothing follows it.
                        for (app.render.order.items[index + 1 ..]) |later| {
                            if (app.render.blocks.get(later)) |later_state| if (later_state.entry_id != null) return true;
                        }
                        return false;
                    }
                    return state.entry_id != null and state.fingerprint != fingerprint(block, .user);
                },
                else => return state.projected and state.fingerprint != fingerprint(block, state.kind),
            }
        }

        /// Engine entry ids change on replay. Keep navigation attached to the
        /// stable host block and its entry offset, not the retired local id.
        const RebuildViewer = struct {
            const Anchor = struct { block_id: []u8, offset: u32 };
            viewport: ?transcript_runtime.TranscriptRuntime.FullTranscriptViewportSnapshot = null,
            child_viewport: ?transcript_runtime.TranscriptRuntime.FullTranscriptViewportSnapshot = null,
            anchors: [4]?Anchor = @splat(null),
            background: ?u64 = null,

            fn capture(app: *App) !RebuildViewer {
                if (!app.shell.fullTranscriptActive()) return .{};
                const current = app.shell.snapshotFullTranscriptViewport();
                const child = app.shell.fullTranscriptAgentView();
                const root = if (child) |view| view.parent_viewport else current;
                var saved: RebuildViewer = .{
                    .viewport = root,
                    .child_viewport = if (child != null) current else null,
                    .background = app.shell.full_transcript_selected_background_turn,
                };
                errdefer saved.deinit(app.alloc);
                const page_entry: ?u32 = switch (root.page_anchor) {
                    .tail => null,
                    .entry_index => |index| if (index < app.shell.entries.items.len) app.shell.entries.items[index].id() else null,
                };
                for ([_]?u32{ root.presentation.anchor_entry_id, root.presentation.bookmark_entry_id, app.shell.full_transcript_selected_entry_id, page_entry }, 0..) |entry_id, index| {
                    const target = entry_id orelse continue;
                    var best_id: ?[]const u8 = null;
                    var best_start: u32 = 0;
                    for (app.render.order.items) |block_id| {
                        const state = app.render.blocks.get(block_id) orelse continue;
                        const start = state.entry_id orelse continue;
                        if (start <= target and (best_id == null or start > best_start)) {
                            best_id = block_id;
                            best_start = start;
                        }
                    }
                    if (best_id) |id| saved.anchors[index] = .{ .block_id = try app.alloc.dupe(u8, id), .offset = target - best_start };
                }
                return saved;
            }

            fn deinit(self: *RebuildViewer, alloc: Allocator) void {
                for (self.anchors) |anchor| if (anchor) |value| alloc.free(value.block_id);
            }

            fn entry(app: *App, anchor: ?Anchor) ?u32 {
                const saved = anchor orelse return null;
                const state = app.render.blocks.get(saved.block_id) orelse return null;
                const first = state.entry_id orelse return null;
                const target = first +| saved.offset;
                // A block may now produce fewer entries. Never drift into the
                // next block just because its former offset still fits an id.
                for (app.render.order.items) |block_id| {
                    const other = app.render.blocks.get(block_id) orelse continue;
                    const next = other.entry_id orelse continue;
                    if (next > first and next <= target) return first;
                }
                for (app.shell.entries.items) |item| if (item.id() == target) return target;
                return first;
            }

            fn restore(self: *const RebuildViewer, app: *App) void {
                var root = self.viewport orelse return;
                root.presentation.anchor_entry_id = entry(app, self.anchors[0]);
                root.presentation.bookmark_entry_id = entry(app, self.anchors[1]);
                if (root.page_anchor == .entry_index) {
                    root.page_anchor = .tail;
                    if (entry(app, self.anchors[3])) |id| for (app.shell.entries.items, 0..) |item, index| {
                        if (item.id() == id) {
                            root.page_anchor = .{ .entry_index = index };
                            break;
                        }
                    };
                }
                if (self.child_viewport) |child| {
                    if (app.shell.fullTranscriptAgentView()) |view| view.parent_viewport = root;
                    app.shell.restoreFullTranscriptViewport(child);
                } else app.shell.restoreFullTranscriptViewport(root);
                app.shell.full_transcript_selected_entry_id = entry(app, self.anchors[2]);
                if (self.background) |id| for (app.shell.full_transcript_background_turns.items) |row| {
                    if (row.id == id) {
                        app.shell.full_transcript_selected_background_turn = id;
                        break;
                    }
                };
                app.shell.render_requests.request(.modal);
            }
        };

        fn rebuild(app: *App, blocks: []const Value) !void {
            var viewer = try RebuildViewer.capture(app);
            defer viewer.deinit(app.alloc);
            // Also restore on replay/allocation failure: the terminal's
            // alternate-screen owner must never outlive its projection depth.
            defer viewer.restore(app);
            app.render.rebuilding = true;
            defer app.render.rebuilding = false;
            app.shell.defer_cache_rebuild = true;
            defer app.shell.defer_cache_rebuild = false;
            app.render.rebuild_pending = false;
            errdefer app.render.rebuild_pending = true;
            app.render.deferred_terminal_blocks = false;
            app.render.assistant_bytes_unpainted = false;
            try reset_projected_transcript(app);
            app.render.clear_blocks(app.alloc);
            if (app.render.session_changed) clear_stale_session_details(app);
            app.render.pending_local_rows = 0;
            for (app.render.notices.items) |*local| local.pending = false;
            try write_anchored_notices(app, null);
            for (blocks) |block| {
                const id = string(field(block, "block_id"));
                const cleared = if (id) |value| app.render.cleared_blocks.contains(value) else false;
                // Paced answer text becomes entries only at a boundary; the
                // previous block's text must land before this block's range.
                if (cleared) try boundary(app);
                const first = app.shell.next_entry_id;
                try project(app, block);
                if (cleared) {
                    try boundary(app);
                    hide_entries_from(app, first);
                }
                if (id) |value| try write_anchored_notices(app, value);
            }
            try place_trailing_notices_after_rebuild(app);
            if (viewer.viewport != null or !has_streaming_assistant(app, blocks)) {
                try boundary(app);
            }
            if (viewer.viewport != null) {
                try refresh_background_rows(app);
            }
            app.shell.defer_cache_rebuild = false;
            try app.shell.rebuildTranscriptCacheFromEntries(app.alloc, "daemon rebuild");
            app.shell.recomputeCursorFromTranscript();
            // Before the first commit nothing is on screen to replace. A fresh
            // session only clears the viewport; a resumed one replaces it.
            const fresh_session = app.render.session_changed and !has_history(blocks);
            app.render.session_changed = false;
            if (!app.shell.has_committed_frame) return;
            if (fresh_session) {
                try shell_runtime.requestRedraw(&app.shell, .replay_viewport);
            } else try app.shell.requestTerminalReset(&app.metrics);
        }

        /// True when a snapshot holds a conversation, not only session chrome
        /// and startup notices.
        fn has_history(blocks: []const Value) bool {
            for (blocks) |block| switch (BlockKind.parse(string(field(block, "kind")) orelse "")) {
                .welcome, .context, .notice, .unknown => {},
                else => return true,
            };
            return false;
        }

        fn has_streaming_assistant(app: *App, blocks: []const Value) bool {
            for (blocks) |block| {
                if (BlockKind.parse(string(field(block, "kind")) orelse "") != .assistant) continue;
                if (is_background_turn(app, string(field(block, "turn_id")))) continue;
                if (boolean(field(block, "streaming")) orelse false) return true;
            }
            return false;
        }

        fn has_running_tool(app: *App, blocks: []const Value) bool {
            for (blocks) |block| {
                if (is_background_turn(app, string(field(block, "turn_id")))) continue;
                const kind = BlockKind.parse(string(field(block, "kind")) orelse "");
                if (kind == .tool or kind == .code_action) {
                    if (tool_outcome(block) == null) return true;
                }
            }
            return false;
        }

        fn has_recorded_summary(app: *App, blocks: []const Value) bool {
            for (blocks) |block| {
                if (is_background_turn(app, string(field(block, "turn_id")))) continue;
                if (BlockKind.parse(string(field(block, "kind")) orelse "") == .turn_summary) return true;
            }
            return false;
        }

        fn reset_projected_transcript(app: *App) !void {
            app.pacer.clear(app.alloc);
            app.shell.clearTranscript(app.alloc);
            app.render.transcript_turn = 0;
            if (app.render.launch_header_visible) try present_launch_header(app);
        }

        pub fn present_launch_header(app: *App) !void {
            _ = try project_welcome(app, .null);
            app.render.launch_header_visible = true;
        }

        pub fn change_session(app: *App) void {
            const show_header = app.render.launch_header_visible;
            app.render.deinit(app.alloc);
            app.render = .{ .launch_header_visible = show_header, .rebuild_pending = true, .session_changed = true };
        }

        fn write_anchored_notices(app: *App, anchor: ?[]const u8) !void {
            for (app.render.notices.items) |*local| {
                const matches = if (anchor) |id| eql(local.anchor, id) else local.anchor == null;
                if (matches) try write_local_notice(app, local);
            }
        }

        /// Notices whose anchor block is gone are shown after the host blocks.
        fn place_trailing_notices_after_rebuild(app: *App) !void {
            for (app.render.notices.items) |*local| {
                const anchor = local.anchor orelse continue;
                if (app.render.blocks.contains(anchor)) continue;
                try write_local_notice(app, local);
            }
        }

        fn remember_children(app: *App, snapshot: Value) !void {
            for (array(field(snapshot, "children"))) |child| {
                const child_id = string(field(child, "child_id")) orelse continue;
                const session = string(field(child, "session_id")) orelse continue;
                try remember_child(app, child_id, session);
            }
        }

        fn remember_child(app: *App, child_id: []const u8, session: []const u8) !void {
            if (app.render.child_sessions.getPtr(child_id)) |existing| {
                if (std.mem.eql(u8, existing.*, session)) return;
                const replacement = try app.alloc.dupe(u8, session);
                app.alloc.free(existing.*);
                existing.* = replacement;
                return;
            }
            const key = try app.alloc.dupe(u8, child_id);
            errdefer app.alloc.free(key);
            const owned = try app.alloc.dupe(u8, session);
            errdefer app.alloc.free(owned);
            try app.render.child_sessions.put(app.alloc, key, owned);
        }

        /// Projects one block: first sight writes it, later sights append
        /// streamed suffixes or advance the tool lifecycle.
        fn project(app: *App, block: Value) !void {
            if (is_background_turn(app, string(field(block, "turn_id")))) return;
            if (waits_behind_pending_card(app, block)) {
                app.render.pending_notices_deferred = true;
                return;
            }
            const id = string(field(block, "block_id")) orelse return;
            const kind = BlockKind.parse(string(field(block, "kind")) orelse "unknown");
            try enter_turn(app, block);
            const state = if (app.render.blocks.getPtr(id)) |existing| existing else blk: {
                const key = try app.alloc.dupe(u8, id);
                errdefer app.alloc.free(key);
                try app.render.order.ensureUnusedCapacity(app.alloc, 1);
                try app.render.blocks.put(app.alloc, key, .{ .kind = kind });
                app.render.order.appendAssumeCapacity(key);
                break :blk app.render.blocks.getPtr(id).?;
            };
            switch (kind) {
                .user => try project_user(app, state, block),
                .assistant => try project_assistant(app, state, block),
                .tool => try project_tool(app, state, block),
                .code_action => try project_code_action(app, state, block),
                .command_output => try project_command_output(app, state, block),
                .diff => try project_once(app, state, block, project_diff),
                .notice => try project_once(app, state, block, project_notice),
                .question_resolution => try project_once(app, state, block, project_question_resolution),
                .subagent => try project_subagent(app, state, block),
                .turn_summary => try project_once(app, state, block, project_turn_summary),
                .checklist => try project_once(app, state, block, project_checklist),
                // Context has no transcript rows; record its identity so a
                // later sync does not mistake it for a changed block.
                .context => {
                    state.fingerprint = fingerprint(block, .context);
                    state.projected = true;
                },
                .welcome => try project_once(app, state, block, project_welcome),
                .visual => try project_once(app, state, block, project_visual),
                .unknown => try project_once(app, state, block, project_unknown),
            }
        }

        fn project_once(app: *App, state: *BlockState, block: Value, comptime writer: fn (*App, Value) anyerror!?u32) !void {
            if (state.projected) return;
            if (state.kind != .notice or !eql(string(field(block, "visibility")), "full_only")) try boundary(app);
            state.entry_id = try writer(app, block);
            state.fingerprint = fingerprint(block, state.kind);
            state.projected = true;
        }

        fn project_user(app: *App, state: *BlockState, block: Value) !void {
            if (state.entry_id != null) return;
            if (field(block, "queued")) |queued| if (queued != .null) {
                // Queued steering and follow-ups belong to the footer group.
                state.projected = true;
                return;
            };
            try boundary(app);
            var card = try WireUserCard.init(app.alloc, block, "images");
            defer card.deinit();
            const has_prior_turns = app.render.has_user_turn;
            state.entry_id = try app.shell.writeUserPromptCard(app.alloc, &app.metrics, card.turn, has_prior_turns, card.skill_tokens);
            if (state.entry_id != null) app.render.has_user_turn = true;
            state.fingerprint = fingerprint(block, .user);
            state.projected = true;
        }

        fn project_assistant(app: *App, state: *BlockState, block: Value) !void {
            const text = string(field(block, "text")) orelse "";
            const streaming = boolean(field(block, "streaming")) orelse false;
            if (!state.projected) {
                try boundary(app);
                const processor = try app.alloc.create(assistant_presentation.MarkdownProcessor);
                processor.* = .{ .locale = app.locale };
                state.markdown = processor;
                state.projected = true;
                // Ordinary presentation fragments continue the current response;
                // only the producer's interrupted-attempt boundary separates it.
                state.entry_id = if (!app.render.assistant_attempt_boundary and app.shell.tailAssistantSegments() != null)
                    app.shell.entries.items[app.shell.entries.items.len - 1].id()
                else
                    app.shell.next_entry_id;
            }
            if (text.len > state.text_len) {
                // Only the suffix is new; replayed prefixes never re-render.
                try run_markdown(app, state, text[state.text_len..], false);
                state.text_len = text.len;
                state.fingerprint = text_fingerprint(text);
            }
            if (!streaming and state.markdown != null) {
                try run_markdown(app, state, "", true);
                if (boolean(field(block, "attempt_interrupted")) orelse false) {
                    try boundary(app);
                    app.render.assistant_attempt_boundary = true;
                }
            }
            const completed = state.streaming and !streaming;
            state.streaming = streaming;
            if (completed) {
                const id = string(field(block, "block_id")) orelse unreachable;
                for (app.render.notices.items) |*local| {
                    if (local.pending and eql(local.anchor, id)) try write_local_notice(app, local);
                }
            }
        }

        /// Live counterpart of the history markdown replay: prose goes through
        /// the pacer; tables, code blocks, and rules become whole entries after
        /// the pacer drains the prose before them.
        const MarkdownSink = struct {
            app: *App,

            fn flush_text(self: *MarkdownSink, out: *std.ArrayList(u8)) !void {
                if (out.items.len == 0) return;
                try self.app.pacer.enqueue(self.app.alloc, out.items);
                out.clearRetainingCapacity();
            }

            fn deliver_table(raw: *anyopaque, table: assistant_presentation.TablePayload, out: *std.ArrayList(u8)) anyerror!void {
                const self: *MarkdownSink = @ptrCast(@alignCast(raw));
                try self.flush_text(out);
                try boundary(self.app);
                _ = try self.app.shell.appendAssistantTableOwned(self.app.alloc, table);
                self.app.render.assistant_attempt_boundary = false;
            }

            fn deliver_code_block(raw: *anyopaque, code: assistant_presentation.CodeBlockPayload, out: *std.ArrayList(u8)) anyerror!void {
                const self: *MarkdownSink = @ptrCast(@alignCast(raw));
                try self.flush_text(out);
                try boundary(self.app);
                _ = try self.app.shell.appendAssistantCodeBlockOwned(self.app.alloc, code);
                self.app.render.assistant_attempt_boundary = false;
            }

            fn deliver_thematic_rule(raw: *anyopaque, out: *std.ArrayList(u8)) anyerror!void {
                const self: *MarkdownSink = @ptrCast(@alignCast(raw));
                try self.flush_text(out);
                try boundary(self.app);
                _ = try self.app.shell.appendAssistantThematicRule(self.app.alloc);
                self.app.render.assistant_attempt_boundary = false;
            }
        };

        fn run_markdown(app: *App, state: *BlockState, delta: []const u8, finish: bool) !void {
            const processor = state.markdown orelse return;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(app.alloc);
            var sink: MarkdownSink = .{ .app = app };
            const table: assistant_presentation.TableCompletion = .{ .ctx = &sink, .deliver = MarkdownSink.deliver_table };
            const code: assistant_presentation.CodeBlockCompletion = .{ .ctx = &sink, .deliver = MarkdownSink.deliver_code_block };
            const rule: assistant_presentation.ThematicRuleCompletion = .{ .ctx = &sink, .deliver = MarkdownSink.deliver_thematic_rule };
            const completions: assistant_presentation.MarkdownCompletions = .{ .table = &table, .code = &code, .thematic_rule = &rule };
            if (delta.len > 0) try processor.pushWithCompletions(app.alloc, delta, &out, completions);
            if (finish) try processor.flushWithCompletions(app.alloc, &out, completions);
            try sink.flush_text(&out);
            // Same terminator as the history replay of a finished answer.
            if (finish) try app.pacer.enqueue(app.alloc, "\n");
            if (finish) {
                processor.deinit(app.alloc);
                app.alloc.destroy(processor);
                state.markdown = null;
            }
        }

        fn lifecycle_id(app: *App, block: Value, call_id: []const u8) !?types.ToolLifecycleId {
            const turn_id = string(field(block, "turn_id")) orelse return null;
            return .{ .turn_id = try app.render.turn_number(app.alloc, turn_id), .call_id = call_id };
        }

        fn detail_lifecycle_id(app: *App, block: Value, call_id: []const u8) !?types.ToolLifecycleId {
            const turn_id = string(field(block, "turn_id")) orelse return null;
            return .{ .turn_id = try app.render.detail_turn_number(app.alloc, turn_id), .call_id = call_id };
        }

        fn recorded_tool_outcome(block: Value) ?types.ToolOutcomeKind {
            if (eql(string(field(block, "kind")), "subagent")) return child_outcome(string(field(block, "state")) orelse "running");
            return tool_outcome(block);
        }

        fn recorded_tool_line(app: *App, block: Value) ![]u8 {
            const text = if (eql(string(field(block, "kind")), "subagent"))
                try app.alloc.dupe(u8, string(field(block, "title")) orelse "subagent")
            else
                try tool_status_text(app.alloc, block);
            defer app.alloc.free(text);
            if (recorded_tool_outcome(block)) |outcome| return transcript_runtime.formatHistoricalToolStatusLine(app.alloc, app.locale, outcome, text);
            return std.fmt.allocPrint(app.alloc, "▸ {s}\n", .{text});
        }

        fn attach_recorded_tool(app: *App, shell: *transcript_runtime.TranscriptRuntime, session_id: []const u8, entry_id: u32, block: Value) !void {
            std.debug.assert(string(field(block, "turn_id")) == null);
            const child = eql(string(field(block, "kind")), "subagent");
            const child_arguments = if (child) try child_row_arguments(app.alloc, block) else null;
            defer if (child_arguments) |arguments| app.alloc.free(arguments);
            const loaded_args = if (child) null else try full_arguments(app, app.alloc, session_id, block);
            defer if (loaded_args) |value| value.deinit(app.alloc);
            const loaded_output = if (child) null else try detail_output(app, app.alloc, session_id, block);
            defer if (loaded_output) |value| value.deinit(app.alloc);
            try shell.attachRecordedToolDetail(
                app.alloc,
                entry_id,
                if (child) "subagent" else string(field(block, "name")) orelse "tool",
                if (child) .subagent else wire_activity_kind(block),
                child_arguments orelse if (loaded_args) |value| value.bytes else null,
                recorded_tool_outcome(block),
                if (child) string(field(block, "outcome")) else if (loaded_output) |value| value.bytes else null,
            );
            if (tool_reflow_command(block)) |command| try shell.setToolCommandMetadataForEntry(app.alloc, entry_id, command, tool_title(block));
            wire_tool_times(shell, entry_id, block);
        }

        fn project_recorded_tool(app: *App, block: Value) !?u32 {
            const line = try recorded_tool_line(app, block);
            defer app.alloc.free(line);
            const entry_id = app.shell.next_entry_id;
            try app.shell.writeTranscriptClassified(app.alloc, &app.metrics, line, true, .tool_status);
            try attach_recorded_tool(app, &app.shell, app.session_id() orelse "", entry_id, block);
            return entry_id;
        }

        fn project_tool(app: *App, state: *BlockState, block: Value) !void {
            const call_id = string(field(block, "tool_call_id")) orelse string(field(block, "block_id")).?;
            const name = string(field(block, "name")) orelse "tool";
            // Completed visual tool calls are represented directly by their inline visual card.
            if (std.mem.eql(u8, name, "visual") and state.tool_phase == .none and tool_outcome(block) == .completed) {
                state.projected = true;
                state.tool_phase = .settled;
                return;
            }
            const id = try lifecycle_id(app, block, call_id) orelse return project_once(app, state, block, project_recorded_tool);
            if (app.render.rebuilding and state.tool_phase == .none) {
                if (tool_outcome(block)) |kind| {
                    const output = try full_output(app, app.alloc, block);
                    defer if (output) |value| value.deinit(app.alloc);
                    const args = try full_arguments(app, app.alloc, app.session_id() orelse "", block);
                    defer if (args) |value| value.deinit(app.alloc);
                    const text = try tool_status_text(app.alloc, block);
                    defer app.alloc.free(text);
                    const line = try transcript_runtime.formatHistoricalToolStatusLine(app.alloc, app.locale, kind, text);
                    defer app.alloc.free(line);
                    try boundary(app);
                    const times = tool_times_from_wire(block);
                    const entry_id = try app.shell.appendSettledToolFast(app.alloc, &app.metrics, line, .{
                        .tool_name = name,
                        .activity_kind = wire_activity_kind(block),
                        .captured_command = captured_shell_run(block),
                        .arguments_json = if (args) |value| value.bytes else null,
                        .command_display = tool_reflow_command(block),
                        .command_action_label = tool_title(block),
                        .result = if (output) |value| value.bytes else null,
                        .outcome = kind,
                        .command_process_presentation = wire_process(block),
                        .presentation_group_id = wire_presentation_group(block, id),
                        .lifecycle_id = id,
                        .created_at_ms = times.created_at_ms,
                        .settled_at_ms = times.settled_at_ms,
                        .hide_inline = std.mem.eql(u8, name, "visual") and kind == .completed,
                    });
                    state.entry_id = entry_id;
                    state.projected = true;
                    state.tool_phase = .settled;
                    state.output_len = if (output) |value| value.bytes.len else 0;
                    state.fingerprint = fingerprint_tool_progress(block);
                    return;
                }
            }
            if (state.tool_phase == .none) {
                try boundary(app);
                const args = try full_arguments(app, app.alloc, app.session_id() orelse "", block);
                defer if (args) |value| value.deinit(app.alloc);
                _ = try app.shell.applyToolLifecycle(app.alloc, .{ .authoritative_started = .{
                    .id = id,
                    .reconciles_provisional_call_id = null,
                    .tool_name = name,
                    .activity_kind = wire_activity_kind(block),
                    .presentation_group_id = wire_presentation_group(block, id),
                    .arguments_json = if (args) |value| value.bytes else null,
                } });
                state.tool_phase = .started;
                state.projected = true;
                state.entry_id = app.shell.toolActivityRecord(id).?.entry_id;
                if (captured_shell_run(block)) app.shell.markCapturedCommand(id);
                wire_tool_times(&app.shell, state.entry_id.?, block);
                state.fingerprint = fingerprint_tool_progress(block);
                try tool_progress(app, id, block);
            }
            if (state.tool_phase == .started) {
                const kind = tool_outcome(block) orelse {
                    const fp = fingerprint_tool_progress(block);
                    if (fp != state.fingerprint) {
                        state.fingerprint = fp;
                        try tool_progress(app, id, block);
                    }
                    return;
                };
                const output = try full_output(app, app.alloc, block);
                defer if (output) |value| value.deinit(app.alloc);
                try boundary(app);
                const text = try tool_status_text(app.alloc, block);
                defer app.alloc.free(text);
                if (tool_reflow_command(block)) |command| try app.shell.setToolCommandMetadata(app.alloc, id, command, tool_title(block));
                _ = try app.shell.applyToolLifecycle(app.alloc, .{ .terminal = .{
                    .id = id,
                    .outcome = .{ .kind = kind, .summary = text },
                    .result = if (output) |value| value.bytes else null,
                    .result_memory = if (wire_process(block)) |process| .{ .command_process_presentation = process } else null,
                    .subagent_result = wire_subagent_result(block),
                    .command_exit_code = signed(field(block, "exit_code")),
                } });
                wire_tool_times(&app.shell, state.entry_id.?, block);
                try app.shell.finishLifecycleBatch(app.alloc);
                state.tool_phase = .settled;
                state.output_len = if (output) |value| value.bytes.len else 0;
                // A completed visual call is represented by its inline card;
                // its status row stays in Ctrl+O only.
                if (std.mem.eql(u8, name, "visual") and kind == .completed) {
                    for (app.shell.entries.items) |*entry| if (entry.id() == state.entry_id.?) {
                        entry.hideInline();
                        break;
                    };
                }
            }
        }

        /// Non-failed code action glue stays out of the inline transcript so
        /// only the actual tool calls show; failed actions surface inline, and
        /// full source remains inspectable in Ctrl+O.
        fn project_code_action(app: *App, state: *BlockState, block: Value) !void {
            const outcome = tool_outcome(block);
            const failed = outcome == .failed;
            if (!failed) {
                state.projected = true;
                if (outcome != null) state.tool_phase = .settled;
                return;
            }
            const call_id = string(field(block, "tool_call_id")) orelse return project_once(app, state, block, project_unknown);
            const id = try lifecycle_id(app, block, call_id) orelse return project_once(app, state, block, project_unknown);
            if (app.render.rebuilding and state.tool_phase == .none) {
                const title = string(field(block, "title")) orelse "";
                const line = try transcript_runtime.formatHistoricalToolStatusLine(app.alloc, app.locale, .failed, title);
                defer app.alloc.free(line);
                try boundary(app);
                const times = tool_times_from_wire(block);
                const entry_id = try app.shell.appendSettledToolFast(app.alloc, &app.metrics, line, .{
                    .tool_name = "code_action",
                    .activity_kind = .read,
                    .result = string(field(block, "source")),
                    .outcome = .failed,
                    .presentation_group_id = wire_presentation_group(block, id),
                    .lifecycle_id = id,
                    .created_at_ms = times.created_at_ms,
                    .settled_at_ms = times.settled_at_ms,
                });
                state.entry_id = entry_id;
                state.tool_phase = .settled;
                state.projected = true;
                state.fingerprint = fingerprint_code_action(block);
                return;
            }
            if (state.tool_phase == .none) {
                try boundary(app);
                state.entry_id = try start_code_action(&app.shell, app.alloc, id, block);
                state.tool_phase = .started;
                state.projected = true;
            }
            if (state.tool_phase != .started) return;
            const fp = fingerprint_code_action(block);
            if (fp != state.fingerprint) {
                state.fingerprint = fp;
                try code_action_progress(&app.shell, app.alloc, id, block);
            }
            if (try settle_code_action(&app.shell, app.alloc, id, block)) state.tool_phase = .settled;
        }

        fn start_code_action(shell: *transcript_runtime.TranscriptRuntime, alloc: Allocator, id: types.ToolLifecycleId, block: Value) !u32 {
            _ = try shell.applyToolLifecycle(alloc, .{ .provisional = .{
                .id = id,
                .presentation_group_id = wire_presentation_group(block, id),
                .tool_name = "code_action",
                .activity_kind = .read,
            } });
            const entry_id = shell.toolActivityRecord(id).?.entry_id;
            wire_tool_times(shell, entry_id, block);
            return entry_id;
        }

        fn code_action_progress(shell: *transcript_runtime.TranscriptRuntime, alloc: Allocator, id: types.ToolLifecycleId, block: Value) !void {
            _ = try shell.applyToolLifecycle(alloc, .{ .progress = .{
                .id = id,
                .text = string(field(block, "title")) orelse "",
                .full_detail = string(field(block, "source")),
            } });
        }

        fn settle_code_action(shell: *transcript_runtime.TranscriptRuntime, alloc: Allocator, id: types.ToolLifecycleId, block: Value) !bool {
            const kind = tool_outcome(block) orelse return false;
            _ = try shell.applyToolLifecycle(alloc, .{ .terminal = .{
                .id = id,
                .outcome = .{ .kind = kind, .summary = string(field(block, "title")) orelse "" },
            } });
            try shell.finishLifecycleBatch(alloc);
            return true;
        }

        fn fingerprint_code_action(block: Value) u64 {
            var hasher = std.hash.Wyhash.init(2);
            hasher.update(string(field(block, "title")) orelse "");
            hasher.update("\x00");
            hasher.update(string(field(block, "source")) orelse "");
            return hasher.final();
        }

        fn fingerprint_tool_progress(block: Value) u64 {
            var hasher = std.hash.Wyhash.init(1);
            const presentation = field(block, "presentation") orelse block;
            hasher.update(string(field(presentation, "title")) orelse "");
            hasher.update("\x00");
            hasher.update(string(field(presentation, "summary")) orelse string(field(block, "args_summary")) orelse "");
            hasher.update("\x00");
            hasher.update(tool_command(block) orelse "");
            hasher.update("\x00");
            hasher.update(string(field(block, "status")) orelse "");
            return hasher.final();
        }

        fn tool_progress(app: *App, id: types.ToolLifecycleId, block: Value) !void {
            const text = try tool_status_text(app.alloc, block);
            defer app.alloc.free(text);
            if (tool_reflow_command(block)) |command| try app.shell.setToolCommandMetadata(app.alloc, id, command, tool_title(block));
            _ = try app.shell.applyToolLifecycle(app.alloc, .{ .progress = .{ .id = id, .text = text } });
        }

        fn cached_detail(app: *App, session_id: []const u8, block: Value) ?*const ToolDetail {
            const block_id = string(field(block, "block_id")) orelse return null;
            return app.render.details.getPtr(.{ .session_id = session_id, .block_id = block_id });
        }

        fn full_arguments(app: *App, alloc: Allocator, session_id: []const u8, block: Value) !?payload_compression.BorrowedOrOwned {
            const detail = cached_detail(app, session_id, block) orelse return null;
            return detail.load_raw_input(alloc);
        }

        fn detail_output(app: *App, alloc: Allocator, session_id: []const u8, block: Value) !?payload_compression.BorrowedOrOwned {
            if (cached_detail(app, session_id, block)) |detail| {
                if (try detail.load_output_or_result(alloc)) |loaded| return loaded;
            }
            if (string(field(block, "output"))) |text| return .{ .bytes = text, .owned = false };
            return null;
        }

        fn full_output(app: *App, alloc: Allocator, block: Value) !?payload_compression.BorrowedOrOwned {
            return detail_output(app, alloc, app.session_id() orelse "", block);
        }

        fn project_command_output(app: *App, state: *BlockState, block: Value) !void {
            const output = string(field(block, "output")) orelse "";
            const elided = unsigned(field(block, "elided_bytes")) orelse 0;
            const end = elided +| @as(u64, @intCast(output.len));
            const streaming = boolean(field(block, "streaming")) orelse false;
            const call_id = string(field(block, "tool_call_id"));
            const id: ?types.ToolLifecycleId = if (call_id) |call| try lifecycle_id(app, block, call) else null;
            if (!state.projected) {
                try boundary(app);
                state.projected = true;
                state.streaming = true;
            }
            if (elided > state.command_offset) {
                const marker = try command_elision(app.alloc, app.locale, elided - state.command_offset);
                defer app.alloc.free(marker);
                try boundary(app);
                try app.shell.writeTranscriptClassified(app.alloc, &app.metrics, marker, true, .unknown_raw);
                if (state.entry_id == null) state.entry_id = app.shell.replaceableEntryId();
                state.command_offset = elided;
            }
            if (end > state.command_offset) {
                try boundary(app);
                const start: usize = @intCast(state.command_offset - elided);
                try app.shell.writeCommandOutputChunkForLifecycle(app.alloc, &app.metrics, shell_styles(app), id, .stdout, output[start..], true);
                if (state.entry_id == null) state.entry_id = app.shell.replaceableEntryId();
            }
            state.command_offset = end;
            state.output_len = output.len;
            state.output_elided = elided;
            state.fingerprint = output_fingerprint(output);
            if (!streaming and state.streaming) {
                try boundary(app);
                try app.shell.flushCommandOutputSummaryForLifecycle(app.alloc, &app.metrics, shell_styles(app), id, true);
                state.streaming = false;
            }
        }

        fn apply_command_delta(app: *App, event: Value) !void {
            if (!eql(string(field(event, "field")), "output")) return;
            const block_id = string(field(event, "block_id")) orelse return;
            const block = find_block(app, block_id) orelse return;
            if (!eql(string(field(block, "kind")), "command_output") or is_background_turn(app, string(field(block, "turn_id")))) return;
            const state = app.render.blocks.getPtr(block_id) orelse return;
            if (!state.projected) return;
            const delta = string(field(event, "delta")) orelse return;
            const output = string(field(block, "output")) orelse "";
            const elided = unsigned(field(block, "elided_bytes")) orelse 0;
            const end = elided +| @as(u64, @intCast(output.len));
            if (end <= state.command_offset) return;
            const start = end -| @as(u64, @intCast(delta.len));
            const skip: usize = @intCast(state.command_offset -| start);
            const call_id = string(field(block, "tool_call_id"));
            const id: ?types.ToolLifecycleId = if (call_id) |call| try lifecycle_id(app, block, call) else null;
            try boundary(app);
            const stream: @import("../core/tooling/command_output_content.zig").Stream = if (eql(string(field(event, "stream")), "stderr")) .stderr else .stdout;
            try app.shell.writeCommandOutputChunkForLifecycle(app.alloc, &app.metrics, shell_styles(app), id, stream, delta[skip..], true);
            if (state.entry_id == null) state.entry_id = app.shell.replaceableEntryId();
            state.command_offset = end;
            state.output_len = output.len;
            state.output_elided = elided;
            state.fingerprint = output_fingerprint(output);
        }

        fn project_diff(app: *App, block: Value) anyerror!?u32 {
            const c_alloc = std.heap.c_allocator;
            const rendering = try render_wire_diff(app.alloc, app.locale, block);
            defer app.alloc.free(rendering.preview);
            var full_owned: ?[]u8 = rendering.full;
            errdefer if (full_owned) |text| app.alloc.free(text);
            const id = app.render.next_diff_id;
            var call_id: ?[]u8 = if (string(field(block, "tool_call_id"))) |call| try app.alloc.dupe(u8, call) else null;
            errdefer if (call_id) |call| app.alloc.free(call);
            const turn = try app.render.turn_number(app.alloc, string(field(block, "turn_id")));
            var record = try DiffRecord.init(app.alloc, id, full_owned.?, turn, call_id);
            full_owned = null;
            call_id = null;
            var record_owned = true;
            errdefer if (record_owned) record.deinit(app.alloc);
            try app.render.diffs.append(app.alloc, record);
            record_owned = false;
            app.render.next_diff_id += 1;
            const wrapped = try diff_mod.wrapWithMarkers(c_alloc, id, rendering.preview);
            defer mem_utils.free(c_alloc, wrapped);
            try app.shell.writeTranscriptClassified(app.alloc, &app.metrics, wrapped, true, .diff_block);
            return app.shell.replaceableEntryId();
        }

        fn project_notice(app: *App, block: Value) anyerror!?u32 {
            const wire_value = wire_notice(block);
            if (wire_value.visibility == .full_only) {
                try app.shell.appendFullDetailRecord(app.alloc, wire_value, signed(field(block, "created_at_ms")));
                return null;
            }
            if (eql(string(field(block, "code")), "cancelled")) {
                const turn = if (string(field(block, "turn_id"))) |id| try app.render.turn_number(app.alloc, id) else null;
                return project_cancellation(&app.shell, app.alloc, &app.metrics, turn);
            }
            if (eql(string(field(block, "code")), "plan_report")) return project_plan_report(app, wire_value);
            return try app.shell.appendSemanticNotice(app.alloc, wire_value);
        }

        /// A plan paints as main's TUI did: the decision tree as a
        /// mermaid code block, then the outline as a `plan` notice.
        fn project_plan_report(app: *App, wire_value: types.SemanticNotice) anyerror!?u32 {
            const plan = split_plan_report(wire_value.body.literal);
            if (plan.diagram) |diagram| {
                try boundary(app);
                var code: assistant_presentation.CodeBlockPayload = .{ .language = try app.alloc.dupe(u8, "mermaid"), .code = &.{} };
                errdefer code.deinit(app.alloc);
                code.code = try app.alloc.dupe(u8, diagram);
                _ = try app.shell.appendAssistantCodeBlockOwned(app.alloc, code);
            }
            if (plan.outline.len == 0) return null;
            return try app.shell.appendSemanticNotice(app.alloc, .{
                .topic = "plan",
                .tone = wire_value.tone,
                .body = .{ .literal = plan.outline },
                .visibility = wire_value.visibility,
            });
        }

        fn project_question_resolution(app: *App, block: Value) anyerror!?u32 {
            const text = try render_wire_question_resolution(app.alloc, app.locale, block, app.shell.layout.cols);
            defer app.alloc.free(text);
            const entry_id = app.shell.next_entry_id;
            try app.shell.writeTranscriptClassified(app.alloc, &app.metrics, text, true, .question_resolution);
            // Like main's resumed answer card, Ctrl-O shows the ask call's
            // arguments and saved result under the card.
            if (string(field(block, "tool_call_id")) == null) return app.shell.replaceableEntryId();
            const session = app.session_id() orelse "";
            const loaded_args = try full_arguments(app, app.alloc, session, block);
            defer if (loaded_args) |value| value.deinit(app.alloc);
            const loaded_output = try detail_output(app, app.alloc, session, block);
            defer if (loaded_output) |value| value.deinit(app.alloc);
            try app.shell.attachRecordedToolDetail(
                app.alloc,
                entry_id,
                string(field(block, "name")) orelse "ask_user_question",
                .ask,
                if (loaded_args) |value| value.bytes else null,
                .completed,
                if (loaded_output) |value| value.bytes else null,
            );
            return entry_id;
        }

        fn project_subagent(app: *App, state: *BlockState, block: Value) !void {
            const child_id = string(field(block, "child_id")) orelse string(field(block, "block_id")).?;
            if (string(field(block, "session_id"))) |session| try remember_child(app, child_id, session);
            const id = try lifecycle_id(app, block, child_id) orelse return project_once(app, state, block, project_recorded_tool);
            const child_state = string(field(block, "state")) orelse "running";
            if (state.tool_phase == .none) {
                try boundary(app);
                const arguments = try child_row_arguments(app.alloc, block);
                defer app.alloc.free(arguments);
                _ = try app.shell.applyToolLifecycle(app.alloc, .{ .authoritative_started = .{
                    .id = id,
                    .reconciles_provisional_call_id = null,
                    .tool_name = "subagent",
                    .activity_kind = .subagent,
                    .arguments_json = arguments,
                } });
                state.tool_phase = .started;
                state.projected = true;
                state.entry_id = app.shell.toolActivityRecord(id).?.entry_id;
                _ = try app.shell.applyToolLifecycle(app.alloc, .{ .progress = .{ .id = id, .text = string(field(block, "title")) orelse child_id } });
            }
            if (state.tool_phase != .started) return;
            const kind = child_outcome(child_state) orelse return;
            try boundary(app);
            _ = try app.shell.applyToolLifecycle(app.alloc, .{ .terminal = .{
                .id = id,
                .outcome = .{ .kind = kind, .summary = string(field(block, "title")) orelse child_id },
                .result = string(field(block, "outcome")),
            } });
            try app.shell.finishLifecycleBatch(app.alloc);
            state.tool_phase = .settled;
        }

        /// Main opens one transcript turn per root turn, attributing every
        /// entry to it, so the viewer draws `Turn N` rules and its position.
        fn enter_turn(app: *App, block: Value) !void {
            const turn_id = string(field(block, "turn_id")) orelse return;
            if (field(block, "queued")) |queued| if (queued != .null) return;
            const number = try app.render.turn_number(app.alloc, turn_id);
            if (number <= app.render.transcript_turn) return;
            // Paced text of the previous turn keeps that turn's attribution.
            try boundary(app);
            app.render.transcript_turn = number;
            app.shell.beginTranscriptTurn(number, signed(field(block, "created_at_ms")));
        }

        /// The turn's checklist, which main's turn rule summarizes.
        fn turn_checklist(app: *App, turn_id: ?[]const u8) !?ChecklistProjection {
            const id = turn_id orelse return null;
            const snapshot = app.snapshot() orelse return null;
            for (array(field(snapshot, "blocks"))) |block| {
                if (BlockKind.parse(string(field(block, "kind")) orelse "") != .checklist) continue;
                if (eql(string(field(block, "turn_id")), id)) return try ChecklistProjection.init(app.alloc, block);
            }
            return null;
        }

        fn project_turn_summary(app: *App, block: Value) anyerror!?u32 {
            const summary = turn_summary_of(block);
            // Main closes a turn with its evidence card, then the usage row.
            if (field(block, "evidence")) |evidence| if (evidence == .object) {
                if (try evidence_notice(app.alloc, evidence)) |semantic| {
                    defer types.freeSemanticNotice(app.alloc, semantic);
                    _ = try app.shell.appendSemanticNotice(app.alloc, semantic);
                }
            };
            const id = try app.shell.appendTurnSummaryEntry(app.alloc, summary);
            var checklist = try turn_checklist(app, string(field(block, "turn_id")));
            defer if (checklist) |*value| value.deinit(app.alloc);
            app.shell.finishTranscriptTurn(if (checklist) |*value| value.value() else null, summary.turn_duration_ms);
            return id;
        }

        fn project_checklist(app: *App, block: Value) anyerror!?u32 {
            var checklist = try ChecklistProjection.init(app.alloc, block);
            defer checklist.deinit(app.alloc);
            const first = app.shell.next_entry_id;
            try app.shell.appendTurnOutline(app.alloc, checklist.value(), null);
            return if (app.shell.next_entry_id != first) first else null;
        }

        /// The host welcome block is the same localized wordmark the
        /// bootstrap paints; it never duplicates an existing welcome entry.
        fn project_welcome(app: *App, _: Value) anyerror!?u32 {
            for (app.shell.entries.items) |*entry| switch (entry.*) {
                .raw_bytes => |raw| if (raw.class == .welcome) return entry.id(),
                else => {},
            };
            const welcome = try ui_render.welcomeMessage(app.alloc, app.locale);
            defer app.alloc.free(welcome);
            try app.shell.writeTranscriptClassified(app.alloc, &app.metrics, welcome, true, .welcome);
            return app.shell.replaceableEntryId();
        }

        /// The card reflows from the retained block JSON at every width.
        fn project_visual(app: *App, block: Value) anyerror!?u32 {
            const json = try std.json.Stringify.valueAlloc(app.alloc, block, .{});
            errdefer app.alloc.free(json);
            return try app.shell.appendVisualCardOwned(app.alloc, json);
        }

        fn project_unknown(app: *App, block: Value) anyerror!?u32 {
            const line = try muted_raw_line(app.alloc, block);
            defer app.alloc.free(line);
            try app.shell.writeTranscriptClassified(app.alloc, &app.metrics, line, true, .unknown_raw);
            return app.shell.replaceableEntryId();
        }

        fn terminal_safe(text: []const u8) []const u8 {
            const end = std.mem.findScalar(u8, text, 0x1b) orelse text.len;
            return text[0..end];
        }

        // -- events / details ------------------------------------------------

        fn finish_tool_turn(app: *App, event: Value) !void {
            const turn_id = string(field(event, "turn_id")) orelse return;
            if (is_background_turn(app, turn_id)) return;
            // A completion may precede any visible tool; it cannot invent one.
            const local_turn = app.render.turns.get(turn_id) orelse return;
            const outcome = string(field(event, "outcome")) orelse return;
            const presentation_outcome: types.TurnPresentationOutcome = if (eql(outcome, "completed"))
                .completed
            else if (eql(outcome, "cancelled"))
                .interrupted
            else if (eql(outcome, "failed"))
                .failed
            else
                return;
            _ = try app.shell.applyToolLifecycle(app.alloc, .{ .turn_finished = .{ .turn_id = local_turn, .outcome = presentation_outcome } });
            try app.shell.finishLifecycleBatch(app.alloc);
        }

        pub fn on_session_event(app: *App, event: Value) !void {
            const kind = string(field(event, "type")) orelse return;
            if (boolean(field(event, "background")) orelse false) {
                try apply_background_event(app, event);
                return;
            }
            if (std.mem.eql(u8, kind, "block_text_delta")) try apply_command_delta(app, event);
            if (std.mem.eql(u8, kind, "status")) Footer.compaction_status_changed(app);
            if (std.mem.eql(u8, kind, "turn_finished")) try finish_tool_turn(app, event);
            if (std.mem.eql(u8, kind, "blocks_reset")) {
                app.render.rebuild_pending = true;
                try sync(app);
                return;
            }
            if (std.mem.eql(u8, kind, "children")) {
                switch (app.render.detail_target) {
                    .child => |session| {
                        for (array(field(event, "children"))) |child| {
                            if (eql(string(field(child, "session_id")), session)) {
                                if (!app.render.detail_inflight) {
                                    app.render.detail_inflight = true;
                                    try app.request_child_snapshot(session);
                                }
                                break;
                            }
                        }
                    },
                    else => {},
                }
                try refresh_subagent_details(app);
                app.shell.refreshFullTranscriptSubagents();
            }
            if (std.mem.eql(u8, kind, "background")) try refresh_background_rows(app);
            if (std.mem.eql(u8, kind, "notice")) {
                const level = string(field(event, "level")) orelse "info";
                const text = string(field(event, "text")) orelse return;
                // Compaction outcomes are transient footer feedback, not history.
                if (eql(string(field(event, "code")), "compact")) return Footer.compaction_notice(app, level, text);
                const inline_visible = wire_notice(event).visibility == .compact_and_full;
                try add_local_notice(app, string(field(event, "code")) orelse "reirin", tone_for_level(level), text, inline_visible);
            }
        }

        /// Child state rides on a subagent call's detail. A child that settles
        /// or advances re-reads every root subagent call whose detail is loaded.
        fn refresh_subagent_details(app: *App) !void {
            const session = app.session_id() orelse return;
            const snapshot = app.snapshot() orelse return;
            for (array(field(snapshot, "blocks"))) |block| {
                if (!eql(string(field(block, "kind")), "tool") or !eql(string(field(block, "name")), "subagent")) continue;
                const block_id = string(field(block, "block_id")) orelse continue;
                const detail = app.render.details.getPtr(.{ .session_id = session, .block_id = block_id }) orelse continue;
                if (detail.inflight or !detail.loaded) continue;
                app.request_block_detail_for_session(session, block_id) catch |err| switch (@as(anyerror, err)) {
                    error.TooManyRequests, error.OutboundQueueFull, error.ClientDisconnected => break,
                    else => return err,
                };
                detail.inflight = true;
            }
        }

        /// Main's in-process child lookup, answered from the host's block detail.
        pub fn subagent_activity_resolver(app: *App) subagent_detail.ActivityResolver {
            return .{ .context = app, .resolve_fn = resolve_subagent_activity };
        }

        fn resolve_subagent_activity(raw: *anyopaque, alloc: Allocator, root_turn_id: u64, call_id: []const u8, _: ?[]const u8, _: ?[]const u8) anyerror!?subagent_detail.ChildActivity {
            const app: *App = @ptrCast(@alignCast(raw));
            const session = app.session_id() orelse return null;
            const snapshot = app.snapshot() orelse return null;
            for (array(field(snapshot, "blocks"))) |block| {
                if (!eql(string(field(block, "tool_call_id")), call_id)) continue;
                const turn_id = string(field(block, "turn_id")) orelse continue;
                if (app.render.turns.get(turn_id) != root_turn_id) continue;
                const block_id = string(field(block, "block_id")) orelse return null;
                const detail = app.render.details.get(.{ .session_id = session, .block_id = block_id }) orelse return null;
                return if (detail.subagent) |activity| try clone_child_activity(alloc, activity) else null;
            }
            return null;
        }

        const max_inflight_details: usize = 32;
        const max_pending_for_details: usize = 256;
        const max_cached_details: usize = 128;
        const max_cached_detail_bytes: usize = 8 * 1024 * 1024;

        fn ensure_detail(app: *App, session_id: []const u8, block_id: []const u8) !*ToolDetail {
            const lookup: DetailKey = .{ .session_id = session_id, .block_id = block_id };
            app.render.detail_clock +%= 1;
            if (app.render.details.getPtr(lookup)) |detail| {
                detail.last_used = app.render.detail_clock;
                return detail;
            }
            const session = try app.alloc.dupe(u8, session_id);
            errdefer app.alloc.free(session);
            const block = try app.alloc.dupe(u8, block_id);
            errdefer app.alloc.free(block);
            try app.render.details.putNoClobber(app.alloc, .{ .session_id = session, .block_id = block }, .{
                .last_used = app.render.detail_clock,
            });
            return app.render.details.getPtr(lookup).?;
        }

        fn session_details_throttled(app: *App, session_id: []const u8) bool {
            if (eql(app.session_id(), session_id)) {
                return app.render.root_details_throttled or app.render.background_details_throttled;
            }
            return switch (app.render.detail_target) {
                .child => |open| std.mem.eql(u8, open, session_id) and app.render.child_details_throttled,
                else => false,
            };
        }

        fn detail_entry_is_active_session(app: *App, session_id: []const u8) bool {
            if (eql(app.session_id(), session_id)) return true;
            return switch (app.render.detail_target) {
                .child => |open| std.mem.eql(u8, open, session_id),
                else => false,
            };
        }

        fn clear_stale_session_details(app: *App) void {
            while (true) {
                var stale_key: ?DetailKey = null;
                var iterator = app.render.details.iterator();
                while (iterator.next()) |entry| {
                    if (entry.value_ptr.inflight) continue;
                    if (detail_entry_is_active_session(app, entry.key_ptr.session_id)) continue;
                    stale_key = entry.key_ptr.*;
                    break;
                }
                const key = stale_key orelse break;
                if (app.render.details.fetchRemove(key)) |removed| {
                    app.alloc.free(removed.key.session_id);
                    app.alloc.free(removed.key.block_id);
                    var value = removed.value;
                    value.deinit(app.alloc);
                }
            }
            if (app.render.details.count() == 0 and app.render.details.capacity() > State.max_retained_collection_capacity) {
                app.render.details.clearAndFree(app.alloc);
            }
        }

        fn evict_details_if_needed(app: *App, keep_session_id: []const u8, keep_block_id: []const u8) void {
            var count: usize = app.render.details.count();
            var total_bytes: usize = 0;
            var sum_it = app.render.details.iterator();
            while (sum_it.next()) |entry| {
                total_bytes +|= entry.key_ptr.session_id.len + entry.key_ptr.block_id.len + entry.value_ptr.retained_bytes();
            }
            while (count > max_cached_details or total_bytes > max_cached_detail_bytes) {
                var victim_key: ?DetailKey = null;
                var victim_active = true;
                var victim_used: u64 = std.math.maxInt(u64);
                var it = app.render.details.iterator();
                while (it.next()) |entry| {
                    if (entry.value_ptr.inflight) continue;
                    if (std.mem.eql(u8, entry.key_ptr.session_id, keep_session_id) and
                        std.mem.eql(u8, entry.key_ptr.block_id, keep_block_id)) continue;
                    if (session_details_throttled(app, entry.key_ptr.session_id)) continue;
                    const active = detail_entry_is_active_session(app, entry.key_ptr.session_id);
                    const better = victim_key == null or
                        (!active and victim_active) or
                        (active == victim_active and entry.value_ptr.last_used < victim_used);
                    if (better) {
                        victim_key = entry.key_ptr.*;
                        victim_active = active;
                        victim_used = entry.value_ptr.last_used;
                    }
                }
                const key = victim_key orelse break;
                const removed = app.render.details.fetchRemove(key) orelse break;
                const removed_bytes = removed.key.session_id.len + removed.key.block_id.len + removed.value.retained_bytes();
                app.alloc.free(removed.key.session_id);
                app.alloc.free(removed.key.block_id);
                var value = removed.value;
                value.deinit(app.alloc);
                count -|= 1;
                total_bytes -|= removed_bytes;
            }
        }

        const DetailThrottleTarget = enum { root, child, background };

        fn inflight_detail_count(app: *const App, session_id: []const u8) usize {
            var count: usize = 0;
            var iterator = app.render.details.iterator();
            while (iterator.next()) |entry| {
                if (entry.value_ptr.inflight and std.mem.eql(u8, entry.key_ptr.session_id, session_id)) count += 1;
            }
            return count;
        }

        pub fn clear_detail_inflight(app: *App, session_id: []const u8, block_id: []const u8) void {
            if (app.render.details.getPtr(.{ .session_id = session_id, .block_id = block_id })) |detail| {
                detail.inflight = false;
            }
        }

        /// Opening a full conversation is the lazy boundary, never live sync.
        fn request_details(app: *App, session_id: []const u8, blocks: []const Value) !void {
            return request_details_for(app, session_id, blocks, .root);
        }

        fn request_details_for(app: *App, session_id: []const u8, blocks: []const Value, target: DetailThrottleTarget) !void {
            var inflight = inflight_detail_count(app, session_id);
            var throttled = false;
            for (blocks) |block| {
                const kind = string(field(block, "kind"));
                // A resumed answer card carries its ask call's detail; a
                // settled command whose head left the inline tail carries its
                // full saved output.
                const overflowed_command = eql(kind, "command_output") and
                    (unsigned(field(block, "elided_bytes")) orelse 0) > 0 and
                    !(boolean(field(block, "streaming")) orelse false);
                if (!eql(kind, "tool") and !overflowed_command and !(eql(kind, "question_resolution") and string(field(block, "tool_call_id")) != null)) continue;
                const block_id = string(field(block, "block_id")) orelse continue;
                const detail = try ensure_detail(app, session_id, block_id);
                const settled = !eql(kind, "tool") or tool_outcome(block) != null;
                if (detail.inflight or (detail.loaded and detail.settled == settled)) continue;
                if (inflight >= max_inflight_details) {
                    throttled = true;
                    break;
                }
                if (comptime @hasField(App, "pending")) {
                    if (app.pending.count() >= max_pending_for_details) {
                        throttled = true;
                        break;
                    }
                }
                app.request_block_detail_for_session(session_id, block_id) catch |err| switch (@as(anyerror, err)) {
                    error.TooManyRequests, error.OutboundQueueFull, error.ClientDisconnected => {
                        throttled = true;
                        break;
                    },
                    else => return err,
                };
                detail.inflight = true;
                detail.settled = settled;
                inflight += 1;
            }
            switch (target) {
                .root => app.render.root_details_throttled = throttled,
                .child => app.render.child_details_throttled = throttled,
                .background => app.render.background_details_throttled = throttled,
            }
        }

        fn resume_throttled_details(app: *App, session_id: []const u8, root: bool, child: bool) !void {
            if (root) {
                if (app.render.root_details_throttled and app.shell.fullTranscriptActive()) {
                    if (app.snapshot()) |snapshot| try request_details_for(app, session_id, array(field(snapshot, "blocks")), .root);
                }
                if (app.render.background_details_throttled and app.render.detail_target == .background) {
                    if (app.render.background_store) |*bg| if (bg.snapshot) |bg_snap| {
                        try request_details_for(app, session_id, array(field(bg_snap, "blocks")), .background);
                    };
                }
            } else if (child and app.render.child_details_throttled) {
                if (app.render.child_snapshot) |parsed| try request_details_for(app, session_id, array(field(parsed.value, "blocks")), .child);
            }
        }

        /// The root tool row a command output block belongs to.
        fn command_tool_entry(app: *App, block_id: []const u8) ?u32 {
            const snapshot = app.snapshot() orelse return null;
            const blocks = array(field(snapshot, "blocks"));
            const call_id = for (blocks) |block| {
                if (eql(string(field(block, "block_id")), block_id)) break string(field(block, "tool_call_id")) orelse return null;
            } else return null;
            for (blocks) |block| {
                if (!eql(string(field(block, "kind")), "tool") or !eql(string(field(block, "tool_call_id")), call_id)) continue;
                const state = app.render.blocks.get(string(field(block, "block_id")) orelse continue) orelse continue;
                return state.entry_id;
            }
            return null;
        }

        pub fn apply_block_detail(app: *App, session_id: []const u8, block_id: []const u8, result: Value) !void {
            // A closed child's pending request still settles its cache entry,
            // so reopening cannot remain stuck behind an abandoned inflight bit.
            const root = eql(app.session_id(), session_id);
            const child = switch (app.render.detail_target) {
                .child => |open| std.mem.eql(u8, open, session_id),
                else => false,
            };
            if (!root and !child and !app.render.details.contains(.{ .session_id = session_id, .block_id = block_id })) return;
            var replacement = try ToolDetail.from_wire(app.alloc, result);
            errdefer replacement.deinit(app.alloc);
            const detail = try ensure_detail(app, session_id, block_id);
            replacement.settled = detail.settled;
            replacement.last_used = detail.last_used;
            detail.deinit(app.alloc);
            detail.* = replacement;
            replacement = .{};
            if (root) {
                // Detail is metadata of the existing entry, not a change to
                // transcript history. Replaying would close Ctrl+O and lose
                // its scroll/bookmark as lazy responses arrive.
                if (app.render.blocks.get(block_id)) |block| {
                    if (block.kind == .command_output) {
                        if (command_tool_entry(app, block_id)) |entry_id| try app.shell.attachHostToolDetail(app.alloc, entry_id, string(field(result, "output")), null);
                    } else if (block.entry_id) |entry_id| {
                        _ = try app.shell.hydrateToolDetail(app.alloc, entry_id, string(field(result, "raw_input")), string(field(result, "raw_result")) orelse string(field(result, "output")));
                        try app.shell.attachHostToolDetail(app.alloc, entry_id, null, detail.result_unavailable);
                    }
                }
                if (detail.subagent != null) app.shell.refreshFullTranscriptSubagents();
                switch (app.render.detail_target) {
                    .background => try present_detail(app),
                    // The open child's state and live calls ride on its call.
                    .child => if (detail.subagent != null and app.render.child_call != null and app.render.child_snapshot != null) try present_detail(app),
                    .none => {},
                }
            } else if (child) try present_detail(app);
            try resume_throttled_details(app, session_id, root, child);
            evict_details_if_needed(app, session_id, block_id);
            app.shell.render_requests.request(.modal);
        }

        /// True when the failure is reported. A running child's unflushed
        /// detail is unavailable by contract: it stays unloaded, so the next
        /// child snapshot asks again, and the open view is left as it is.
        pub fn block_detail_failed(app: *App, session_id: []const u8, block_id: []const u8) bool {
            const root = eql(app.session_id(), session_id);
            const child = switch (app.render.detail_target) {
                .child => |open| std.mem.eql(u8, open, session_id),
                else => false,
            };
            if (app.render.details.getPtr(.{ .session_id = session_id, .block_id = block_id })) |detail| {
                detail.inflight = false;
                detail.loaded = root;
            }
            resume_throttled_details(app, session_id, root, child) catch {};
            if (!root) return false;
            add_local_notice(app, "transcript", .@"error", i18n.app_input.text(app.locale, .full_transcript_preparation_failed), true) catch {};
            return true;
        }

        fn reload_background(app: *App, turn_id: []const u8) !void {
            if (app.render.detail_inflight) return;
            clear_background_events(app);
            app.render.detail_inflight = true;
            errdefer app.render.detail_inflight = false;
            try app.request_background_snapshot(turn_id);
        }

        fn apply_background_event(app: *App, event: Value) !void {
            const turn_id = switch (app.render.detail_target) {
                .background => |open| open,
                else => return,
            };
            if (!eql(string(field(event, "turn_id")), turn_id)) return;
            if (app.render.detail_inflight) {
                if (!app.render.background_budget.admit(event)) {
                    // The arriving snapshot is refetched; nothing more is kept.
                    app.render.background_events.clearRetainingCapacity();
                    _ = app.render.background_event_arena.reset(.free_all);
                    return;
                }
                const owned = try blob_fetch.cloneInArena(app.render.background_event_arena.allocator(), event);
                try app.render.background_events.append(app.alloc, owned);
                return;
            }
            if (eql(string(field(event, "type")), "background_updated")) return reload_background(app, turn_id);
            const store = if (app.render.background_store) |*value| value else return reload_background(app, turn_id);
            switch (try store.apply_event(event)) {
                .ignored => return,
                .reattach => return reload_background(app, turn_id),
                .applied => {},
            }
            if (app.session_id()) |session| try request_details_for(app, session, array(field(store.snapshot.?, "blocks")), .background);
            try present_detail(app);
        }

        pub fn apply_background_snapshot(app: *App, turn_id: []const u8, result: Value) !void {
            switch (app.render.detail_target) {
                .background => |open| if (!std.mem.eql(u8, open, turn_id)) return,
                else => return,
            }
            var replacement = client_store.BackgroundStore.init(app.alloc);
            errdefer replacement.deinit();
            try replacement.apply_snapshot(result);
            if (!eql(replacement.turn_id(), turn_id)) return error.InvalidBackgroundSnapshot;
            var refresh = app.render.background_budget.exhausted;
            if (!refresh) for (app.render.background_events.items) |event| {
                if (eql(string(field(event, "type")), "background_updated") and (unsigned(field(event, "seq")) orelse 0) > (replacement.seq() orelse 0)) {
                    refresh = true;
                    break;
                }
                if (try replacement.apply_event(event) == .reattach) {
                    refresh = true;
                    break;
                }
            };
            if (app.render.background_store) |*old| old.deinit();
            app.render.background_store = replacement;
            replacement = client_store.BackgroundStore.init(app.alloc);
            clear_background_events(app);
            app.render.detail_inflight = false;
            if (refresh) return reload_background(app, turn_id);
            if (app.session_id()) |session| try request_details_for(app, session, array(field(app.render.background_store.?.snapshot.?, "blocks")), .background);
            try present_detail(app);
        }

        fn clear_background_events(app: *App) void {
            app.render.background_events.clearRetainingCapacity();
            _ = app.render.background_event_arena.reset(.free_all);
            app.render.background_budget = .{};
        }

        pub fn background_snapshot_failed(app: *App, turn_id: []const u8) void {
            switch (app.render.detail_target) {
                .background => |open| if (!std.mem.eql(u8, open, turn_id)) return,
                else => return,
            }
            _ = close_detail(app);
            add_local_notice(app, "transcript", .@"error", i18n.app_input.text(app.locale, .full_transcript_preparation_failed), true) catch {};
        }

        pub fn apply_child_snapshot(app: *App, child_session_id: []const u8, result: Value) !void {
            switch (app.render.detail_target) {
                .child => |open| if (!std.mem.eql(u8, open, child_session_id)) return,
                else => return,
            }
            app.render.detail_inflight = false;
            const snapshot = field(result, "snapshot") orelse result;
            var out = std.Io.Writer.Allocating.init(app.alloc);
            defer out.deinit();
            try std.json.Stringify.value(snapshot, .{}, &out.writer);
            const parsed = try std.json.parseFromSlice(Value, app.alloc, out.written(), .{ .allocate = .alloc_always });
            if (app.render.child_snapshot) |*old| old.deinit();
            app.render.child_snapshot = parsed;
            try request_details_for(app, child_session_id, array(field(parsed.value, "blocks")), .child);
            try present_detail(app);
        }

        pub fn child_snapshot_failed(app: *App, child_session_id: []const u8) void {
            switch (app.render.detail_target) {
                .child => |open| if (!std.mem.eql(u8, open, child_session_id)) return,
                else => return,
            }
            app.render.detail_inflight = false;
            _ = app.shell.closeFullTranscriptAgentView();
            app.render.detail_target.deinit(app.alloc);
            if (app.render.child_snapshot) |*old| old.deinit();
            app.render.child_snapshot = null;
            if (app.render.child_call) |*old| old.deinit(app.alloc);
            app.render.child_call = null;
            app.shell.render_requests.request(.modal);
            add_local_notice(app, "transcript", .@"error", i18n.app_input.text(app.locale, .full_transcript_preparation_failed), true) catch {};
        }

        // -- Ctrl+O detail views ---------------------------------------------

        fn refresh_background_rows(app: *App) !void {
            const snapshot = app.snapshot() orelse return;
            const background = array(field(snapshot, "background"));
            const rows = try app.alloc.alloc(transcript_runtime.BackgroundTurnRow, background.len);
            var filled: usize = 0;
            errdefer {
                for (rows[0..filled]) |*row| row.deinit(app.alloc);
                app.alloc.free(rows);
            }
            for (background) |turn| {
                const turn_id = string(field(turn, "turn_id")) orelse continue;
                const state_name = string(field(turn, "state")) orelse "running";
                rows[filled] = .{
                    .id = try app.render.detail_turn_number(app.alloc, turn_id),
                    .state = if (std.mem.eql(u8, state_name, "completed")) .completed else if (std.mem.eql(u8, state_name, "failed")) .failed else if (std.mem.eql(u8, state_name, "cancelled")) .cancelled else .running,
                    .request = try app.alloc.dupe(u8, terminal_safe(string(field(turn, "title")) orelse turn_id)),
                };
                filled += 1;
            }
            const owned = if (filled == rows.len) rows else try app.alloc.realloc(rows, filled);
            if (app.shell.replaceFullTranscriptBackgroundTurns(app.alloc, owned)) app.shell.render_requests.request(.modal);
        }

        fn turn_id_for(app: *App, number: u64) ?[]const u8 {
            var iterator = app.render.detail_turns.iterator();
            while (iterator.next()) |entry| if (entry.value_ptr.* == number) return entry.key_ptr.*;
            return null;
        }

        fn open_background_detail(app: *App, turn_number: u64) !void {
            const turn_id = turn_id_for(app, turn_number) orelse return;
            const owned = try app.alloc.dupe(u8, turn_id);
            app.render.detail_target.deinit(app.alloc);
            app.render.detail_target = .{ .background = owned };
            if (app.render.background_store) |*old| old.deinit();
            app.render.background_store = null;
            app.render.detail_inflight = false;
            try reload_background(app, owned);
        }

        /// Takes ownership of `call`, the selected parent call's identity.
        fn open_child_detail(app: *App, call_id: []const u8, call: ?ChildCall) !void {
            var pending = call;
            defer if (pending) |*value| value.deinit(app.alloc);
            const child_id = try child_id_for_call(app, call_id) orelse return;
            const session = app.render.child_sessions.get(child_id) orelse return;
            const owned = try app.alloc.dupe(u8, session);
            app.render.detail_target.deinit(app.alloc);
            app.render.detail_target = .{ .child = owned };
            if (app.render.child_snapshot) |*old| old.deinit();
            app.render.child_snapshot = null;
            if (app.render.child_call) |*old| old.deinit(app.alloc);
            app.render.child_call = pending;
            pending = null;
            app.render.detail_inflight = true;
            errdefer app.render.detail_inflight = false;
            try app.request_child_snapshot(owned);
        }

        /// Rebuilds the open detail view from its authorized wire snapshot.
        fn refresh_detail_view(app: *App) !void {
            // New blocks and a running tool's terminal result need hydration
            // only while the full conversation is explicitly open.
            if (app.shell.fullTranscriptActive()) {
                if (app.snapshot()) |snapshot| if (app.session_id()) |session| {
                    try request_details(app, session, array(field(snapshot, "blocks")));
                };
            }
            switch (app.render.detail_target) {
                .background => try present_detail(app),
                .none, .child => {},
            }
        }

        const DetailHeader = struct {
            title: []const u8,
            running: bool,
            state: transcript_runtime.BackgroundTurnRow.State,
            started_at_ms: ?i64 = null,
            background_turn_id: ?u64 = null,
            /// Main's trailing `agent` notice: still running with the turn's
            /// calls, or how the user cancelled it. Empty for none.
            notice: []const u8 = "",
        };

        /// Main's in-progress and cancelled child notice body.
        fn write_child_notice(writer: *std.Io.Writer, locale: i18n.Locale, activity: subagent_detail.ChildActivity) !void {
            if (activity.running) {
                // Saved history holds finished turns only; the live calls
                // show the turn in progress.
                try writer.writeAll(session_messages.text(locale, .agent_running));
                for (activity.calls) |row| {
                    try writer.writeByte('\n');
                    var localized_row = row;
                    localized_row.locale = locale;
                    try subagent_detail.writeCallRow(writer, localized_row);
                }
            } else if (activity.settled == .cancelled) {
                try writer.writeAll(if (activity.user_cancelled) i18n.tools.text(locale, .cancelled_by_you) else i18n.tools.text(locale, .cancelled));
            }
        }

        fn detail_row_state(name: []const u8) transcript_runtime.BackgroundTurnRow.State {
            if (std.mem.eql(u8, name, "completed") or std.mem.eql(u8, name, "done")) return .completed;
            if (std.mem.eql(u8, name, "failed")) return .failed;
            if (std.mem.eql(u8, name, "cancelled")) return .cancelled;
            if (std.mem.eql(u8, name, "interrupted")) return .interrupted;
            return .running;
        }

        fn present_detail(app: *App) !void {
            var blocks: []const Value = &.{};
            var header: DetailHeader = undefined;
            var child_notice: std.Io.Writer.Allocating = .init(app.alloc);
            defer child_notice.deinit();
            switch (app.render.detail_target) {
                .none => return,
                .background => |turn_id| {
                    const snapshot = app.snapshot() orelse return;
                    header = .{ .title = turn_id, .running = false, .state = .completed, .background_turn_id = try app.render.detail_turn_number(app.alloc, turn_id) };
                    for (array(field(snapshot, "background"))) |turn| if (eql(string(field(turn, "turn_id")), turn_id)) {
                        const state_name = string(field(turn, "state")) orelse "running";
                        header.title = string(field(turn, "title")) orelse turn_id;
                        header.running = std.mem.eql(u8, state_name, "running") or std.mem.eql(u8, state_name, "waiting");
                        header.state = detail_row_state(state_name);
                        // Older daemons used zero for an unknown start.
                        if (signed(field(turn, "started_at_ms"))) |started| {
                            if (started > 0) header.started_at_ms = started;
                        }
                    };
                    const store = app.render.background_store orelse return;
                    const detail = store.snapshot orelse return;
                    if (!eql(store.turn_id(), turn_id)) return;
                    blocks = array(field(detail, "blocks"));
                },
                .child => |session| {
                    const parsed = app.render.child_snapshot orelse return;
                    const summary = field(parsed.value, "session") orelse Value.null;
                    var running = boolean(field(summary, "running")) orelse false;
                    var state_name: []const u8 = if (running) "running" else "completed";
                    var title = string(field(summary, "title")) orelse session;
                    if (app.snapshot()) |parent| for (array(field(parent, "children"))) |child| {
                        if (!eql(string(field(child, "session_id")), session)) continue;
                        state_name = string(field(child, "state")) orelse state_name;
                        title = string(field(child, "name")) orelse string(field(child, "title")) orelse title;
                    };
                    var state = detail_row_state(state_name);
                    if (app.render.child_call) |call| {
                        // Main's view names the parent call's `agent N` and
                        // follows that call's work, not the child's latest phase.
                        title = call.name;
                        if (try resolve_subagent_activity(app, app.alloc, call.root_turn_id, call.call_id, null, null)) |found| {
                            var activity = found;
                            defer activity.deinit(app.alloc);
                            running = activity.running;
                            state = if (activity.running) .running else if (activity.settled) |settled| switch (settled) {
                                .running, .done => .completed,
                                .failed => .failed,
                                .cancelled => .cancelled,
                            } else .completed;
                            try write_child_notice(&child_notice.writer, app.locale, activity);
                        }
                    }
                    header = .{ .title = title, .running = running, .state = state, .notice = child_notice.written() };
                    blocks = array(field(parsed.value, "blocks"));
                },
            }
            const view = try build_agent_view(app, blocks, null, header);
            if (app.shell.fullTranscriptAgentView() != null) {
                app.shell.replaceFullTranscriptAgentView(view);
            } else {
                app.shell.openFullTranscriptAgentView(view);
            }
            app.shell.render_requests.request(.modal);
        }

        fn build_agent_view(app: *App, blocks: []const Value, turn_filter: ?[]const u8, header: DetailHeader) !*transcript_runtime.AgentView {
            var projection = try resume_projection.ResumeProjection.initEmpty(app.alloc, &app.shell, 0, 1);
            defer projection.deinit();
            const session_id = switch (app.render.detail_target) {
                .child => |session| session,
                else => app.session_id() orelse "",
            };
            var cursor: DetailCursor = .{ .app = app, .projection = &projection, .session_id = session_id };
            defer cursor.deinit();
            var completed_at: ?i64 = null;
            for (blocks) |block| {
                if (turn_filter) |turn| if (!eql(string(field(block, "turn_id")), turn)) continue;
                if (BlockKind.parse(string(field(block, "kind")) orelse "") == .turn_summary) {
                    completed_at = signed(field(block, "created_at_ms"));
                }
                try cursor.project(block);
            }
            if (header.notice.len > 0) {
                projection.setCreatedAtMs(0);
                _ = try projection.appendNotice(.{ .topic = "agent", .tone = .information, .body = .{ .literal = header.notice }, .visibility = .full_only });
            }
            try projection.finalizeLivePresentation();
            const title = try app.alloc.dupe(u8, terminal_safe(header.title));
            errdefer app.alloc.free(title);
            const call_id = try app.alloc.alloc(u8, 0);
            errdefer app.alloc.free(call_id);
            const view = try app.alloc.create(transcript_runtime.AgentView);
            const pending_diffs = projection.takePendingDiffs();
            view.* = .{
                .alloc = app.alloc,
                .runtime = projection.intoRuntime(),
                .parent_entry_id = 0,
                .background_turn_id = header.background_turn_id,
                .call_id = call_id,
                .agent = null,
                .title = title,
                .parent_viewport = undefined,
                .running = header.running,
                .detail_state = header.state,
                .started_at_ms = header.started_at_ms,
                .elapsed_ms = if (!header.running) if (header.started_at_ms) |started| if (completed_at) |done| @max(0, done -| started) else null else null else null,
                .pending_diffs = pending_diffs,
            };
            return view;
        }

        /// Projects wire blocks into a detached Ctrl+O conversation with the
        /// same mapping the live transcript uses, without pacing.
        const DetailCursor = struct {
            app: *App,
            projection: *resume_projection.ResumeProjection,
            session_id: []const u8,
            metrics: types.Metrics = .{},
            markdown: ?assistant_presentation.MarkdownProcessor = null,
            /// Host turn of the open transcript turn; borrows the blocks.
            turn_id: ?[]const u8 = null,
            checklist: ?ChecklistProjection = null,

            fn deinit(self: *DetailCursor) void {
                if (self.markdown) |*processor| processor.deinit(self.app.alloc);
                if (self.checklist) |*checklist| checklist.deinit(self.app.alloc);
            }

            fn runtime(self: *DetailCursor) *transcript_runtime.TranscriptRuntime {
                return &self.projection.runtime;
            }

            fn recorded_tool(self: *DetailCursor, block: Value) !void {
                const line = try recorded_tool_line(self.app, block);
                defer self.app.alloc.free(line);
                const entry_id = try self.projection.appendRawClassified(line, .tool_status);
                try attach_recorded_tool(self.app, self.runtime(), self.session_id, entry_id, block);
            }

            fn project(self: *DetailCursor, block: Value) !void {
                const app = self.app;
                self.projection.setCreatedAtMs(signed(field(block, "created_at_ms")) orelse 0);
                if (string(field(block, "turn_id"))) |turn_id| if (!eql(self.turn_id, turn_id)) {
                    self.turn_id = turn_id;
                    if (self.checklist) |*checklist| checklist.deinit(app.alloc);
                    self.checklist = null;
                    self.projection.beginTranscriptTurn(null, signed(field(block, "created_at_ms")));
                };
                switch (BlockKind.parse(string(field(block, "kind")) orelse "unknown")) {
                    .context, .welcome => {},
                    .user => {
                        if (field(block, "queued")) |queued| if (queued != .null) return;
                        var card = try WireUserCard.init(app.alloc, block, "images");
                        defer card.deinit();
                        _ = try self.projection.appendUserTurn(card.turn, card.skill_tokens);
                    },
                    .assistant => try self.markdown_text(string(field(block, "text")) orelse ""),
                    .tool => {
                        const call_id = string(field(block, "tool_call_id")) orelse string(field(block, "block_id")) orelse "";
                        const name = string(field(block, "name")) orelse "tool";
                        const id = try detail_lifecycle_id(app, block, call_id) orelse return self.recorded_tool(block);
                        const args = try full_arguments(app, app.alloc, self.session_id, block);
                        defer if (args) |value| value.deinit(app.alloc);
                        _ = try self.runtime().applyToolLifecycle(app.alloc, .{ .authoritative_started = .{
                            .id = id,
                            .reconciles_provisional_call_id = null,
                            .tool_name = name,
                            .activity_kind = wire_activity_kind(block),
                            .presentation_group_id = wire_presentation_group(block, id),
                            .arguments_json = if (args) |value| value.bytes else null,
                        } });
                        if (captured_shell_run(block)) self.runtime().markCapturedCommand(id);
                        if (tool_reflow_command(block)) |command| try self.runtime().setToolCommandMetadata(app.alloc, id, command, tool_title(block));
                        const text = try tool_status_text(app.alloc, block);
                        defer app.alloc.free(text);
                        _ = try self.runtime().applyToolLifecycle(app.alloc, .{ .progress = .{ .id = id, .text = text } });
                        if (tool_outcome(block)) |kind| {
                            const output = try detail_output(app, app.alloc, self.session_id, block);
                            defer if (output) |value| value.deinit(app.alloc);
                            _ = try self.runtime().applyToolLifecycle(app.alloc, .{ .terminal = .{
                                .id = id,
                                .outcome = .{ .kind = kind, .summary = text },
                                .result = if (output) |value| value.bytes else null,
                                .result_memory = if (wire_process(block)) |process| .{ .command_process_presentation = process } else null,
                                .subagent_result = wire_subagent_result(block),
                                .command_exit_code = signed(field(block, "exit_code")),
                            } });
                        }
                        if (self.runtime().toolActivityRecord(id)) |record| wire_tool_times(self.runtime(), record.entry_id, block);
                        try self.runtime().finishLifecycleBatch(app.alloc);
                    },
                    .subagent => {
                        const child_id = string(field(block, "child_id")) orelse string(field(block, "block_id")) orelse "";
                        const id = try detail_lifecycle_id(app, block, child_id) orelse return self.recorded_tool(block);
                        const arguments = try child_row_arguments(app.alloc, block);
                        defer app.alloc.free(arguments);
                        _ = try self.runtime().applyToolLifecycle(app.alloc, .{ .authoritative_started = .{
                            .id = id,
                            .reconciles_provisional_call_id = null,
                            .tool_name = "subagent",
                            .activity_kind = .subagent,
                            .arguments_json = arguments,
                        } });
                        _ = try self.runtime().applyToolLifecycle(app.alloc, .{ .progress = .{ .id = id, .text = string(field(block, "title")) orelse child_id } });
                        if (child_outcome(string(field(block, "state")) orelse "running")) |kind| {
                            _ = try self.runtime().applyToolLifecycle(app.alloc, .{ .terminal = .{
                                .id = id,
                                .outcome = .{ .kind = kind, .summary = string(field(block, "title")) orelse child_id },
                                .result = string(field(block, "outcome")),
                            } });
                        }
                        try self.runtime().finishLifecycleBatch(app.alloc);
                    },
                    .command_output => {
                        const call = string(field(block, "tool_call_id"));
                        const id: ?types.ToolLifecycleId = if (call) |value| try detail_lifecycle_id(app, block, value) else null;
                        const output = string(field(block, "output")) orelse "";
                        if (unsigned(field(block, "elided_bytes"))) |bytes| if (bytes > 0) {
                            const marker = try command_elision(app.alloc, app.locale, bytes);
                            defer app.alloc.free(marker);
                            _ = try self.projection.appendRawClassified(marker, .unknown_raw);
                        };
                        if (output.len > 0) try self.projection.appendCommandOutput(id, .stdout, output);
                        if (!(boolean(field(block, "streaming")) orelse false)) try self.projection.finishCommandOutput(id);
                    },
                    .diff => {
                        const c_alloc = std.heap.c_allocator;
                        const rendering = try render_wire_diff(c_alloc, app.locale, block);
                        if (string(field(block, "turn_id")) == null) {
                            defer c_alloc.free(rendering.full);
                            defer c_alloc.free(rendering.preview);
                            _ = try self.projection.appendRawClassified(rendering.full, .diff_block);
                            return;
                        }
                        errdefer c_alloc.free(rendering.full);
                        errdefer c_alloc.free(rendering.preview);
                        const call = try c_alloc.dupe(u8, string(field(block, "tool_call_id")) orelse string(field(block, "block_id")) orelse "");
                        try self.projection.appendDiff(.{
                            .preview = rendering.preview,
                            .full = .{
                                .content = rendering.full,
                                .lifecycle_id = .{ .turn_id = try app.render.detail_turn_number(app.alloc, string(field(block, "turn_id"))), .call_id = call },
                            },
                        });
                    },
                    .notice => {
                        if (eql(string(field(block, "code")), "cancelled")) {
                            const turn = if (string(field(block, "turn_id"))) |id| try app.render.detail_turn_number(app.alloc, id) else null;
                            _ = try project_cancellation(self.runtime(), app.alloc, &self.metrics, turn);
                        } else if (eql(string(field(block, "code")), "plan_report")) {
                            const plan_notice = wire_notice(block);
                            const plan = split_plan_report(plan_notice.body.literal);
                            if (plan.diagram) |diagram| {
                                var code: assistant_presentation.CodeBlockPayload = .{ .language = try self.projection.alloc.dupe(u8, "mermaid"), .code = &.{} };
                                errdefer code.deinit(self.projection.alloc);
                                code.code = try self.projection.alloc.dupe(u8, diagram);
                                try self.projection.appendAssistantCodeBlock(code);
                            }
                            if (plan.outline.len > 0) _ = try self.projection.appendNotice(.{ .topic = "plan", .tone = plan_notice.tone, .body = .{ .literal = plan.outline }, .visibility = plan_notice.visibility });
                        } else _ = try self.projection.appendNotice(wire_notice(block));
                    },
                    .question_resolution => {
                        const text = try render_wire_question_resolution(app.alloc, app.locale, block, self.runtime().layout.cols);
                        defer app.alloc.free(text);
                        _ = try self.projection.appendRawClassified(text, .question_resolution);
                    },
                    .code_action => {
                        const call_id = string(field(block, "tool_call_id")) orelse string(field(block, "block_id")) orelse "";
                        const id = try detail_lifecycle_id(app, block, call_id) orelse return;
                        _ = try start_code_action(self.runtime(), app.alloc, id, block);
                        try code_action_progress(self.runtime(), app.alloc, id, block);
                        if (!try settle_code_action(self.runtime(), app.alloc, id, block)) try self.runtime().finishLifecycleBatch(app.alloc);
                    },
                    .turn_summary => {
                        if (field(block, "evidence")) |evidence| if (evidence == .object) {
                            if (try evidence_notice(app.alloc, evidence)) |semantic| {
                                defer types.freeSemanticNotice(app.alloc, semantic);
                                _ = try self.projection.appendNotice(semantic);
                            }
                        };
                        const summary = turn_summary_of(block);
                        try self.projection.appendTurnSummary(summary);
                        self.projection.finishTranscriptTurn(if (self.checklist) |*checklist| checklist.value() else null, summary.turn_duration_ms);
                    },
                    .checklist => {
                        if (self.checklist) |*old| old.deinit(app.alloc);
                        self.checklist = try ChecklistProjection.init(app.alloc, block);
                        try self.projection.appendTurnOutline(self.checklist.?.value(), null);
                    },
                    .visual => {
                        const json = try std.json.Stringify.valueAlloc(self.projection.alloc, block, .{});
                        errdefer self.projection.alloc.free(json);
                        try self.projection.appendVisualCard(json);
                    },
                    .unknown => {
                        const line = try muted_raw_line(app.alloc, block);
                        defer app.alloc.free(line);
                        _ = try self.projection.appendRawClassified(line, .unknown_raw);
                    },
                }
            }

            fn markdown_text(self: *DetailCursor, text: []const u8) !void {
                const Replay = struct {
                    projection: *resume_projection.ResumeProjection,

                    fn flush(replay: *@This(), out: *std.ArrayList(u8)) !void {
                        if (out.items.len == 0) return;
                        try replay.projection.appendAssistantText(out.items);
                        out.clearRetainingCapacity();
                    }
                    fn table(raw: *anyopaque, payload: assistant_presentation.TablePayload, out: *std.ArrayList(u8)) anyerror!void {
                        const replay: *@This() = @ptrCast(@alignCast(raw));
                        try replay.flush(out);
                        try replay.projection.appendAssistantTable(payload);
                    }
                    fn code(raw: *anyopaque, payload: assistant_presentation.CodeBlockPayload, out: *std.ArrayList(u8)) anyerror!void {
                        const replay: *@This() = @ptrCast(@alignCast(raw));
                        try replay.flush(out);
                        try replay.projection.appendAssistantCodeBlock(payload);
                    }
                    fn rule(raw: *anyopaque, out: *std.ArrayList(u8)) anyerror!void {
                        const replay: *@This() = @ptrCast(@alignCast(raw));
                        try replay.flush(out);
                        try replay.projection.appendAssistantThematicRule();
                    }
                };
                var processor = assistant_presentation.MarkdownProcessor{ .locale = self.app.locale };
                defer processor.deinit(self.app.alloc);
                var out: std.ArrayList(u8) = .empty;
                defer out.deinit(self.app.alloc);
                var replay: Replay = .{ .projection = self.projection };
                const table: assistant_presentation.TableCompletion = .{ .ctx = &replay, .deliver = Replay.table };
                const code: assistant_presentation.CodeBlockCompletion = .{ .ctx = &replay, .deliver = Replay.code };
                const rule: assistant_presentation.ThematicRuleCompletion = .{ .ctx = &replay, .deliver = Replay.rule };
                const completions: assistant_presentation.MarkdownCompletions = .{ .table = &table, .code = &code, .thematic_rule = &rule };
                try processor.pushWithCompletions(self.app.alloc, text, &out, completions);
                try processor.flushWithCompletions(self.app.alloc, &out, completions);
                try replay.flush(&out);
                try self.projection.appendAssistantText("\n");
            }
        };

        fn close_detail(app: *App) bool {
            const had_view = app.shell.closeFullTranscriptAgentView();
            if (!had_view and app.render.detail_target == .none) return false;
            const background = switch (app.render.detail_target) {
                .background => |turn_id| app.render.detail_turns.get(turn_id),
                .none, .child => null,
            };
            switch (app.render.detail_target) {
                .background => |turn_id| if (app.session_id()) |session| {
                    if (app.send("_reirin/session/background_unsubscribe", .{ .session_id = session, .turn_id = turn_id })) |_| {} else |err| {
                        telemetry.log(.warn, "full_transcript", .{}, "background unsubscribe failed err={s}", .{@errorName(err)});
                    }
                },
                .none, .child => {},
            }
            if (app.render.background_store) |*store| store.deinit();
            app.render.background_store = null;
            clear_background_events(app);
            app.render.detail_inflight = false;
            app.render.detail_target.deinit(app.alloc);
            if (app.render.child_snapshot) |*old| old.deinit();
            app.render.child_snapshot = null;
            if (app.render.child_call) |*old| old.deinit(app.alloc);
            app.render.child_call = null;
            app.render.pending_cancel.deinit(app.alloc);
            // Live replacements may retire the parent's old selection while
            // its detail is open. Esc returns to the same authoritative row.
            if (background) |id| for (app.shell.full_transcript_background_turns.items) |row| {
                if (row.id == id) {
                    app.shell.full_transcript_selected_background_turn = id;
                    app.shell.full_transcript_background_selection_pending = true;
                    break;
                }
            };
            app.shell.render_requests.request(.modal);
            return true;
        }

        fn arm_cancel(app: *App) !bool {
            if (app.shell.fullTranscriptAgentView()) |view| {
                if (!view.running) return false;
                switch (app.render.detail_target) {
                    .background => |turn| {
                        app.render.pending_cancel.deinit(app.alloc);
                        app.render.pending_cancel = .{ .background = try app.alloc.dupe(u8, turn) };
                    },
                    .child => |session| {
                        const child_id = child_for_session(app, session) orelse return false;
                        try arm_child_cancel(app, child_id, view.title);
                    },
                    .none => return false,
                }
                app.shell.render_requests.request(.footer);
                return true;
            }
            if (app.shell.selectedFullTranscriptBackgroundTurn()) |row| {
                if (row.state != .running) return false;
                const turn = turn_id_for(app, row.id) orelse return false;
                app.render.pending_cancel.deinit(app.alloc);
                app.render.pending_cancel = .{ .background = try app.alloc.dupe(u8, turn) };
                app.shell.render_requests.request(.footer);
                return true;
            }
            if (app.shell.selectedFullTranscriptSubagent()) |selected| {
                if (!try selected_running(app, selected)) return false;
                const child_id = try child_id_for_call(app, selected.call_id) orelse return false;
                var call = try ChildCall.init(app.alloc, app.locale, &app.shell, selected);
                defer call.deinit(app.alloc);
                try arm_child_cancel(app, child_id, call.name);
                app.shell.render_requests.request(.footer);
                return true;
            }
            return false;
        }

        /// Main asks the child registry whether the selected call's work still
        /// runs: a pending receipt stays open after its child settles.
        fn selected_running(app: *App, selected: transcript_runtime.TranscriptRuntime.SelectedSubagent) !bool {
            var activity = (try resolve_subagent_activity(app, app.alloc, selected.root_turn_id, selected.call_id, null, null)) orelse return selected.running;
            defer activity.deinit(app.alloc);
            return activity.running;
        }

        fn arm_child_cancel(app: *App, child_id: []const u8, name: []const u8) !void {
            const session = app.session_id() orelse return;
            const owned_session = try app.alloc.dupe(u8, session);
            errdefer app.alloc.free(owned_session);
            const owned_child = try app.alloc.dupe(u8, child_id);
            errdefer app.alloc.free(owned_child);
            const owned_name = try app.alloc.dupe(u8, name);
            app.render.pending_cancel.deinit(app.alloc);
            app.render.pending_cancel = .{ .child = .{ .session_id = owned_session, .child_id = owned_child, .name = owned_name } };
        }

        /// Tool-call ids and child ids are different protocol identities.
        /// Prefer the explicit link, then the authoritative receipt or name.
        fn child_id_for_call(app: *App, call_id: []const u8) !?[]const u8 {
            if (app.render.child_sessions.getEntry(call_id)) |entry| return entry.key_ptr.*;
            const snapshot = app.snapshot() orelse return null;
            for (array(field(snapshot, "blocks"))) |block| {
                if (!eql(string(field(block, "tool_call_id")), call_id)) continue;
                if (string(field(block, "child_session_id"))) |session| {
                    if (child_for_session(app, session)) |id| return id;
                }
                var arena = std.heap.ArenaAllocator.init(app.alloc);
                defer arena.deinit();
                if (try full_output(app, arena.allocator(), block)) |result| {
                    const receipt: ?std.json.Parsed(Value) = std.json.parseFromSlice(Value, arena.allocator(), result.bytes, .{}) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => null,
                    };
                    if (receipt) |parsed| if (string(field(parsed.value, "child_id"))) |id| {
                        if (app.render.child_sessions.getEntry(id)) |entry| return entry.key_ptr.*;
                    };
                }
                if (try full_arguments(app, arena.allocator(), app.session_id() orelse "", block)) |arguments| {
                    const parsed = std.json.parseFromSlice(Value, arena.allocator(), arguments.bytes, .{}) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return null,
                    };
                    const child_request = field(parsed.value, "request") orelse parsed.value;
                    const name = string(field(child_request, "agent")) orelse return null;
                    for (array(field(snapshot, "children"))) |child| {
                        if (!eql(string(field(child, "name")), name)) continue;
                        const id = string(field(child, "child_id")) orelse continue;
                        if (app.render.child_sessions.getEntry(id)) |entry| return entry.key_ptr.*;
                    }
                }
            }
            return null;
        }

        fn child_for_session(app: *App, session: []const u8) ?[]const u8 {
            var iterator = app.render.child_sessions.iterator();
            while (iterator.next()) |entry| if (std.mem.eql(u8, entry.value_ptr.*, session)) return entry.key_ptr.*;
            return null;
        }

        fn confirm_cancel(app: *App) !bool {
            switch (app.render.pending_cancel) {
                .none => return false,
                .background => |turn| {
                    const session = app.session_id() orelse return false;
                    _ = try app.send("_reirin/turn/cancel_background", .{ .session_id = session, .turn_id = turn });
                },
                .child => |child| {
                    _ = try app.send("_reirin/child/cancel", .{ .session_id = child.session_id, .child_id = child.child_id });
                },
            }
            app.render.pending_cancel.deinit(app.alloc);
            app.shell.render_requests.request(.footer);
            return true;
        }

        const FullTranscriptKey = union(enum) {
            toggle,
            endpoint: input_action.MouseWheel,
            close,
            interrupt,
            redraw,
            wheel_scroll: input_action.MouseWheel,
            page_scroll: input_action.MouseWheel,
            select: input_action.MouseWheel,
            open_agent,
            cancel_agent,
            confirm: bool,
        };

        fn key_for_byte(byte: u8) ?FullTranscriptKey {
            return switch (byte) {
                3 => .interrupt,
                12 => .redraw,
                15 => .toggle,
                '\t' => .{ .select = .down },
                '\r', '\n' => .open_agent,
                'x', 'X' => .cancel_agent,
                'y', 'Y' => .{ .confirm = true },
                'n', 'N' => .{ .confirm = false },
                else => null,
            };
        }

        fn key_for_action(resolved: input_action.Action) ?FullTranscriptKey {
            return switch (resolved) {
                .toggle_full_transcript => .toggle,
                .cursor_up, .history_up => .{ .wheel_scroll = .up },
                .cursor_down, .history_down => .{ .wheel_scroll = .down },
                .toggle_permission_mode => .{ .select = .up },
                .home => .{ .endpoint = .up },
                .end => .{ .endpoint = .down },
                .escape => .close,
                .mouse_wheel => |scroll| .{ .wheel_scroll = scroll.direction },
                .page_up => .{ .page_scroll = .up },
                .page_down => .{ .page_scroll = .down },
                .composer_shortcut => |shortcut| switch (shortcut) {
                    .redraw => .redraw,
                    else => null,
                },
                .remapped_byte => |byte| key_for_byte(byte),
                else => null,
            };
        }

        /// The viewer owns input while its screen is up, unless an approval
        /// has taken the current surface.
        fn viewer_owns_input(app: *App) bool {
            if (app.surfaces.approval_prompt.isActive()) return false;
            return app.terminal.fullTranscriptScreenActive();
        }

        fn open_viewer(app: *App) !void {
            if (app.shell.transcriptPresentationDepth().active()) return;
            if (app.terminal.alternate_screen_owner != .none) return;
            if (app.surfaces.approval_prompt.isActive()) return;
            app.render.pending_cancel.deinit(app.alloc);
            try refresh_background_rows(app);
            // The press is the lazy boundary, even when the page still has to
            // be prepared and the open completes on a later frame.
            if (app.snapshot()) |snapshot| if (app.session_id()) |session| {
                try request_details(app, session, array(field(snapshot, "blocks")));
            };
            if (!app.shell.requestFullTranscriptOpen()) return;
            try app_lifecycle.openFullTranscript(app.alloc, &app.terminal, &app.shell, &app.metrics);
            log_depth_transition(.inline_mode, app.shell.transcriptPresentationDepth(), "ctrl_o");
            app.shell.render_requests.request(.modal);
        }

        fn close_viewer(app: *App, trigger: []const u8) !void {
            const from = app.shell.transcriptPresentationDepth();
            if (!from.active()) return;
            app.render.pending_cancel.deinit(app.alloc);
            _ = close_detail(app);
            try app_lifecycle.closeFullTranscript(app.alloc, &app.terminal, &app.shell, &app.metrics);
            log_depth_transition(from, app.shell.transcriptPresentationDepth(), trigger);
        }

        fn toggle_viewer(app: *App) !void {
            if (app.shell.transcriptPresentationDepth().active()) try close_viewer(app, "ctrl_o") else try open_viewer(app);
        }

        /// Main's viewer transition trace; e2e stress tests anchor on it.
        fn log_depth_transition(from: transcript_presentation.Depth, to: transcript_presentation.Depth, trigger: []const u8) void {
            if (from == to) return;
            telemetry.log(.debug, "full_transcript", .{}, "depth_transition from={s} to={s} route=root trigger={s}", .{ depth_name(from), depth_name(to), trigger });
        }

        fn depth_name(depth: transcript_presentation.Depth) []const u8 {
            return switch (depth) {
                .inline_mode => "inline",
                .full => "full",
            };
        }

        fn route_viewer_key(app: *App, key: FullTranscriptKey) !void {
            // A pending cancellation owns y/n/Esc first.
            if (app.render.pending_cancel != .none) switch (key) {
                .confirm => |confirmed| {
                    if (confirmed) _ = try confirm_cancel(app) else app.render.pending_cancel.deinit(app.alloc);
                    app.shell.render_requests.request(.modal);
                    return;
                },
                .close => {
                    app.render.pending_cancel.deinit(app.alloc);
                    app.shell.render_requests.request(.modal);
                    return;
                },
                else => {},
            };
            switch (key) {
                .toggle => try toggle_viewer(app),
                .endpoint => |direction| {
                    app.shell.scrollFullTranscriptToEnd(direction);
                    app.shell.render_requests.request(.modal);
                },
                .close => {
                    app.render.pending_cancel.deinit(app.alloc);
                    if (close_detail(app)) return;
                    try close_viewer(app, "escape");
                },
                .select => |direction| {
                    if (app.shell.fullTranscriptAgentView() == null) _ = app.shell.selectFullTranscriptTask(direction);
                    app.shell.render_requests.request(.modal);
                },
                .open_agent => {
                    if (app.shell.fullTranscriptAgentView() != null) return;
                    if (app.shell.selectedFullTranscriptBackgroundTurn()) |row| {
                        try open_background_detail(app, row.id);
                    } else if (app.shell.selectedFullTranscriptSubagent()) |selected| {
                        try open_child_detail(app, selected.call_id, try ChildCall.init(app.alloc, app.locale, &app.shell, selected));
                    }
                    app.shell.render_requests.request(.modal);
                },
                .cancel_agent => {
                    app.render.pending_cancel.deinit(app.alloc);
                    _ = try arm_cancel(app);
                    app.shell.render_requests.request(.modal);
                },
                .confirm => {},
                .redraw => {
                    if (app.shell.layout.rows > 0) {
                        try app.shell.recordFrameInvalidation(.{
                            .reason = .external_clear,
                            .top = 1,
                            .bottom = app.shell.layout.rows,
                        });
                    }
                    app.shell.render_requests.request(.modal);
                },
                .interrupt => try close_viewer(app, "ctrl_c"),
                .wheel_scroll => |direction| {
                    app.shell.scrollFullTranscript(direction, .wheel);
                    app.shell.render_requests.request(.modal);
                },
                .page_scroll => |direction| {
                    app.shell.scrollFullTranscript(direction, .page);
                    app.shell.render_requests.request(.modal);
                },
            }
        }

        /// Ctrl+O viewer, then the Ctrl+G progress panel. Surfaces route first.
        pub fn route_action(app: *App, action: input_action.Action) !bool {
            if (viewer_owns_input(app)) {
                if (action == .paste_start) {
                    // Pasted bytes must never become viewer shortcuts.
                    app.input_runtime.paste.begin(.decision_prompt, 0);
                    return true;
                }
                if (key_for_action(action)) |key| try route_viewer_key(app, key);
                return true;
            }
            switch (key_for_action(action) orelse .redraw) {
                .toggle => {
                    try toggle_viewer(app);
                    return true;
                },
                .close => if (app.shell.cancelPendingFullTranscriptOpen()) return true,
                else => {},
            }
            const input: ?progress_panel_focus.Input = switch (action) {
                .cursor_up => .up,
                .cursor_down => .down,
                .mouse_wheel => |scroll| if (scroll.direction == .up) .up else .down,
                .page_up => .page_up,
                .page_down => .page_down,
                .home => .home,
                .end => .end,
                .escape => .escape,
                .remapped_byte, .paste_end, .ignore, .mouse_pointer => null,
                else => .other,
            };
            return route_progress_panel(app, input orelse return false);
        }

        pub fn route_byte(app: *App, byte: u8) !bool {
            if (viewer_owns_input(app)) {
                if (key_for_byte(byte)) |key| try route_viewer_key(app, key);
                return true;
            }
            if (comptime @hasField(App, "connection_state")) {
                if (app.connection_state == .stopped and (byte == '\r' or byte == '\n')) return false;
            }
            return route_progress_panel(app, switch (byte) {
                progress_panel_focus.toggle_byte => .toggle,
                'k' => .up,
                'j' => .down,
                '\r', ' ' => .activate,
                else => .other,
            });
        }

        /// Panel focus is only reachable while the plain composer shows.
        fn route_progress_panel(app: *App, input: progress_panel_focus.Input) bool {
            const view = &app.render.progress_focus;
            if (!Surfaces.composer_visible(app) or Surfaces.active(app)) {
                if (view.focused) {
                    view.focused = false;
                    app.shell.render_requests.request(.footer);
                }
                return false;
            }
            const outcome = view.route(&app.render.progress, input, app.shell.layout.rows);
            if (outcome == .ignored) return false;
            app.shell.render_requests.request(.footer);
            return outcome == .consumed;
        }

        // -- facts and wakes -------------------------------------------------

        pub fn collect_facts(app: *App, interlock: *shell_runtime.ResizeApprovalInterlock) !void {
            try collect_theme_facts(app);
            const cols_before = app.shell.layout.cols;
            const rows_before = app.shell.layout.rows;
            const invalid_before = app.shell.terminal_dimensions_invalid;
            if (!app.terminal_input_runtime.native_clear_probe.active() and
                !app.terminal_input_runtime.native_clear_probe.awaitingLateResponse())
            {
                shell_runtime.collectResizeFacts(
                    app.terminal,
                    &app.shell,
                    &app.metrics,
                    &app.terminal_input_runtime.terminal_cursor_probe,
                    interlock,
                    footer_rows,
                    resize_debounce_ms,
                    !app.input_runtime.paste.active(),
                ) catch |err| switch (err) {
                    error.TerminalTooSmall, error.UnableToReadTerminalSize => {
                        app.shell.terminal_dimensions_invalid = true;
                        app.shell.render_requests.completeResizeGeometry(false);
                    },
                    else => return err,
                };
            }
            const recovered_dimensions = invalid_before and !app.shell.terminal_dimensions_invalid;
            if (cols_before != app.shell.layout.cols or rows_before != app.shell.layout.rows or recovered_dimensions) {
                if (app.surfaces.question_prompt.isActive() or
                    app.surfaces.approval_prompt.isActive() or
                    app.shell.fullTranscriptActive())
                {
                    app.shell.render_requests.request(.modal);
                }
                if (recovered_dimensions) {
                    app.surfaces.approval_screen.invalidateScreenCommit();
                    if (app.shell.fullTranscriptActive() and app.shell.layout.rows > 0) {
                        try app.shell.recordFrameInvalidation(.{
                            .reason = .resize,
                            .top = 1,
                            .bottom = app.shell.layout.rows,
                        });
                    }
                }
                if (cols_before != app.shell.layout.cols) {
                    app.input_runtime.vertical_navigation.reset();
                }
            }
            try app.shell.prewarmFullTranscriptPage(null, diff_resolver(app));
            if (try app.shell.pollFullTranscriptPageLoad()) app.shell.render_requests.request(.modal);
            if (!app.shell.fullTranscriptActive() and
                app.shell.takeReadyFullTranscriptOpen() and
                app.terminal.alternate_screen_owner == .none and
                !app.surfaces.approval_prompt.isActive())
            {
                try app_lifecycle.openFullTranscript(app.alloc, &app.terminal, &app.shell, &app.metrics);
                telemetry.log(.debug, "full_transcript", .{}, "depth_transition from=inline to=full route=root trigger=ctrl_o", .{});
                app.shell.render_requests.request(.modal);
            }
            if (app.shell.takeFullTranscriptPreparationFailure()) {
                if (app.shell.fullTranscriptActive()) {
                    try app_lifecycle.closeFullTranscript(app.alloc, &app.terminal, &app.shell, &app.metrics);
                }
                try add_local_notice(app, "transcript", .@"error", i18n.app_input.text(app.locale, .full_transcript_preparation_failed), true);
            }
            if (!app.surfaces.approval_prompt.isActive() and !app.surfaces.question_prompt.isActive()) {
                try app.pacer.tick(app.alloc, io_mod.nanoTimestamp(), pacer_callbacks(app));
                // Like main, the answer's last paced bytes reach a frame before
                // the summary and what follows it (a Dream report) can push
                // them into scrollback within the same paint.
                if (!app.render.assistant_bytes_unpainted) try resume_terminal_blocks(app);
            }
            if (app.render.pending_notices_deferred and pending_submission(app) == null) {
                app.render.pending_notices_deferred = false;
                try sync(app);
            }
        }

        // Input owns response parsing; render alone consumes theme facts and
        // issues queries, so each request and settlement has one lifecycle owner.
        fn collect_theme_facts(app: *App) !void {
            const now_ms = io_mod.milliTimestamp();
            const monitor = &app.terminal_input_runtime.terminal_theme_monitor;
            monitor.poll(now_ms);
            if (ui_render.themeInputLocked()) {
                _ = monitor.takeSettledUpdate();
                return;
            }
            if (monitor.takeSettledUpdate()) |update| {
                telemetry.log(.debug, "theme", .{}, "theme_update_settled light={s} rgb={s}", .{
                    if (update.light) "true" else "false",
                    if (update.rgb == null) "fallback" else "terminal",
                });
                try apply_theme_update(app, update.light, update.rgb);
            }
            if (app.input_runtime.paste.active() or
                app.terminal_input_runtime.native_clear_probe.active() or
                app.terminal_input_runtime.native_clear_probe.awaitingLateResponse()) return;
            if (monitor.takeQueryRequest(now_ms)) |query| {
                telemetry.log(.debug, "theme", .{}, "theme_query_requested kind={s}", .{@tagName(query)});
                const result = switch (query) {
                    .response_fence => app.terminal.requestThemeResponseFence(app.shell.stdout_file),
                    .background => app.terminal.requestThemeBackground(app.shell.stdout_file),
                };
                result catch |err| {
                    monitor.failQuery();
                    telemetry.log(.warn, "theme", .{}, "theme_query_failed kind={s} err={s}", .{
                        @tagName(query),
                        @errorName(err),
                    });
                };
            }
        }

        pub fn schedule_wake(app: *App, schedule: *event_loop.WakeSchedule, interlock: *shell_runtime.ResizeApprovalInterlock) void {
            const now_ms = io_mod.milliTimestamp();
            const modal_active = app.surfaces.approval_prompt.isActive() or app.surfaces.question_prompt.isActive();
            if (!modal_active and app.pacer.readyToEmit()) schedule.wakeNow();
            // The frame that paints the answer's tail then wakes the release.
            if (!modal_active and app.render.deferred_terminal_blocks and !app.pacer.hasPending() and !app.render.assistant_bytes_unpainted) schedule.wakeNow();
            if (interlock.resizePending()) schedule.wakeNow();
            if (next_frame_deadline(app)) |deadline| {
                schedule.dueAtAwake(deadline, std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake));
            } else if (app.shell.render_requests.hasPending() and
                !(app.shell.terminal_dimensions_invalid or app.shell.layout.rows == 0 or app.shell.layout.cols == 0 or
                    app.terminal_input_runtime.native_clear_probe.active() or shell_runtime.resizeBlocksFrameCommit(&app.shell)))
            {
                schedule.wakeNow();
            }
            if (!app.shell.terminal_dimensions_invalid and
                (app.shell.render_requests.resize_dirty or app.shell.render_requests.pending_settled_width_reflow))
            {
                schedule.dueAt(app.shell.render_requests.resize_apply_after_ms, now_ms);
            }
            Footer.schedule_wake(app, schedule);
            schedule_presentation_wake(&app.shell.render_requests, schedule, std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake).raw.toMilliseconds(), now_ms);
        }

        // -- frames ----------------------------------------------------------

        fn deferred_stream_frame_due_ms(app: *App) ?i64 {
            const requests = &app.shell.render_requests;
            if (!requests.hasPending()) return null;
            if (requests.pending_reasons.count() != 1 or !requests.hasReason(.transcript) or !requests.pending_invalidations.isEmpty()) return null;
            if (app.surfaces.approval_prompt.isActive() or app.surfaces.question_prompt.isActive()) return null;
            const last_ms = app.shell.transcript_frame_committed_at_ms orelse return null;
            const due_ms = last_ms + stream_frame_budget_ms;
            return if (io_mod.awakeMillis() < due_ms) due_ms else null;
        }

        pub fn next_frame_deadline(app: *App) ?std.Io.Clock.Timestamp {
            const due_ms = deferred_stream_frame_due_ms(app) orelse return null;
            return .{ .raw = .fromNanoseconds(@as(i96, due_ms) * std.time.ns_per_ms), .clock = .awake };
        }

        pub fn flush_frame_within_budget(app: *App) !bool {
            if (deferred_stream_frame_due_ms(app) != null) return false;
            return flush_frame(app);
        }

        /// Begins, attempts, and commits or restores one frame. True only
        /// when the terminal accepted the frame.
        pub fn flush_frame(app: *App) !bool {
            if (comptime @hasField(App, "tsp")) {
                if (app.tsp != null) return tsp_bridge.Runtime(App).commitFrame(app);
            }
            if (app.shell.terminal_dimensions_invalid or app.shell.layout.rows == 0 or app.shell.layout.cols == 0) return false;
            if (shell_runtime.resizeBlocksFrameCommit(&app.shell)) return false;
            const requests = &app.shell.render_requests;
            var attempt = (try requests.beginAttempt()) orelse return false;
            errdefer {
                _ = app_lifecycle.closeFullTranscriptIfActive(app.alloc, &app.terminal, &app.shell, &app.metrics) catch {};
            }
            defer attempt.deinit();
            const snapshot = attempt.snapshot;
            var reason_buf: [128]u8 = undefined;
            const reason_names = render_reason_names(snapshot.reasons, &reason_buf);
            telemetry.log(.debug, "frame_schedule", .{}, "attempt_begin reasons={s} reason_count={d} invalidations={d} resize_blocked={s} animation_deadline_ms={?d}", .{
                reason_names,                                          snapshot.reasons.count(),      snapshot.invalidations.len,
                if (requests.blocksFrameCommit()) "true" else "false", requests.motion_deadline.at(),
            });
            const resize_commit = shell_runtime.pendingResizeFrameCommit(&app.shell, snapshot.reasons.contains(.resize));
            const result = render_frame_attempt(app, snapshot) catch |err| switch (err) {
                error.InputPending => {
                    attempt.restore();
                    requests.noteInputPendingAbort();
                    requests.noteMotionBackpressure(io_mod.awakeMillis());
                    Input.footer_committed(app, false, false);
                    try Footer.after_commit(app, false, false);
                    telemetry.log(.debug, "frame_schedule", .{}, "attempt_restore outcome=input_pending reasons={s} reason_count={d} invalidations={d} consecutive_aborts={d}", .{ reason_names, snapshot.reasons.count(), snapshot.invalidations.len, requests.consecutive_input_pending_aborts });
                    return false;
                },
                else => return err,
            };
            if (!result.is_committed()) {
                requests.resetInputPendingAbortStreak();
                attempt.restore();
                Input.footer_committed(app, false, false);
                try Footer.after_commit(app, false, false);
                telemetry.log(.debug, "frame_schedule", .{}, "attempt_restore outcome={s} reasons={s} reason_count={d} invalidations={d} pending_reason_count={d} animation_deadline_ms={?d}", .{ @tagName(result.shadow_state), reason_names, snapshot.reasons.count(), snapshot.invalidations.len, requests.pendingReasonCount(), requests.motion_deadline.at() });
                return false;
            }
            Input.footer_committed(app, true, result.file_picker_painted);
            if (result.pending_submission_id) |id| {
                if (app.render.pending_submission_frame_id != id) {
                    app.render.pending_submission_frame_id = id;
                    telemetry.event(.info, "input", "pending_prompt_frame_committed", .{}, "submission_id={d}", .{id});
                }
            }
            if (snapshot.reasons.contains(.transcript)) {
                app.shell.transcript_frame_committed_at_ms = io_mod.awakeMillis();
                app.render.assistant_bytes_unpainted = false;
            }
            attempt.commit(result.motion);
            requests.noteCommittedPresentation(&result.presentation, io_mod.milliTimestamp());
            try Footer.after_commit(app, true, result.warning_visible);
            shell_runtime.acknowledgeResizeFrameCommit(&app.shell, resize_commit);
            if (snapshot.reasons.contains(.resize) and !app.shell.render_requests.hasReason(.resize)) {
                app.shell.resize_history_row_delta = null;
            }
            telemetry.log(.debug, "frame_schedule", .{}, "attempt_end outcome=committed reasons={s} reason_count={d} invalidations={d} pending_reason_count={d} sample_ms={?d} loop_deadline_ms={?d} tween_deadline_ms={?d} active_effects={d}", .{
                reason_names,                                               snapshot.reasons.count(),          snapshot.invalidations.len,         requests.pendingReasonCount(),
                if (result.motion.sample) |sample| sample.now_ms else null, requests.motion_deadline.loops_ms, requests.motion_deadline.tweens_ms, requests.effects.len,
            });
            return true;
        }

        fn render_reason_names(reasons: render_request.ReasonSet, buf: *[128]u8) []const u8 {
            var len: usize = 0;
            for (std.meta.tags(render_request.Reason)) |reason| {
                if (!reasons.contains(reason)) continue;
                if (len > 0) {
                    if (len == buf.len) break;
                    buf[len] = ',';
                    len += 1;
                }
                const name = @tagName(reason);
                const count = @min(name.len, buf.len - len);
                @memcpy(buf[len..][0..count], name[0..count]);
                len += count;
                if (count < name.len) break;
            }
            return if (len == 0) "none" else buf[0..len];
        }

        const FrameAttemptResult = struct {
            shadow_state: render_engine.terminal_diff.ShadowCommitState,
            motion: render_request.CommittedMotion = .{},
            presentation: render_request.CommittedPresentation = .{},
            warning_visible: bool = false,
            file_picker_painted: bool = false,
            pending_submission_id: ?u64 = null,

            fn is_committed(self: FrameAttemptResult) bool {
                return self.shadow_state.is_committed();
            }
        };

        const InlineRenderReconciliation = struct {
            alternate_screen_owns_rendering: bool = false,
            terminal_transition: render_engine.terminal_diff.FrameTerminalTransition = .none,
        };

        const RenderReconciliation = union(enum) {
            inline_render: InlineRenderReconciliation,
            file_approval_screen,
            crew_view_screen,
            visual_viewer_screen,
        };

        fn request_normal_viewport_recovery(app: *App) !void {
            if (app.terminal.alternate_screen_owner != .none) return;
            try shell_runtime.requestRedraw(&app.shell, .replay_viewport);
        }

        fn reconcile_before_frame_render(app: *App, queued_rows: usize) !RenderReconciliation {
            if (try app_lifecycle.recoverFullTranscriptDriftBeforeRender(app.alloc, &app.terminal, &app.shell, &app.metrics)) {
                try request_normal_viewport_recovery(app);
            }
            const question_active = app.surfaces.question_prompt.isActive();
            if (question_active) {
                if (try app_lifecycle.closeFullTranscriptIfActive(app.alloc, &app.terminal, &app.shell, &app.metrics)) {
                    try request_normal_viewport_recovery(app);
                }
                if (app.terminal.catalogMenuScreenActive()) {
                    try app_lifecycle.leaveCatalogMenuScreen(&app.terminal, &app.shell, &app.metrics);
                    try request_normal_viewport_recovery(app);
                }
            }
            const approval = app.surfaces.approval_prompt.projection();
            if (approval) |projection| {
                const screen_active = try approval_screen.needsScreen(app.alloc, projection.request, app.shell.layout, queued_rows);
                if (app.terminal.catalogMenuScreenActive()) {
                    try app_lifecycle.leaveCatalogMenuScreen(&app.terminal, &app.shell, &app.metrics);
                    if (!screen_active) try request_normal_viewport_recovery(app);
                }
                if (screen_active) _ = try Surfaces.crew_dismiss(app);
                switch (try app_lifecycle.transitionFullTranscriptForApproval(app.alloc, &app.terminal, &app.shell, &app.metrics, screen_active)) {
                    .inactive, .handed_off => {},
                    .closed => try request_normal_viewport_recovery(app),
                }
                if (screen_active) return .file_approval_screen;
                if (Surfaces.crew_open(app)) return .crew_view_screen;
            }
            const menu_active = !question_active and approval == null and Surfaces.catalog_menu_active(app);
            const terminal_transition = app_lifecycle.approvalInlineRestoreTransition(&app.terminal);
            switch (terminal_transition) {
                .none => {},
                .restore_normal_screen => {
                    if (menu_active) app.shell.render_requests.request(.footer);
                    return .{ .inline_render = .{ .terminal_transition = terminal_transition } };
                },
            }
            if (menu_active) {
                if (try app_lifecycle.closeFullTranscriptIfActive(app.alloc, &app.terminal, &app.shell, &app.metrics)) {
                    try request_normal_viewport_recovery(app);
                }
            }
            if (app.terminal.catalogMenuScreenActive()) {
                try app_lifecycle.leaveCatalogMenuScreen(&app.terminal, &app.shell, &app.metrics);
                try request_normal_viewport_recovery(app);
            }
            if (Surfaces.crew_open(app)) {
                _ = try app_lifecycle.closeFullTranscriptIfActive(app.alloc, &app.terminal, &app.shell, &app.metrics);
                return .crew_view_screen;
            }
            if (app.terminal.crewViewScreenActive()) {
                try app_lifecycle.leaveCrewViewScreen(&app.terminal, &app.shell, &app.metrics);
                try request_normal_viewport_recovery(app);
            }
            if (Surfaces.visual_open(app)) {
                _ = try app_lifecycle.closeFullTranscriptIfActive(app.alloc, &app.terminal, &app.shell, &app.metrics);
                return .visual_viewer_screen;
            }
            if (app.terminal.visualViewerScreenActive()) {
                try app_lifecycle.leaveVisualViewerScreen(&app.terminal, &app.shell, &app.metrics);
                try request_normal_viewport_recovery(app);
            }
            return .{ .inline_render = .{ .alternate_screen_owns_rendering = app.terminal.alternate_screen_owner != .none } };
        }

        fn transcript_input_pending(context: *anyopaque) bool {
            const app: *App = @ptrCast(@alignCast(context));
            if (app.terminal_input_runtime.hasPendingTerminalInput()) return true;
            const state = app.terminal.pollInput(0) catch return true;
            return state.readable or state.closed();
        }

        fn transcript_build_checkpoint(app: *App) ?build_checkpoint.BuildCheckpoint {
            if (!app.shell.render_requests.permitsInputPendingAbort()) return null;
            return .init(app, transcript_input_pending);
        }

        var transcript_viewer_buf: [160]u8 = undefined;

        fn transcript_viewer_hint(app: *App, buf: []u8) transcript_viewer.Hint {
            if (!app.shell.fullTranscriptActive()) return .{};
            switch (app.render.pending_cancel) {
                .none => {},
                .background => |turn| {
                    const number = app.render.detail_turns.get(turn) orelse 0;
                    return .{ .confirmation = footer_messages.bufPrint(buf, app.locale, .cancel_turn_confirm, .{number}) catch "" };
                },
                .child => |child| {
                    var writer: std.Io.Writer = .fixed(buf);
                    session_messages.format(&writer, app.locale, .cancel_agent, .{child.name}) catch return .{};
                    return .{ .confirmation = writer.buffered() };
                },
            }
            if (app.shell.fullTranscriptAgentView()) |view| return .{ .detail = true, .cancel = view.running };
            if (app.shell.selectedFullTranscriptBackgroundTurn()) |row| return .{ .selectable = true, .open = true, .cancel = row.state == .running };
            if (app.shell.selectedFullTranscriptSubagent()) |selected| return .{ .selectable = true, .open = true, .cancel = selected_running(app, selected) catch selected.running };
            return .{ .selectable = app.shell.fullTranscriptTaskSelectable() };
        }

        fn transcript_viewer_header(app: *App, now_ms: i64) transcript_viewer.Header {
            if (app.shell.fullTranscriptAgentView()) |view| {
                const elapsed_ms: ?i64 = if (view.running)
                    if (view.started_at_ms) |started| now_ms - started else null
                else
                    view.elapsed_ms;
                return .{
                    .view = if (view.background_turn_id) |turn_id| .{ .turn = turn_id } else .agent,
                    .title = view.title,
                    .state_glyph = view.detail_state.glyph(),
                    .state_word = view.detail_state.word(app.locale),
                    .elapsed_ms = if (elapsed_ms) |ms| @as(u64, @intCast(@max(ms, 0))) else null,
                };
            }
            const summary = if (app.snapshot()) |snapshot| field(snapshot, "session") orelse Value.null else Value.null;
            return .{ .title = string(field(summary, "title")) };
        }

        fn diff_resolver(app: *App) full_transcript_screen.FullDiffResolver {
            return .{ .context = app, .full_for_marker = full_diff_for_marker, .has_full_for_lifecycle = has_full_diff_for_lifecycle };
        }

        fn full_diff_for_marker(ctx: *anyopaque, id: u32) ?[]const u8 {
            const app: *App = @ptrCast(@alignCast(ctx));
            return app.render.full_diff(app.alloc, id);
        }

        fn has_full_diff_for_lifecycle(ctx: *anyopaque, id: types.ToolLifecycleId) bool {
            const app: *App = @ptrCast(@alignCast(ctx));
            for (app.render.diffs.items) |record| {
                if (record.turn != id.turn_id) continue;
                if (eql(record.call_id, id.call_id)) return true;
            }
            return false;
        }

        /// Frame-fresh producer fact for the finality floor. Like main, the
        /// trailing answer stays non-final while its turn runs or the pacer
        /// holds output: a later word can still re-wrap its last row, so that
        /// row must not reach native scrollback yet.
        fn update_assistant_tail_writability(app: *App) void {
            const writable = turn_status_active(app) or app.pacer.hasPending();
            if (app.shell.transcript_release.assistant_tail_writable != writable) {
                app.shell.transcript_release = app.shell.transcript_release.with_assistant_tail_writable(writable);
            }
        }

        /// Keep whole logical rows, newest result first, in the existing
        /// footer band. Overflow remains in the notice that settles below the
        /// reply. Borrow cached text so paced frames do not reformat output.
        fn fill_deferred_notice_rows(app: *const App, rows: [][]const u8) void {
            var filled: usize = 0;
            var index = app.render.notices.items.len;
            while (filled < rows.len and index > 0) {
                index -= 1;
                const local = &app.render.notices.items[index];
                if (!local.pending or local.preview_rows == 0) continue;
                var lines = std.mem.splitScalar(u8, local.preview_body(), '\n');
                while (filled < rows.len) : (filled += 1) {
                    rows[filled] = std.mem.trimEnd(u8, lines.next() orelse break, "\r");
                }
            }
            std.debug.assert(filled == rows.len);
        }

        fn selection_indices(app: *App, ctx: *const render_input.RenderContext, approval: ?@import("../core/permissions/approval_prompt.zig").Projection) selection_motion.Indices {
            var indices: selection_motion.Indices = .{};
            if (approval) |projection| {
                indices.set(.approval, .{ .index = projection.choice_index, .scope = projection.request_generation });
                return indices;
            }
            if (ctx.question) |projection| {
                if (projection.current_entry) |entry| {
                    const scope = std.hash.Wyhash.hash(projection.request_id, std.mem.asBytes(&projection.current_index));
                    indices.set(.question, .{ .index = entry.choice_index, .scope = scope });
                }
                return indices;
            }
            if (ctx.settings_menu.active) {
                indices.set(.settings, .{ .index = ctx.settings_menu.selected_index });
                if (ctx.settings_menu.models.active) indices.set(.models, .{ .index = ctx.settings_menu.models.selected_index, .scope = 1 });
            } else if (ctx.model_menu.active) indices.set(.models, .{ .index = ctx.model_menu.selected_index });
            if (ctx.help_menu.active) indices.set(.help, .{ .index = ctx.help_menu.selected_index });
            if (ctx.skills_menu.active) indices.set(.skills, .{ .index = ctx.skills_menu.selected_index });
            if (ctx.mcp_menu.state.active) indices.set(.mcp, .{ .index = ctx.mcp_menu.state.selected_index, .scope = @intFromEnum(ctx.mcp_menu.state.section) });
            if (ctx.session_menu.active) indices.set(.sessions, .{ .index = ctx.session_menu.selected_index });
            if (ctx.session_navigation) |tree| if (tree.phase == .browse) {
                indices.set(.session_tree, .{ .index = tree.selected, .scope = @intFromEnum(tree.mode) });
            };
            if (ctx.workspace_menu.active) indices.set(.workspace, .{ .index = ctx.workspace_menu.selected_row });
            if (ctx.usage_menu.active and ctx.usage_menu.snapshot != null) indices.set(.usage, .{ .index = ctx.usage_menu.selected_model });
            indices.set(.slash, .{ .index = ctx.input.picker.slash_completion_index });
            if (ctx.file_query_active and ctx.file_completion_has_selection) indices.set(.file, .{ .index = ctx.file_completion_index });
            if (ctx.model_query_active) indices.set(.model_picker, .{ .index = ctx.model_completion_index });
            if (ctx.provider_query_active) indices.set(.provider_picker, .{ .index = ctx.provider_picker_completion_index });
            const progress = &app.render.progress_focus;
            if (progress.focused) {
                var toggled: [progress_panel_focus.max_toggles][]const u8 = undefined;
                const node = progress_panel_presentation.focusRowNode(&app.render.progress, progress.view(&toggled).toggled, progress.cursor);
                if (node) |index| indices.set(.progress_focus, .{ .index = index, .scope = progress.turn_id });
            }
            return indices;
        }

        const PanelSignatures = struct {
            panel: ?u64 = null,
            usage: ?u64 = null,
        };

        fn panel_signatures(ctx: *const render_input.RenderContext, decision_open: bool) PanelSignatures {
            if (decision_open) return .{};
            if (ctx.usage_menu.active) {
                const scope_id: u64 = @intFromEnum(ctx.usage_menu.scope);
                return .{
                    .panel = (1 << 16) | scope_id,
                    .usage = if (ctx.usage_menu.snapshot != null) scope_id + 1 else null,
                };
            }
            if (ctx.workspace_menu.active) return .{ .panel = 2 << 16 };
            if (ctx.settings_menu.active) {
                const sub: u64 = if (ctx.settings_menu.models.active)
                    (1 << 12) | @as(u64, @intCast(ctx.settings_menu.models.provider_index & 0xfff))
                else
                    @as(u64, @intFromEnum(ctx.settings_menu.category));
                return .{ .panel = (3 << 16) | sub };
            }
            if (ctx.model_menu.active) return .{ .panel = (4 << 16) | @as(u64, @intCast(ctx.model_menu.provider_index & 0xffff)) };
            if (ctx.session_menu.active) return .{ .panel = (5 << 16) | @as(u64, @intFromEnum(ctx.session_menu.scope)) };
            if (ctx.mcp_menu.state.active) return .{ .panel = (6 << 16) | @as(u64, @intFromEnum(ctx.mcp_menu.state.section)) };
            if (ctx.skills_menu.active) return .{ .panel = (7 << 16) | @as(u64, @intFromEnum(ctx.skills_menu.source_filter)) };
            if (ctx.help_menu.active) {
                const cat: u64 = if (ctx.help_menu.category) |c| @as(u64, @intFromEnum(c)) + 1 else 0;
                return .{ .panel = (8 << 16) | cat };
            }
            return .{};
        }

        fn render_frame_attempt(app: *App, snapshot: render_request.AttemptSnapshot) !FrameAttemptResult {
            var checkpoint_storage = transcript_build_checkpoint(app);
            const checkpoint = if (checkpoint_storage) |*value| value else null;
            update_assistant_tail_writability(app);
            const shell: *transcript_runtime.TranscriptRuntime = &app.shell;
            const requests = &app.shell.render_requests;
            const sample = requests.sampleAt(io_mod.awakeMillis());
            var footer_ctx = try Footer.context(app);
            const pending = pending_submission(app);
            footer_ctx.pending_prompt_activity = footer_ctx.pending_prompt_activity or (pending != null and !footer_ctx.pending_prompt_auth);
            const visible_approval = app.surfaces.approval_prompt.projection();
            const selections = selection_indices(app, &footer_ctx, visible_approval);
            const decision_open = app.surfaces.approval_prompt.isActive() or app.surfaces.question_prompt.isActive();
            const panel_sigs = panel_signatures(&footer_ctx, decision_open);
            footer_ctx.selection = selection_motion.Frame.prepare(sample, requests, &selections);
            footer_ctx.selection.preparePanel(sample, requests, panel_sigs.panel, panel_sigs.usage);
            const compaction_running = if (footer_ctx.compaction.operation) |operation| operation.active() and operation.visible(footer_ctx.now_ms) else false;
            const turn_running = footer_ctx.stream.active or footer_ctx.pending_prompt_activity or footer_ctx.completed_assistant_presentation_tail or compaction_running;
            footer_ctx.background_ring = !turn_running and !decision_open and footer_ctx.background.running;
            const indicator = render_request.liveIndicator(turn_running, decision_open, footer_ctx.background.running, true);
            footer_ctx.picker_spinner_allowed = indicator == .none or indicator == .welcome;
            var progress_panel = try compose_progress_panel(app, sample, footer_ctx.now_ms, decision_open);
            defer progress_panel.deinit(app.alloc);
            // Immediate feedback takes the first banner slot so clipping other
            // rows cannot hide it. The stream activity and Escape stay live.
            const start = if (decision_open) 0 else @min(app.render.pending_local_rows, app.shell.layout.rows / 2);
            const panel_end = start + progress_panel.lines.items.len;
            const banner_rows = try app.alloc.alloc([]const u8, panel_end + footer_ctx.progress_panel_rows.len);
            defer app.alloc.free(banner_rows);
            fill_deferred_notice_rows(app, banner_rows[0..start]);
            @memcpy(banner_rows[start..panel_end], progress_panel.lines.items);
            @memcpy(banner_rows[panel_end..], footer_ctx.progress_panel_rows);
            footer_ctx.progress_panel_rows = banner_rows;
            footer_ctx.turn_status.step = progress_panel_presentation.currentStep(&app.render.progress);
            footer_ctx.turn_status.planning = progress_panel_presentation.planning(&app.render.progress);
            const pending_layouts = try render_input.pending_layouts_for_frame(app.alloc, footer_ctx.steering_messages, footer_ctx.follow_up_messages, shell.layout.cols);
            defer mem_utils.free(app.alloc, pending_layouts.items);
            footer_ctx.pending_layouts = pending_layouts;
            const reconciliation = switch (try reconcile_before_frame_render(app, render_input.pendingBannerRows(footer_ctx, shell.layout.cols))) {
                .inline_render => |value| value,
                .file_approval_screen => return render_approval_screen(app, sample),
                .crew_view_screen => return .{ .shadow_state = .committed, .motion = Surfaces.render_crew(app, sample) },
                .visual_viewer_screen => return .{ .shadow_state = .committed, .motion = Surfaces.render_visual_viewer(app, sample) },
            };
            const commits_transcript = !reconciliation.alternate_screen_owns_rendering;
            const pending_notices = if (pending != null) try pending_notice_tail(app) else try app.alloc.alloc(u8, 0);
            defer app.alloc.free(pending_notices);
            var pending_card = if (commits_transcript and !shell.fullTranscriptActive())
                if (pending) |submission| try build_pending_card(app.alloc, shell, submission.draft, pending_notices, checkpoint) else null
            else
                null;
            defer if (pending_card) |*card| card.deinit(app.alloc);
            const active_committed_layout = if (reconciliation.alternate_screen_owns_rendering)
                app.terminal.alternate_frame_layout
            else
                shell.committed_frame_layout;

            var attempt_invalidations = snapshot.invalidations;
            shell.normalizeFrameInvalidations(&attempt_invalidations);
            var frame_redraw = snapshot.reasons.count() > 0 or !attempt_invalidations.isEmpty();
            const body_rows: usize = if (shell.fullTranscriptActive()) shell.layout.rows else shell.layout.content_bottom;

            var prepared_transcript: ?transcript_painter.PreparedTranscriptSurfacePaint = null;
            defer if (prepared_transcript) |*prepared| prepared.deinit(app.alloc);
            var viewer_header: std.ArrayList(u8) = .empty;
            defer viewer_header.deinit(app.alloc);
            var viewer_clock_origin_ms: ?i64 = null;
            var owned_transcript_source: ?transcript_runtime.TranscriptPreparationSource = null;
            defer if (owned_transcript_source) |*source| source.deinit(app.alloc);
            var transcript_source: ?*transcript_runtime.TranscriptPreparationSource = null;
            defer shell.releaseBorrowedTranscriptSource();
            var full_transcript_projection: ?*full_transcript_screen.Projection = null;
            var transcript_transition: ?transcript_runtime.TranscriptTransition = null;
            defer if (transcript_transition) |*transition| transition.deinit(app.alloc);
            var footer_measurement: ?surface_frame.SurfaceFooterMeasurement = null;
            defer if (footer_measurement) |*measurement| measurement.deinit(app.alloc);
            const extra_rows_before = shell.extra_input_rows;
            const reserved_rows_before = shell.footer_reserved_base_rows;
            var restore_footer_prepare_state = true;
            defer if (restore_footer_prepare_state) {
                shell.extra_input_rows = extra_rows_before;
                shell.footer_reserved_base_rows = reserved_rows_before;
            };
            {
                footer_ctx.transcript_depth = shell.transcriptPresentationDepth();
                footer_ctx.transcript_viewer = transcript_viewer_hint(app, &transcript_viewer_buf);
                if (shell.fullTranscriptActive()) {
                    full_transcript_projection = try shell.preparedFullTranscriptPageProjectionInterruptible(diff_resolver(app), null, checkpoint);
                }
                footer_measurement = try surface_frame.measureSurfaceFooter(app.alloc, shell, visible_approval, footer_ctx);
                if (!shell.fullTranscriptActive()) {
                    if (try shell.pendingResumeSourceInterruptible(app.alloc, checkpoint)) |source| {
                        transcript_source = source;
                    } else if (try shell.borrowCachedTranscriptSourceInterruptible(app.alloc, checkpoint)) |source| {
                        transcript_source = source;
                    } else {
                        owned_transcript_source = try shell.cachedTranscriptSourceInterruptible(app.alloc, checkpoint);
                    }
                    if (transcript_source == null) transcript_source = &owned_transcript_source.?;
                }
            }
            const measurement = &footer_measurement.?;
            const footer_reservation_changed = measurement.changesFooterReservation(shell);
            const replay_displaced_footer_history = measurement.replaysDisplacedTranscriptHistory(shell);

            var footer_frame: surface_frame.SurfaceFooterFrame = undefined;
            var footer_frame_initialized = false;
            defer if (footer_frame_initialized) footer_frame.deinit(app.alloc);
            var solved_layout: ?render_engine.frame_layout.FrameLayout = null;
            var resolved_target: ?transcript_runtime.TranscriptRuntime.ResolvedTranscriptTarget = null;
            var scroll_plan = render_engine.frame_scroll_plan.FrameScrollPlan.none(shell.layout.rows, shell.owned_top_row);
            {
                const canonical_preview = if (transcript_source) |source|
                    source.preview
                else
                    render_engine.frame_layout.TranscriptFlowPreview{
                        .natural_visual_rows = @intCast(@min(body_rows, @as(usize, std.math.maxInt(u16)))),
                        .cursor_row = shell.cursor_row,
                        .cursor_col = shell.cursor_col,
                        .replaceable_row = shell.replaceable_row,
                    };
                const transcript_preview = preview_with_pending_card(canonical_preview, pending_card);
                const neutral_footer = measurement.frameLayoutMeasurement();
                var frame_activity = frame_activity_state(shell, measurement);
                if (pending_card != null and frame_activity == .thinking) {
                    // The pending tail already includes the transcript cursor's blank row.
                    frame_activity.thinking.gap_above_activity = render_engine.transcript_blocks.blockGapRowsBetween(.user_turn, .assistant_turn) -| 1;
                }
                var fixed_point_ctx = FixedPointTranscriptContext{
                    .app = app,
                    .presentation_shell = shell,
                    .prepare_transcript = !shell.fullTranscriptActive(),
                    .source = transcript_source,
                    .prepared_transcript = &prepared_transcript,
                    .resolved_target = &resolved_target,
                    .footer_reservation_changed = footer_reservation_changed,
                    .replay_displaced_footer_history = replay_displaced_footer_history,
                    .footer_measurement = measurement,
                    .activity_projection = measurement.activity_projection,
                    .frame_activity = frame_activity,
                    .attempt_invalidations = attempt_invalidations,
                    .pending_tail_rows = if (pending_card) |card| card.row_count else 0,
                };
                const fixed_point = try render_engine.frame_fixed_point.solve(
                    FixedPointTranscriptContext,
                    &fixed_point_ctx,
                    .{
                        .terminal = shell.layout,
                        .owned_top = shell.owned_top_row,
                        .footer = neutral_footer,
                        .transcript = transcript_preview,
                        .activity = frame_activity,
                    },
                    FixedPointTranscriptContext.prepareCandidate,
                    FixedPointTranscriptContext.resolveCandidate,
                );
                const solved = fixed_point.layout;
                solved_layout = solved;
                scroll_plan = fixed_point.scroll_plan;
                const solved_footer_rows = measurement.frameLayoutRows(shell.layout.rows, solved.footer_area.top);
                const solved_viewport = if (resolved_target) |target|
                    target.selection()
                else if (prepared_transcript) |*prepared|
                    prepared.selection
                else
                    surface_frame.currentSurfaceFooterTranscriptState(shell).selection;
                const solved_activity = render_engine.activity_placement.resolve(measurement.activity_projection, frame_activity, solved);
                const cursor_visible = measurement.input_visible;
                const cursor_target = if (resolved_target) |target|
                    render_engine.paint_plan.FrameCursorTarget{ .row = target.cursorRow(), .col = target.cursorCol(), .visible = cursor_visible }
                else if (prepared_transcript) |*prepared|
                    render_engine.paint_plan.FrameCursorTarget{ .row = prepared.cursor.cursor_row, .col = prepared.cursor.cursor_col, .visible = cursor_visible }
                else
                    render_engine.paint_plan.FrameCursorTarget{ .row = solved_footer_rows.input_base, .col = 1, .visible = cursor_visible };
                const solved_plan = solved.toPaintPlan(.{
                    .footer_rows = solved_footer_rows,
                    .viewport = solved_viewport,
                    .activity = solved_activity,
                    .invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
                    .synchronized_update = app.shell.sync_updates_enabled,
                    .cursor_target = cursor_target,
                    .preserve_scrollback = !shell.pending_scroll_compact,
                    .reset_terminal = !reconciliation.alternate_screen_owns_rendering and app.shell.terminal_reset_pending,
                });
                footer_frame = try surface_frame.prepareMeasuredSurfaceFooterFrameForPlan(
                    app.alloc,
                    shell,
                    &frame_redraw,
                    visible_approval,
                    footer_ctx,
                    measurement,
                    solved_plan,
                    attempt_invalidations,
                );
                footer_frame_initialized = true;
                try footer_frame.paint.validate();
                if (prepared_transcript) |*prepared| try validate_prepared_transcript_fits_plan(prepared, footer_frame.paint);
                if (full_transcript_projection) |projection| {
                    const band = footer_frame.paint.transcript_band;
                    var header = transcript_viewer_header(app, io_mod.milliTimestamp());
                    if (app.shell.fullTranscriptAgentView()) |view| {
                        if (view.running) viewer_clock_origin_ms = view.started_at_ms;
                    }
                    const area: render_engine.frame_layout.FrameRect = if (band.isEmpty() or band.top == band.bottom)
                        .empty()
                    else
                        .{ .top = band.top + 1, .bottom = band.bottom };
                    if (!area.isEmpty()) {
                        const staged = try shell.prepareFullTranscriptSurfacePaintInterruptible(app.alloc, &app.metrics, projection, null, area, checkpoint);
                        if (staged.owned_source) |source| {
                            owned_transcript_source = source;
                            transcript_source = &owned_transcript_source.?;
                        } else {
                            transcript_source = staged.borrowed_source.?;
                        }
                        prepared_transcript = staged.prepared;
                        footer_frame.paint.viewport = prepared_transcript.?.selection;
                        try validate_prepared_transcript_fits_plan(&prepared_transcript.?, footer_frame.paint);
                        if (staged.position) |position| {
                            const presented: transcript_viewer.Position = .{
                                .first_entry = position.first_entry,
                                .last_entry = position.last_entry,
                                .total_entries = position.total_entries,
                            };
                            header.position = presented;
                            header.turn = position.turn;
                            header.turn_total = position.turn_total;
                            var hint = footer_ctx.transcript_viewer;
                            hint.position = presented;
                            try transcript_viewer.replaceHintRow(app.alloc, &footer_frame.composed, footer_frame.paint.footer.hint, hint, shell.layout.cols, app.locale);
                        }
                    }
                    if (!band.isEmpty()) viewer_header = try transcript_viewer.composeHeaderRow(app.alloc, header, shell.layout.cols, app.locale);
                }
            }
            if (commits_transcript) {
                if (transcript_source) |source| if (prepared_transcript) |*prepared| {
                    if (shell.fullTranscriptActive()) return error.InvalidFullTranscriptRoute;
                    const target = resolved_target orelse return error.MissingResolvedTranscriptTarget;
                    transcript_transition = try shell.sealTranscriptTransition(app.alloc, source, prepared, &footer_frame.paint, target);
                };
            }
            const committed_layout = solved_layout orelse return error.MissingSolvedFrameLayout;
            const observation_activity = measurement.activity_projection;
            var frame_ctx = FramePaintContext{
                .app = app,
                .presentation_shell = shell,
                .body = .transcript,
                .prepared_transcript = if (prepared_transcript) |*prepared| prepared else null,
                .footer_frame = &footer_frame,
                .activity_style = switch (observation_activity) {
                    .turn_thinking => |thinking| switch (thinking.tone) {
                        .thinking => .thinking,
                        .neutral => .neutral,
                        .warning => .warning,
                        .success => .success,
                        .danger => .danger,
                    },
                    .none, .tool_slot => .thinking,
                },
                .activity_result = .{ .painted = false, .row = 0, .overlay = false },
                .sample = sample,
                .indicator = indicator,
                .selection = footer_ctx.selection,
                .viewer_header = viewer_header.items,
            };
            var selection_shown = footer_frame.composed.selection_shown;
            const banner = footer_frame.paint.footer;
            const banner_rows_visible = banner.banner_rows -| @as(u16, @intFromBool(banner.banner_rows > 1));
            if (commits_transcript and !shell.fullTranscriptActive() and banner.banner_active and
                progress_panel.lines.items.len != 0 and panel_end <= banner_rows_visible)
            {
                for (progress_panel.motion.painted.keys[0..progress_panel.motion.painted.len]) |key| frame_ctx.painted.add(key);
                frame_ctx.deadline.merge(progress_panel.motion.deadline);
                if (app.render.progress_focus.focused) selection_shown.insert(.progress_focus);
            }
            frame_ctx.presentation.selection_indices = selections.onlyShown(selection_shown);
            frame_ctx.presentation.panel_signature = if (footer_frame.composed.panel_reveal_shown) panel_sigs.panel else null;
            frame_ctx.presentation.usage_bar_signature = if (footer_frame.composed.usage_bar_shown) panel_sigs.usage else null;
            if (viewer_clock_origin_ms) |origin| frame_ctx.presentation.label_clock_origin_ms = origin;
            frame_ctx.presentation.tool_entry_id = marker_tool_entry_id(footer_ctx.activity);
            frame_ctx.crossfade_start_ms = activity_crossfade_start(requests, sample, frame_ctx.activity_style, footer_frame.label());
            if (!reconciliation.alternate_screen_owns_rendering and !shell.fullTranscriptActive()) {
                if (prepared_transcript) |*prepared| {
                    frame_ctx.caret_target = shimmer_runtime.streamCaretTarget(shell, prepared, footer_ctx.stream.active);
                    if (sample.runs(.spinner)) frame_ctx.code_spinner_target = shimmer_runtime.codeCallSpinnerTarget(shell, prepared);
                    const targets = queue_marker_targets(
                        requests,
                        shell,
                        prepared,
                        sample,
                        frame_ctx.presentation.tool_entry_id,
                        if (frame_ctx.code_spinner_target) |target| target.entry_id else null,
                        &frame_ctx.markers,
                        &frame_ctx.durations,
                    );
                    frame_ctx.marker_count = targets.markers;
                    frame_ctx.duration_count = targets.durations;
                    frame_ctx.tail_fade = shimmer_runtime.queueTailFade(requests, shell, sample, footer_ctx.stream.active, &frame_ctx.presentation.stream_tail);
                    if (shimmer_runtime.wordmarkRow(prepared)) |row| {
                        if (footer_frame.paint.transcript_band.containsRow(row)) {
                            frame_ctx.presentation.welcome_committed = true;
                            if (indicator == .welcome and !footer_frame.composed.picker_spinner_shown and !footer_frame.composed.panel_reveal_shown) {
                                const reveal = wordmark_reveal_start(requests, sample);
                                if (reveal != null or sample.runs(.wordmark_sweep)) frame_ctx.wordmark = .{ .row = row, .reveal_start_ms = reveal };
                            }
                        }
                    }
                }
            }
            const document_append = if (transcript_transition) |*transition|
                transition.document_append
            else
                render_engine.frame_scroll_plan.FrameDocumentAppend{};
            var transcript_body: render_engine.frame_builder.TranscriptBodyDisposition = if (transcript_transition) |*transition| switch (transition.body_disposition) {
                .paint => .paint,
                .retain_committed => |retained| .{ .retain = retained },
            } else .paint;
            const pending_preview_deferred = if (pending_card) |card| if (prepared_transcript) |prepared|
                card.leading_advance_rows == 0 and prepared.cursor.cursor_col > 1
            else
                false else false;
            var pending_paint = if (pending_preview_deferred) null else if (pending_card) |card|
                PendingCardPaint.init(card, footer_frame.paint.transcript_band, if (prepared_transcript) |prepared| prepared.cursor.cursor_row else null, !footer_frame.paint.activity_band.isEmpty())
            else
                null;
            if (pending_paint != null) transcript_body = .paint;
            if (requests.committed_presentation.overlays.len > 0 or
                frame_ctx.caret_target != null or frame_ctx.marker_count > 0 or
                frame_ctx.duration_count > 0 or frame_ctx.tail_fade.len > 0 or
                frame_ctx.code_spinner_target != null or frame_ctx.wordmark != null)
            {
                transcript_body = .paint;
            }
            const observation_rows = if (transcript_transition) |*transition| switch (transition.body_disposition) {
                .paint => transition.row_provenance,
                .retain_committed => shell.committedRowProvenance(),
            } else shell.committedRowProvenance();
            var counters: render_engine.frame_builder.TraceCounters = .{};
            try build_checkpoint.poll(checkpoint);
            if (footer_frame.paint.reset_terminal and app.terminal.alternate_screen_owner == .none) {
                app.terminal.clearTmuxScreenAndHistory(app.alloc, app.shell.stdout_file);
            }
            var frame_shell = SurfaceFrameShell.init(&app.shell, shell, active_committed_layout);
            const result = try render_engine.frame_builder.buildAndFlushFrame(app.alloc, &frame_shell, &app.metrics, .{
                .plan = footer_frame.paint,
                .committed_layout = active_committed_layout,
                .body = frame_ctx.body,
                .transcript_body = transcript_body,
                .scroll_plan = scroll_plan,
                .document_append = document_append,
                .terminal_transition = reconciliation.terminal_transition,
                .transient_erase = requests.committed_presentation.overlays.slice(),
                .body_painter = .{ .ctx = &frame_ctx, .paint = FramePaintContext.paintBody },
                .transcript_tail_painter = if (pending_paint) |*paint| .{ .ctx = paint, .paint = PendingCardPaint.paint } else null,
                .footer_painter = .{ .ctx = &frame_ctx, .paint = FramePaintContext.paintFooter },
                .activity_painter = .{ .ctx = &frame_ctx, .paint = FramePaintContext.paintActivity },
                .trace_counters = &counters,
                .scratch = &app.shell.frame_scratch,
                .observation = .{
                    .observer = &shell.ui_observer,
                    .row_provenance = observation_rows,
                    .activity = observation_activity,
                    .stream_active = footer_ctx.stream.active,
                    .completed_assistant_presentation_tail = footer_ctx.completed_assistant_presentation_tail,
                },
            });
            const scroll_commit = result.scrollCommit(scroll_plan);
            telemetry.log(.debug, "frame_diff", .{}, "attempt_result transcript_body={s} body_paints={d} retained_changed_cells={d} document_append_bytes={d} planned_scroll_rows={d} committed_scroll_rows={d} accepted_scroll_rows={d} unplanned_scroll_rows={d} changed_cells={d} shadow_state={s}", .{
                @tagName(transcript_body),                  counters.body_paints,                        counters.retained_transcript_changed_cells,  document_append.bytes.len,
                scroll_commit.planned_terminal_scroll_rows, scroll_commit.physical_terminal_scroll_rows, scroll_commit.accepted_terminal_scroll_rows, scroll_commit.unplanned_terminal_scroll_rows,
                result.changed_cells,                       @tagName(result.state()),
            });
            if (commits_transcript) {
                shell.consumeFrameScrollCommit(app.alloc, scroll_plan, result, if (transcript_transition) |*transition| transition else null);
            }
            if (result.is_committed() and reconciliation.alternate_screen_owns_rendering) {
                app.terminal.alternate_frame_layout = render_engine.frame_layout.CommittedLayoutSnapshot.fromLayout(committed_layout);
            }
            if (result.is_committed()) switch (reconciliation.terminal_transition) {
                .none => {},
                .restore_normal_screen => app_lifecycle.commitApprovalInlineRestore(&app.terminal),
            };
            if (result.is_committed() and commits_transcript) {
                restore_footer_prepare_state = false;
                shell.has_committed_frame = true;
                shell.terminal_reset_pending = false;
                if (transcript_transition == null) {
                    shell.committed_frame_layout = render_engine.frame_layout.CommittedLayoutSnapshot.fromLayout(committed_layout);
                    shell.invalidateTranscriptAnchor("empty_transcript_commit");
                }
                surface_frame.commitSurfaceFooterFrame(app.alloc, shell, &footer_frame, measurement);
                shell.shimmer_active = frame_ctx.activity_result.painted;
                shell.shimmer_is_overlay = frame_ctx.activity_result.overlay;
                if (scroll_plan.remaining_inline_advance_rows > 0) {
                    shell.markTranscriptDirty();
                } else if (!requests.hasReason(.transcript)) {
                    shell.transcript_band_dirty = false;
                }
                if (!requests.hasReason(.external_damage)) shell.footer_viewport.clearExternalInvalidation();
            }
            return .{
                .shadow_state = result.state(),
                .motion = frame_ctx.committedMotion(result.bytes_written),
                .presentation = frame_ctx.presentation,
                .warning_visible = !reconciliation.alternate_screen_owns_rendering and footer_frame.composed.danger_status_visible,
                .pending_submission_id = if (pending_card != null and (pending_paint != null or pending_preview_deferred)) pending.?.id else null,
                .file_picker_painted = result.is_committed() and commits_transcript and measurement.show_picker and
                    measurement.picker_kind == .file and measurement.picker_rows > 0,
            };
        }

        fn render_approval_screen(app: *App, sample: motion.Sample) !FrameAttemptResult {
            const approval = app.surfaces.approval_prompt.projection() orelse return error.MissingApprovalRequest;
            const request_view = approval.request;
            const clear_display = approval_screen_needs_clear(
                app.terminal.fileApprovalScreenActive(),
                request_view.id,
                approval.request_generation,
                app.shell.layout,
                app.surfaces.approval_screen.screen_commit,
            );
            app.surfaces.approval_screen.invalidateScreenCommit();
            app_lifecycle.enterApprovalScreen(&app.terminal, &app.shell, &app.metrics) catch return fail_approval_screen(app);
            if (app.shell.shadow_vt) |grid| {
                if (grid.cols != app.shell.layout.cols or grid.rows != app.shell.layout.rows) {
                    grid.resize(app.shell.layout.cols, app.shell.layout.rows) catch return fail_approval_screen(app);
                }
            }
            var transcript_source: ?transcript_runtime.TranscriptPreparationSource = null;
            defer if (transcript_source) |*source| source.deinit(app.alloc);
            const document: approval_screen.TranscriptDocument = switch (approval_screen.transcriptDocumentPlan(
                approval,
                &app.surfaces.approval_screen,
                app.shell.entries.items,
                app.shell.layout,
            ) catch return fail_approval_screen(app)) {
                .none => .none,
                .progressive => |present| .{ .progressive = present },
                .projected => blk: {
                    transcript_source = app.shell.cachedTranscriptSource(app.alloc) catch return fail_approval_screen(app);
                    break :blk .{ .projected = transcript_source.?.bytes };
                },
            };
            const requests = &app.shell.render_requests;
            var selections: selection_motion.Indices = .{};
            selections.set(.approval, .{ .index = approval.choice_index, .scope = approval.request_generation });
            const selection = selection_motion.Frame.prepare(sample, requests, &selections);
            var screen = approval_screen.paint(app.alloc, approval, &app.surfaces.approval_screen, document, app.shell.layout, clear_display, selection.tint(.approval)) catch return fail_approval_screen(app);
            defer screen.deinit(app.alloc);
            // Keep mouse tracking active for file approvals even when unscrollable so
            // terminal alternate-scroll does not turn wheel input into choice arrows.
            app_lifecycle.setApprovalScreenMouseTracking(&app.terminal, &app.shell, &app.metrics, request_view.file != null or screen.document_scrollable) catch return fail_approval_screen(app);
            app_lifecycle.writeLifecycleTerminalBytes(&app.shell, &app.metrics, screen.bytes) catch return fail_approval_screen(app);
            const commit: interaction_state.ApprovalScreenCommit = .{
                .request_id = request_view.id,
                .request_generation = approval.request_generation,
                .rows = app.shell.layout.rows,
                .cols = app.shell.layout.cols,
                .file_identity_visible = screen.file_identity_visible,
                .all_decision_controls_visible = screen.all_decision_controls_visible,
                .changed_or_notice_visible = screen.changed_or_notice_visible,
                .document_scrollable = screen.document_scrollable,
            };
            app.surfaces.approval_screen.recordScreenCommit(request_view.id, commit);
            app.shell.ui_observer.observeAlternateScreen(app.alloc, .{
                .request_id = request_view.id,
                .rows = app.shell.layout.rows,
                .cols = app.shell.layout.cols,
                .file_identity_visible = screen.file_identity_visible,
                .all_decision_controls_visible = screen.all_decision_controls_visible,
                .changed_or_notice_visible = screen.changed_or_notice_visible,
                .document_scrollable = screen.document_scrollable,
            });
            if (screen.needs_full_file_projection) app.shell.render_requests.request(.modal);
            var committed_motion: render_request.CommittedMotion = .{ .sample = sample, .independent_loop = screen.all_decision_controls_visible };
            if (screen.all_decision_controls_visible) selection.notePainted(.approval, &committed_motion.painted, &committed_motion.deadline);
            return .{
                .shadow_state = .committed,
                .motion = committed_motion,
                .presentation = .{ .selection_indices = if (screen.all_decision_controls_visible) selections else .{} },
            };
        }

        /// The review screen could not be shown: leave it and let Surfaces
        /// settle the request through the host, never locally.
        fn fail_approval_screen(app: *App) !FrameAttemptResult {
            _ = app_lifecycle.leaveApprovalScreen(&app.terminal, &app.shell, &app.metrics) catch {};
            try Surfaces.approval_screen_failed(app);
            app.shell.render_requests.request(.modal);
            return .{ .shadow_state = .committed };
        }

        const FixedPointTranscriptContext = struct {
            app: *App,
            presentation_shell: *transcript_runtime.TranscriptRuntime,
            prepare_transcript: bool,
            source: ?*const transcript_runtime.TranscriptPreparationSource,
            prepared_transcript: *?transcript_painter.PreparedTranscriptSurfacePaint,
            resolved_target: *?transcript_runtime.TranscriptRuntime.ResolvedTranscriptTarget,
            footer_reservation_changed: bool,
            replay_displaced_footer_history: bool,
            footer_measurement: *const surface_frame.SurfaceFooterMeasurement,
            activity_projection: activity_runtime.ActivityProjection,
            frame_activity: render_engine.frame_layout.ActivityState,
            attempt_invalidations: render_engine.paint_plan.FrameInvalidationSet,
            pending_tail_rows: u16 = 0,
            scroll_facts: ?transcript_runtime.TranscriptScrollFacts = null,

            fn prepareCandidate(self: *@This(), candidate: render_engine.frame_layout.FrameLayout) !render_engine.frame_fixed_point.CandidatePreparation {
                if (self.prepared_transcript.*) |*prepared| {
                    prepared.deinit(self.app.alloc);
                    self.prepared_transcript.* = null;
                }
                self.resolved_target.* = null;
                self.scroll_facts = null;
                if (!self.prepare_transcript or candidate.transcript_area.isEmpty()) return .{
                    .inline_advance_rows = 0,
                    .occupied_transcript_rows = candidate.transcript_area.height(),
                };
                const source = self.source orelse return error.MissingTranscriptPreparationSource;
                const canonical_area = transcript_area_before_pending_tail(candidate.transcript_area, self.pending_tail_rows);
                if (canonical_area.isEmpty()) return .{
                    .inline_advance_rows = 0,
                    .occupied_transcript_rows = @min(self.pending_tail_rows, candidate.transcript_area.height()),
                };
                self.prepared_transcript.* = try self.presentation_shell.prepareTranscriptSurfacePaintFromSourceForFrame(
                    self.app.alloc,
                    &self.app.metrics,
                    source,
                    canonical_area,
                    self.footer_reservation_changed,
                );
                const prepared = &self.prepared_transcript.*.?;
                const scroll_facts = try self.presentation_shell.prepareTranscriptScrollFactsForFrame(
                    self.app.alloc,
                    source,
                    prepared,
                    self.footer_reservation_changed,
                    self.replay_displaced_footer_history,
                );
                self.scroll_facts = scroll_facts;
                const occupied = if (prepared.selection.last_visible_row >= canonical_area.top)
                    prepared.selection.last_visible_row - canonical_area.top + 1
                else
                    0;
                return .{
                    .inline_advance_rows = scroll_facts.planned_rows,
                    .occupied_transcript_rows = @min(occupied +| self.pending_tail_rows, candidate.transcript_area.height()),
                };
            }

            fn resolveCandidate(
                self: *@This(),
                candidate: render_engine.frame_layout.FrameLayout,
                scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
            ) !render_engine.frame_fixed_point.CandidateResolution {
                const candidate_rows = candidate.transcript_area.height();
                if (!self.prepare_transcript or candidate.transcript_area.isEmpty()) return .{ .occupied_transcript_rows = candidate_rows };
                if (transcript_area_before_pending_tail(candidate.transcript_area, self.pending_tail_rows).isEmpty()) return .{
                    .occupied_transcript_rows = @min(self.pending_tail_rows, candidate_rows),
                };
                const source = self.source orelse return error.MissingTranscriptPreparationSource;
                const prepared = if (self.prepared_transcript.*) |*value| value else return error.MissingTranscriptPaint;
                const scroll_facts = self.scroll_facts orelse return error.MissingTranscriptScrollFacts;
                const footer_rows_for_candidate = self.footer_measurement.frameLayoutRows(self.presentation_shell.layout.rows, candidate.footer_area.top);
                const activity = render_engine.activity_placement.resolve(self.activity_projection, self.frame_activity, candidate);
                var candidate_plan = candidate.toPaintPlan(.{
                    .footer_rows = footer_rows_for_candidate,
                    .viewport = prepared.selection,
                    .activity = activity,
                    .invalidation = render_engine.paint_plan.FrameInvalidationSet.empty(),
                    .cursor_target = .{ .row = prepared.cursor.cursor_row, .col = prepared.cursor.cursor_col, .visible = true },
                });
                candidate_plan.invalidation = try surface_invalidation.resolveCandidateFrameInvalidations(
                    self.presentation_shell,
                    candidate_plan,
                    self.footer_measurement.frameInvalidationUpdate(),
                    self.attempt_invalidations,
                );
                const destructive = render_engine.frame_retention.transcriptAreaHasDestructiveInvalidation(
                    self.presentation_shell.committed_frame_layout.transcript_area,
                    candidate_plan.invalidation,
                );
                const target = try self.presentation_shell.resolveTranscriptTransitionTargetForFrameInArea(
                    self.app.alloc,
                    source,
                    prepared,
                    render_engine.frame_layout.CommittedLayoutSnapshot.fromLayout(candidate),
                    transcript_area_before_pending_tail(candidate.transcript_area, self.pending_tail_rows),
                    scroll_plan,
                    scroll_facts,
                    destructive,
                    activity == .overlay_entry,
                );
                self.resolved_target.* = target;
                return .{ .occupied_transcript_rows = @min(target.occupiedTranscriptRows() +| self.pending_tail_rows, candidate_rows) };
            }
        };

        const FramePaintContext = struct {
            app: *App,
            presentation_shell: *transcript_runtime.TranscriptRuntime,
            body: render_engine.frame_builder.FrameBody,
            prepared_transcript: ?*const transcript_painter.PreparedTranscriptSurfacePaint,
            footer_frame: *const surface_frame.SurfaceFooterFrame,
            activity_style: shimmer_runtime.ActivityPaintStyle,
            activity_result: render_engine.paint_plan.ActivityPaintResult,
            sample: motion.Sample = .{},
            indicator: render_request.LiveIndicator = .none,
            selection: selection_motion.Frame = .{},
            caret_target: ?shimmer_runtime.StreamCaretTarget = null,
            code_spinner_target: ?shimmer_runtime.CodeCallSpinnerTarget = null,
            markers: [motion.effects.capacity]MarkerPaint = undefined,
            marker_count: u8 = 0,
            durations: [motion.effects.capacity]DurationPaint = undefined,
            duration_count: u8 = 0,
            tail_fade: shimmer_runtime.TailFade = .{},
            wordmark: ?WordmarkPaint = null,
            crossfade_start_ms: ?i64 = null,
            deadline: motion.clock.Deadline = .{},
            painted: motion.effects.Painted = .{},
            presentation: render_request.CommittedPresentation = .{},
            viewer_header: []const u8 = "",

            fn paintBody(ctx: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) anyerror!void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                switch (self.body) {
                    .transcript => {
                        if (surface.plan.transcript_band.isEmpty()) return;
                        if (self.prepared_transcript) |prepared| {
                            _ = try self.presentation_shell.paintPreparedTranscriptIntoSurface(self.app.alloc, surface, prepared);
                        }
                        if (self.viewer_header.len > 0) {
                            _ = try surface.writeAnsiBandNoWrap(surface.plan.transcript_band.top, 1, self.viewer_header, .transcript, .same_owner);
                        }
                    },
                    .subagent_panel => |text| {
                        if (surface.plan.transcript_band.isEmpty() or text.len == 0) return;
                        const rows = surface.plan.transcript_band.bottom - surface.plan.transcript_band.top + 1;
                        _ = try surface.writeAnsiBand(surface.plan.transcript_band.top, rows, text, .transcript, .same_owner);
                    },
                    .none => {},
                }
            }

            fn paintFooter(ctx: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) anyerror!void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                _ = try footer_viewport.paintFooterIntoSurface(surface, &self.footer_frame.composed);
                selection_motion.report(
                    self.selection,
                    self.footer_frame.composed.selection_shown,
                    &self.painted,
                    &self.deadline,
                );
                self.selection.notePanelPainted(
                    self.footer_frame.composed.panel_reveal_shown,
                    self.footer_frame.composed.usage_bar_shown,
                    &self.painted,
                    &self.deadline,
                );
                if (self.footer_frame.composed.picker_spinner_shown and (self.indicator == .none or self.indicator == .welcome)) {
                    self.deadline.loop(self.sample, .spinner);
                }
                if (self.indicator == .background and self.footer_frame.composed.background_ring_shown) {
                    if (motion.spec.resolve(.background_ring, self.sample.level, self.sample.color)) |effect| self.deadline.loop(self.sample, effect);
                }
            }

            fn paintActivity(ctx: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) anyerror!void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                var activity_sample = self.sample;
                if (self.indicator != .turn) activity_sample.level = .off;
                const input: shimmer_runtime.ActivityPaintInput = .{
                    .label = self.footer_frame.label(),
                    .sample = activity_sample,
                    .style = self.activity_style,
                    .crossfade_start_ms = self.crossfade_start_ms,
                };
                self.activity_result = try shimmer_runtime.paintActivityIntoSurface(surface, input);
                if (self.activity_result.painted) {
                    self.presentation.label_clock_origin_ms = self.footer_frame.label_clock_origin_ms;
                    shimmer_runtime.activityLoops(&self.deadline, activity_sample);
                    const text = shimmer_runtime.thinkingRowText(surface.plan.activity, input);
                    self.presentation.activity_text_hash = shimmer_runtime.activityTextHash(text orelse input.label);
                    if (text) |visible| {
                        if (visible.len > 0) self.deadline.loop(activity_sample, .label_sweep);
                        if (self.crossfade_start_ms) |start| {
                            self.painted.add(.{ .surface = .activity, .id = shimmer_runtime.activityTextHash(visible) });
                            self.deadline.tween(self.sample, .label_crossfade, start);
                        }
                    }
                }
                const overlays = &self.presentation.overlays;
                if (self.caret_target) |caret| if (!overlays.full() and self.indicator == .turn and !self.activity_result.painted) {
                    if (try shimmer_runtime.paintStreamCaret(surface, caret.row, caret.col, self.sample)) |cell| {
                        overlays.append(cell);
                        self.deadline.loop(self.sample, .breath);
                    }
                };
                for (self.markers[0..self.marker_count]) |marker| {
                    if (overlays.full()) break;
                    const cell = switch (marker.effect) {
                        .marker_settle => try shimmer_runtime.paintMarkerSettle(surface, marker.target, self.sample, marker.start_ms),
                        else => try shimmer_runtime.paintMarkerHold(surface, marker.target, self.sample, marker.start_ms),
                    } orelse continue;
                    overlays.append(cell);
                    self.painted.add(.{ .surface = .transcript_row, .id = marker.target.entry_id });
                    if (marker.effect == .marker_settle) {
                        shimmer_runtime.markerSettleDeadline(&self.deadline, self.sample, marker.start_ms);
                    } else self.deadline.tween(self.sample, marker.effect, marker.start_ms);
                }
                for (self.durations[0..self.duration_count]) |duration| {
                    if (!try shimmer_runtime.paintDurationFade(surface, duration.row, self.sample, duration.start_ms, overlays)) continue;
                    self.painted.add(.{ .surface = .transcript_duration, .id = duration.entry_id });
                    self.deadline.tween(self.sample, .duration_fade, duration.start_ms);
                }
                if (self.code_spinner_target) |target| {
                    self.presentation.code_spinner_entry_id = target.entry_id;
                    if (!overlays.full() and self.indicator == .turn and !self.activity_result.painted and self.caret_target == null) {
                        if (try shimmer_runtime.paintCodeCallSpinner(surface, target, self.sample)) |cell| {
                            overlays.append(cell);
                            self.deadline.loop(self.sample, .spinner);
                        }
                    }
                }
                if (self.wordmark) |target| {
                    const revealed = if (target.reveal_start_ms) |start|
                        try shimmer_runtime.paintWordmarkReveal(surface, target.row, self.sample, start, overlays, &self.deadline)
                    else
                        false;
                    if (revealed) {
                        self.painted.add(wordmark_reveal_key);
                    } else if (try shimmer_runtime.paintWordmarkSweep(surface, target.row, self.sample, self.sample.loop_origin_ms, overlays)) {
                        self.deadline.loop(self.sample, .wordmark_sweep);
                    }
                }
                if (self.prepared_transcript) |prepared| {
                    try self.tail_fade.paint(surface, prepared, self.sample, overlays, &self.painted, &self.deadline);
                }
            }

            fn committedMotion(self: *const @This(), bytes_written: usize) render_request.CommittedMotion {
                return .{
                    .sample = self.sample,
                    .deadline = self.deadline,
                    .painted = self.painted,
                    .bytes_written = bytes_written,
                    .independent_loop = self.indicator == .decision or self.indicator == .background or self.wordmark != null,
                };
            }
        };
    };
}

// ---------------------------------------------------------------------------
// Frame helpers (ported from the retired app_render_runtime)
// ---------------------------------------------------------------------------

const SurfaceFrameShell = struct {
    output: *transcript_runtime.TranscriptRuntime,
    invalidation_owner: *transcript_runtime.TranscriptRuntime,
    shadow_vt: ?*@import("../core/terminal/engine.zig").Grid,
    committed_frame_layout: render_engine.frame_layout.CommittedLayoutSnapshot,
    history_reset_uses_ris: bool,

    fn init(
        output: *transcript_runtime.TranscriptRuntime,
        invalidation_owner: *transcript_runtime.TranscriptRuntime,
        committed_frame_layout: render_engine.frame_layout.CommittedLayoutSnapshot,
    ) SurfaceFrameShell {
        return .{
            .output = output,
            .invalidation_owner = invalidation_owner,
            .shadow_vt = output.shadow_vt,
            .committed_frame_layout = committed_frame_layout,
            .history_reset_uses_ris = output.history_reset_uses_ris,
        };
    }

    pub fn frameSink(self: *SurfaceFrameShell) render_engine.terminal_diff.FrameSink {
        return self.output.frameSink();
    }

    pub fn recordFrameInvalidation(self: *SurfaceFrameShell, range: render_engine.paint_plan.FrameInvalidationRange) !void {
        try self.invalidation_owner.recordFrameInvalidation(range);
    }
};

const MarkerPaint = struct {
    target: shimmer_runtime.MarkerTarget,
    effect: motion.spec.EffectId,
    start_ms: i64,
};

const DurationPaint = struct {
    entry_id: u32,
    row: u16,
    start_ms: i64,
};

const MarkerTargets = struct { markers: u8 = 0, durations: u8 = 0 };

const WordmarkPaint = struct { row: u16, reveal_start_ms: ?i64 = null };
const wordmark_reveal_key: motion.effects.Key = .{ .surface = .welcome, .id = 0 };

fn wordmark_reveal_start(requests: *render_request.RenderRequestState, sample: motion.Sample) ?i64 {
    if (!sample.runs(.wordmark_reveal)) return null;
    if (!requests.committed_presentation.welcome_committed) requests.effects.queue(.wordmark_reveal, wordmark_reveal_key);
    const active = requests.effects.find(wordmark_reveal_key) orelse return null;
    const start = active.startFor(sample);
    return if (sample.tweenDone(.wordmark_reveal, start)) null else start;
}

/// The running tool whose settling starts completion feedback: the footer's
/// effective activity, not the bare shell projection. Main's shell carried
/// route recovery, which replaces the tool slot, so a tool that runs and
/// settles under a recovery status gets no marker; the client overlays that
/// status in the footer context instead.
fn marker_tool_entry_id(activity: activity_runtime.ActivityProjection) ?u32 {
    return switch (activity) {
        .tool_slot => |slot| if (slot.active) slot.entry_id else null,
        .none, .turn_thinking => null,
    };
}

test "daemon marker tool follows the footer activity over the shell tool slot" {
    const slot: activity_runtime.ActivityProjection = .{ .tool_slot = .{ .entry_id = 7, .fallback_label = "Reading", .active = true, .kind = .read } };
    try std.testing.expectEqual(@as(?u32, 7), marker_tool_entry_id(slot));
    var settled = slot;
    settled.tool_slot.active = false;
    try std.testing.expectEqual(@as(?u32, null), marker_tool_entry_id(settled));
    try std.testing.expectEqual(@as(?u32, null), marker_tool_entry_id(.{ .turn_thinking = .{ .label = "✓ recovered  succeeded on attempt 11", .tone = .success } }));
    try std.testing.expectEqual(@as(?u32, null), marker_tool_entry_id(.none));
}

fn queue_marker_targets(
    requests: *render_request.RenderRequestState,
    shell: *const transcript_runtime.TranscriptRuntime,
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
    sample: motion.Sample,
    current_tool_entry_id: ?u32,
    current_code_entry_id: ?u32,
    markers: *[motion.effects.capacity]MarkerPaint,
    durations: *[motion.effects.capacity]DurationPaint,
) MarkerTargets {
    const marker_effect = motion.spec.resolve(.marker_settle, sample.level, sample.color) orelse return .{};
    const duration_effect = motion.spec.resolve(.duration_fade, sample.level, sample.color);
    var settled_buf: [2]u32 = undefined;
    for (shimmer_runtime.settledSinceCommit(shell, &requests.committed_presentation, current_tool_entry_id, current_code_entry_id, &settled_buf)) |entry_id| {
        requests.effects.queue(marker_effect, .{ .surface = .transcript_row, .id = entry_id });
        if (duration_effect) |effect| requests.effects.queue(effect, .{ .surface = .transcript_duration, .id = entry_id });
    }
    var counts: MarkerTargets = .{};
    for (requests.effects.slice()) |active| {
        switch (active.key.surface) {
            .transcript_row => {
                if (active.effect != .marker_hold and active.effect != .marker_settle) continue;
                if (!sample.runs(active.effect)) continue;
                const target = shimmer_runtime.markerTarget(shell, prepared, active.key.id) orelse continue;
                markers[counts.markers] = .{ .target = target, .effect = active.effect, .start_ms = active.startFor(sample) };
                counts.markers += 1;
            },
            .transcript_duration => {
                if (active.effect != .duration_fade or !sample.runs(.duration_fade)) continue;
                const target = shimmer_runtime.markerTarget(shell, prepared, active.key.id) orelse continue;
                durations[counts.durations] = .{ .entry_id = active.key.id, .row = target.row, .start_ms = active.startFor(sample) };
                counts.durations += 1;
            },
            else => {},
        }
    }
    return counts;
}

fn activity_crossfade_start(
    requests: *render_request.RenderRequestState,
    sample: motion.Sample,
    style: shimmer_runtime.ActivityPaintStyle,
    label: []const u8,
) ?i64 {
    const effect = motion.spec.resolve(.label_crossfade, sample.level, sample.color) orelse return null;
    if (style != .thinking) return null;
    const text = shimmer_runtime.thinkingActivityText(label) orelse return null;
    const key: motion.effects.Key = .{ .surface = .activity, .id = shimmer_runtime.activityTextHash(text) };
    if (requests.committed_presentation.activity_text_hash) |committed| {
        if (committed != key.id) requests.effects.queue(effect, key);
    }
    const active = requests.effects.find(key) orelse return null;
    if (active.effect != .label_crossfade) return null;
    const start = active.startFor(sample);
    return if (sample.tweenDone(.label_crossfade, start)) null else start;
}

fn validate_prepared_transcript_fits_plan(
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
    plan: render_engine.paint_plan.PaintPlan,
) !void {
    const selection = prepared.selection;
    const has_prepared_rows = prepared.total_lines > 0 or selection.last_visible_row > 0;
    if (!has_prepared_rows) return;
    if (plan.transcript_band.isEmpty() or
        selection.top_row < plan.transcript_band.top or
        selection.bottom_row > plan.transcript_band.bottom or
        selection.last_visible_row > plan.transcript_band.bottom)
    {
        return error.InvalidPaintPlan;
    }
}

const PendingSubmission = struct { id: u64, draft: Value };

fn pending_submission(app: anytype) ?PendingSubmission {
    if (comptime !@hasField(@TypeOf(app.*), "intents")) return null;
    if (!app.terminal_started or app.running()) return null;
    const state = &app.intents;
    if (state.awaiting_auth) |submission| return .{ .id = submission.id, .draft = submission.draft.value };
    if (state.head == state.queue.items.len) return null;
    return switch (state.queue.items[state.head]) {
        .command, .visual_action => null,
        .submission => |submission| if (submission.mode == .prompt or submission.mode == .background) .{ .id = submission.id, .draft = submission.draft.value } else null,
    };
}

const PendingCard = struct {
    bytes: []u8,
    row_count: u16,
    paint_rows: u16,
    leading_advance_rows: u16,

    fn deinit(self: *PendingCard, alloc: Allocator) void {
        alloc.free(self.bytes);
    }
};

/// `notice_tail` holds whole rows, each newline-terminated, painted below the
/// card; the card yields its oldest rows first when both cannot fit.
fn build_pending_card(alloc: Allocator, shell: *const transcript_runtime.TranscriptRuntime, draft: Value, notice_tail: []const u8, checkpoint: ?*build_checkpoint.BuildCheckpoint) !?PendingCard {
    var card = try WireUserCard.init(alloc, draft, "attachments");
    defer card.deinit();
    const cursor_row = @min(@max(shell.cursor_row, 1), shell.layout.content_bottom);
    const leading: u16 = if (shell.cursor_col == 1 or cursor_row >= shell.layout.content_bottom) 0 else @min(render_engine.transcript_blocks.blockSeparatorNewlineCount(.unknown_raw, .user_turn), shell.layout.content_bottom - cursor_row);
    const available = @max(shell.layout.content_bottom - cursor_row + 1 -| leading -| std.mem.count(u8, notice_tail, "\n"), 1);
    const card_rows = try @import("assistant/user_message_card.zig").buildUserPromptCardTailForTerminalPresentationInterruptible(
        alloc,
        card.turn.text,
        card.turn.images,
        shell.layout.cols,
        card.skill_tokens,
        available,
        checkpoint,
        shell.locale,
    );
    defer alloc.free(card_rows);
    if (card_rows.len == 0) return null;
    const logical = try std.mem.concat(alloc, u8, &.{ card_rows, notice_tail });
    defer alloc.free(logical);
    const rows: u16 = @intCast(@min(std.mem.count(u8, logical, "\n"), std.math.maxInt(u16)));
    const trimmed = std.mem.trimEnd(u8, logical, "\r\n");
    var wire: std.ArrayList(u8) = .empty;
    errdefer wire.deinit(alloc);
    for (trimmed, 0..) |byte, index| {
        if (byte == '\n' and (index == 0 or trimmed[index - 1] != '\r')) try wire.append(alloc, '\r');
        try wire.append(alloc, byte);
    }
    return .{ .bytes = try wire.toOwnedSlice(alloc), .row_count = rows +| leading, .paint_rows = rows, .leading_advance_rows = leading };
}

const PendingCardPaint = struct {
    bytes: []const u8,
    row: u16,
    max_rows: u16,

    fn init(card: PendingCard, band: render_engine.paint_plan.FrameBand, cursor_row: ?u16, activity_visible: bool) ?PendingCardPaint {
        if (band.isEmpty()) return null;
        const row = if (cursor_row) |base| @max(base +| card.leading_advance_rows, band.top) else band.top;
        if (row > band.bottom) return null;
        const bottom = band.bottom - @as(u16, @intFromBool(activity_visible and band.bottom > row));
        const max_rows = @min(card.paint_rows, bottom - row + 1);
        if (max_rows == 0) return null;
        var lines = std.mem.splitScalar(u8, card.bytes, '\n');
        for (0..card.paint_rows - max_rows) |_| _ = lines.next();
        return .{ .bytes = lines.rest(), .row = row, .max_rows = max_rows };
    }

    fn paint(raw: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) anyerror!void {
        const self: *PendingCardPaint = @ptrCast(@alignCast(raw));
        _ = try surface.writeAnsiBandNoWrap(self.row, self.max_rows, self.bytes, .transcript, .same_owner);
    }
};

fn preview_with_pending_card(preview: render_engine.frame_layout.TranscriptFlowPreview, pending: ?PendingCard) render_engine.frame_layout.TranscriptFlowPreview {
    const card = pending orelse return preview;
    var next = preview;
    next.natural_visual_rows +|= card.row_count;
    next.cursor_row +|= card.row_count;
    next.cursor_col = 1;
    next.replaceable_row = next.cursor_row;
    next.tail_kind = .user_turn;
    next.replaceable_active = false;
    next.trailing_boundary_blank_rows = 0;
    next.footer_boundary_gap_rows = 0;
    return next;
}

fn transcript_area_before_pending_tail(area: render_engine.frame_layout.FrameRect, rows: u16) render_engine.frame_layout.FrameRect {
    if (area.isEmpty() or rows == 0) return area;
    if (rows >= area.height()) return .empty();
    return .{ .top = area.top, .bottom = area.bottom - rows };
}

fn frame_activity_state(
    shell: *const transcript_runtime.TranscriptRuntime,
    measurement: *const surface_frame.SurfaceFooterMeasurement,
) render_engine.frame_layout.ActivityState {
    return switch (measurement.activity_projection) {
        .none, .tool_slot => .none,
        .turn_thinking => transient_activity_state(shell, measurement.activity_projection),
    };
}

fn transient_activity_state(
    shell: *const transcript_runtime.TranscriptRuntime,
    projection: activity_runtime.ActivityProjection,
) render_engine.frame_layout.ActivityState {
    return .{ .thinking = .{
        .gap_above_activity = shell.transientAssistantGapRows(),
        .activity_rows = render_input.activityProjectionRows(projection, shell.layout.cols),
        .footer_gap_after_activity = render_engine.transcript_blocks.footerBoundaryGapRowsForTail(.turn_summary),
    } };
}

noinline fn approval_screen_needs_clear(
    screen_active: bool,
    request_id: anytype,
    request_generation: u64,
    layout: types.Layout,
    commit: ?interaction_state.ApprovalScreenCommit,
) bool {
    if (!screen_active) return true;
    const prior = commit orelse return true;
    return prior.request_id != request_id or
        prior.request_generation != request_generation or
        prior.rows != layout.rows or
        prior.cols != layout.cols;
}

fn diff_styles(locale: i18n.Locale) diff_mod.FormatStyles {
    return .{
        .locale = locale,
        .added_fg = ui_render.diff_added_style,
        .removed_fg = ui_render.diff_removed_style,
        .context_fg = ui_render.dim_style,
        .added_marker_fg = ui_render.diff_added_marker_style,
        .removed_marker_fg = ui_render.diff_removed_marker_style,
        .reset = ui_render.reset_style,
    };
}

/// Typed rows of a unified patch with their old/new line numbers. Hunk and
/// file headers are structure, not content; row text borrows `patch`.
fn unified_patch_lines(alloc: Allocator, patch: []const u8) ![]diff_mod.PreviewLine {
    var rows: std.ArrayList(diff_mod.PreviewLine) = .empty;
    errdefer rows.deinit(alloc);
    var old_line: u32 = 0;
    var new_line: u32 = 0;
    var in_hunk = false;
    var lines = std.mem.splitScalar(u8, patch, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "@@")) {
            // @@ -a[,b] +c[,d] @@
            var parts = std.mem.tokenizeScalar(u8, line, ' ');
            _ = parts.next();
            const old_part = parts.next() orelse "-1";
            const new_part = parts.next() orelse "+1";
            old_line = hunk_start(old_part);
            new_line = hunk_start(new_part);
            in_hunk = true;
            continue;
        }
        if (!in_hunk or line.len == 0) continue;
        switch (line[0]) {
            '+' => {
                try rows.append(alloc, .{ .op = .addition, .new_line = new_line, .text = line[1..] });
                new_line +|= 1;
            },
            '-' => {
                try rows.append(alloc, .{ .op = .deletion, .old_line = old_line, .text = line[1..] });
                old_line +|= 1;
            },
            ' ' => {
                try rows.append(alloc, .{ .op = .context, .old_line = old_line, .new_line = new_line, .text = line[1..] });
                old_line +|= 1;
                new_line +|= 1;
            },
            '\\' => {},
            else => in_hunk = false,
        }
    }
    return rows.toOwnedSlice(alloc);
}

fn hunk_start(part: []const u8) u32 {
    if (part.len < 2) return 1;
    const digits = part[1..];
    const end = std.mem.findScalar(u8, digits, ',') orelse digits.len;
    return std.fmt.parseInt(u32, digits[0..end], 10) catch 1;
}

/// Bounded inline preview matching the engine's selection: changed rows
/// only, head and tail around one elision row, or "No changes".
fn bounded_preview_lines(
    buf: *[diff_mod.max_preview_lines]diff_mod.PreviewLine,
    elision_text: *[64]u8,
    rows: []const diff_mod.PreviewLine,
    additions: usize,
    deletions: usize,
) struct { lines: []diff_mod.PreviewLine, truncated: bool } {
    var changed: usize = 0;
    for (rows) |row| changed += @intFromBool(row.op == .addition or row.op == .deletion);
    if (changed == 0) {
        buf[0] = .{ .op = .notice, .text = "No changes" };
        return .{ .lines = buf[0..1], .truncated = false };
    }
    const max = diff_mod.max_preview_lines;
    const truncated = changed > max;
    const head = if (truncated) (max - 1 + 1) / 2 else changed;
    const tail = if (truncated) max - 1 - head else 0;
    var count: usize = 0;
    var ordinal: usize = 0;
    var retained_additions: usize = 0;
    var retained_deletions: usize = 0;
    for (rows) |row| {
        if (row.op != .addition and row.op != .deletion) continue;
        defer ordinal += 1;
        if (ordinal < head or ordinal >= changed - tail) {
            if (truncated and ordinal == changed - tail) {
                buf[count] = .{ .op = .elision, .text = "" };
                count += 1;
            }
            buf[count] = row;
            count += 1;
            retained_additions += @intFromBool(row.op == .addition);
            retained_deletions += @intFromBool(row.op == .deletion);
        }
    }
    if (truncated) {
        const omitted_additions = @max(additions, retained_additions) - retained_additions;
        const omitted_deletions = @max(deletions, retained_deletions) - retained_deletions;
        const text = if (omitted_additions > 0 and omitted_deletions > 0)
            std.fmt.bufPrint(elision_text, "⋯ +{d} -{d} omitted", .{ omitted_additions, omitted_deletions }) catch ""
        else if (omitted_additions > 0)
            std.fmt.bufPrint(elision_text, "⋯ +{d} omitted", .{omitted_additions}) catch ""
        else
            std.fmt.bufPrint(elision_text, "⋯ -{d} omitted", .{omitted_deletions}) catch "";
        for (buf[0..count]) |*line| if (line.op == .elision) {
            line.text = text;
        };
    }
    return .{ .lines = buf[0..count], .truncated = truncated };
}

const DiffRendering = struct { preview: []u8, full: []u8 };

/// Inline preview and Ctrl+O full view of a wire diff, both formatted by
/// the same diff engine as locally committed file changes.
fn render_wire_diff(alloc: Allocator, locale: i18n.Locale, block: Value) !DiffRendering {
    const path = string(field(block, "path")) orelse "";
    const patch = string(field(block, "patch")) orelse "";
    const rows = try unified_patch_lines(alloc, patch);
    defer alloc.free(rows);
    var additions: usize = 0;
    var deletions: usize = 0;
    for (rows) |row| switch (row.op) {
        .addition => additions += 1,
        .deletion => deletions += 1,
        else => {},
    };
    additions = unsigned(field(block, "additions")) orelse additions;
    deletions = unsigned(field(block, "deletions")) orelse deletions;
    const basename_start = if (std.mem.findScalarLast(u8, path, '/')) |slash| slash + 1 else 0;
    var buf: [diff_mod.max_preview_lines]diff_mod.PreviewLine = undefined;
    var elision_text: [64]u8 = undefined;
    const bounded = bounded_preview_lines(&buf, &elision_text, rows, additions, deletions);
    const styles = diff_styles(locale);
    const preview = try diff_mod.formatFileChangePreview(alloc, .{
        .path = if (path.len > 0) path else "?",
        .path_basename_start = if (basename_start < path.len) basename_start else 0,
        .lines = bounded.lines,
        .additions = additions,
        .deletions = deletions,
        .truncated = bounded.truncated,
    }, styles);
    errdefer alloc.free(preview);
    const full = try diff_mod.formatFileChangePreview(alloc, .{
        .path = if (path.len > 0) path else "?",
        .path_basename_start = if (basename_start < path.len) basename_start else 0,
        .lines = rows,
        .additions = additions,
        .deletions = deletions,
        .truncated = false,
    }, styles);
    return .{ .preview = preview, .full = full };
}

test "daemon transcript rebuild restores one launch header without prior output" {
    const alloc = std.testing.allocator;
    const TestApp = struct {
        alloc: Allocator,
        shell: transcript_runtime.TranscriptRuntime,
        render: State = .{},
        pacer: assistant_pacer.AssistantPacer = .{},
        metrics: types.Metrics = .{},
        locale: i18n.Locale = .en,
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "terminal", .{ .read = true });
    defer file.close(std.testing.io);
    var app: TestApp = .{ .alloc = alloc, .shell = transcript_runtime.TranscriptRuntime.init(file) };
    defer app.shell.deinit(alloc);
    defer app.render.deinit(alloc);
    defer app.pacer.deinit(alloc);
    try Runtime(TestApp).present_launch_header(&app);
    try app.shell.writeTranscriptClassified(alloc, &app.metrics, "prior output", true, .unknown_raw);
    try Runtime(TestApp).reset_projected_transcript(&app);
    try Runtime(TestApp).present_launch_header(&app);
    try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items.len);
    const header = app.shell.entries.items[0].raw_bytes;
    try std.testing.expectEqual(.welcome, header.class);
    try std.testing.expect(std.mem.find(u8, header.bytes, "Type a request below to get started.") != null);
    try std.testing.expect(std.mem.find(u8, header.bytes, "prior output") == null);
}

test "daemon session change drops prior session notices and projection identities" {
    const alloc = std.testing.allocator;
    const TestApp = struct { alloc: Allocator, render: State = .{} };
    var app: TestApp = .{ .alloc = alloc };
    defer app.render.deinit(alloc);
    app.render.launch_header_visible = true;
    try app.render.notices.append(alloc, .{
        .topic = try alloc.dupe(u8, "status"),
        .tone = .neutral,
        .body = try alloc.dupe(u8, "model=old-session"),
        .anchor = try alloc.dupe(u8, "old-block"),
    });
    try app.render.turns.put(alloc, try alloc.dupe(u8, "old-turn"), 1);
    Runtime(TestApp).change_session(&app);
    try std.testing.expectEqual(@as(usize, 0), app.render.notices.items.len);
    try std.testing.expectEqual(@as(u32, 0), app.render.turns.count());
    try std.testing.expect(app.render.rebuild_pending);
    try std.testing.expect(app.render.launch_header_visible);
}

fn detailTestShell() transcript_runtime.TranscriptRuntime {
    return .{ .stdout_file = std.Io.File.stdout() };
}

const DetailTestApp = struct {
    alloc: Allocator,
    render: State = .{},
    shell: transcript_runtime.TranscriptRuntime = detailTestShell(),
    locale: i18n.Locale = .en,
    snapshot_value: Value = .null,
    detail_requests: usize = 0,
    requested_child: bool = false,
    background_requests: usize = 0,
    background_unsubscribes: usize = 0,

    pub fn session_id(_: *@This()) ?[]const u8 {
        return "parent-session";
    }

    pub fn snapshot(self: *@This()) ?Value {
        return if (self.snapshot_value == .null) null else self.snapshot_value;
    }

    pub fn request_block_detail_for_session(self: *@This(), _: []const u8, _: []const u8) !void {
        self.detail_requests += 1;
    }

    pub fn request_child_snapshot(self: *@This(), session: []const u8) !void {
        try std.testing.expectEqualStrings("child-session", session);
        self.requested_child = true;
    }

    pub fn request_background_snapshot(self: *@This(), _: []const u8) !void {
        self.background_requests += 1;
    }

    pub fn send(self: *@This(), method: []const u8, _: anytype) !u64 {
        if (!std.mem.eql(u8, method, "_reirin/session/background_unsubscribe")) return error.UnexpectedDetailRequest;
        self.background_unsubscribes += 1;
        return 0;
    }

    fn deinit(self: *@This()) void {
        self.shell.deinit(self.alloc);
        self.render.deinit(self.alloc);
    }
};

test "daemon background snapshot buffers newer live blocks and never changes foreground history" {
    const alloc = std.testing.allocator;
    var app: DetailTestApp = .{ .alloc = alloc };
    defer app.deinit();
    const R = Runtime(DetailTestApp);
    var parent = try std.json.parseFromSlice(Value, alloc,
        \\{"blocks":[],"background":[{"turn_id":"t7","title":"background seven","state":"running"}]}
    , .{});
    defer parent.deinit();
    app.snapshot_value = parent.value;
    try std.testing.expect(try app.shell.setTranscriptPresentationDepth(alloc, .full));
    try R.refresh_background_rows(&app);
    app.render.detail_target = .{ .background = try alloc.dupe(u8, "t7") };
    app.render.detail_inflight = true;
    var queued = try std.json.parseFromSlice(Value, alloc,
        \\{"session_id":"parent-session","seq":11,"type":"block_added","turn_id":"t7","background":true,"block":{"block_id":"answer","kind":"assistant","turn_id":"t7","created_at_ms":2,"text":"queued","streaming":true}}
    , .{});
    defer queued.deinit();
    try R.apply_background_event(&app, queued.value);
    try std.testing.expectEqual(@as(usize, 1), app.render.background_events.items.len);
    var snapshot = try std.json.parseFromSlice(Value, alloc,
        \\{"turn_id":"t7","seq":10,"blocks":[{"block_id":"user","kind":"user","turn_id":"t7","created_at_ms":1,"text":"background request","images":[],"skills":[],"steering":false,"queued":null}]}
    , .{});
    defer snapshot.deinit();
    try R.apply_background_snapshot(&app, "t7", snapshot.value);
    try std.testing.expectEqual(@as(?u64, 11), app.render.background_store.?.seq());
    try std.testing.expectEqual(@as(usize, 0), app.render.background_events.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.shell.entries.items.len);
    try std.testing.expect(app.shell.fullTranscriptAgentView() != null);
    var delta = try std.json.parseFromSlice(Value, alloc,
        \\{"session_id":"parent-session","seq":14,"type":"block_text_delta","turn_id":"t7","background":true,"block_id":"answer","field":"text","delta":" live"}
    , .{});
    defer delta.deinit();
    try R.apply_background_event(&app, delta.value);
    const blocks = array(field(app.render.background_store.?.snapshot.?, "blocks"));
    try std.testing.expectEqualStrings("queued live", string(field(blocks[1], "text")).?);
    try std.testing.expectEqual(@as(usize, 0), app.shell.entries.items.len);
    app.shell.full_transcript_selected_background_turn = null;
    try std.testing.expect(R.close_detail(&app));
    try std.testing.expectEqual(@as(usize, 1), app.background_unsubscribes);
    try std.testing.expect(app.render.background_store == null);
    try std.testing.expect(app.shell.fullTranscriptActive());
    try std.testing.expectEqual(app.render.detail_turns.get("t7"), app.shell.full_transcript_selected_background_turn);
}

test "daemon background detail stops buffering past its budget and refetches the snapshot" {
    const alloc = std.testing.allocator;
    var app: DetailTestApp = .{ .alloc = alloc };
    defer app.deinit();
    const R = Runtime(DetailTestApp);
    var parent = try std.json.parseFromSlice(Value, alloc,
        \\{"blocks":[],"background":[{"turn_id":"t7","title":"background seven","state":"running"}]}
    , .{});
    defer parent.deinit();
    app.snapshot_value = parent.value;
    try std.testing.expect(try app.shell.setTranscriptPresentationDepth(alloc, .full));
    try R.refresh_background_rows(&app);
    app.render.detail_target = .{ .background = try alloc.dupe(u8, "t7") };
    app.render.detail_inflight = true;
    var delta = try std.json.parseFromSlice(Value, alloc,
        \\{"session_id":"parent-session","seq":11,"type":"block_text_delta","turn_id":"t7","background":true,"block_id":"answer","field":"text","delta":"x"}
    , .{});
    defer delta.deinit();
    for (0..blob_fetch.max_buffered_events + 64) |_| try R.apply_background_event(&app, delta.value);
    try std.testing.expect(app.render.background_budget.exhausted);
    try std.testing.expectEqual(@as(usize, 0), app.render.background_events.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.render.background_event_arena.queryCapacity());
    var snapshot = try std.json.parseFromSlice(Value, alloc,
        \\{"turn_id":"t7","seq":10,"blocks":[]}
    , .{});
    defer snapshot.deinit();
    try R.apply_background_snapshot(&app, "t7", snapshot.value);
    // The stale snapshot is replaced by a fresh one with a reset budget.
    try std.testing.expectEqual(@as(usize, 1), app.background_requests);
    try std.testing.expect(app.render.detail_inflight);
    try std.testing.expect(!app.render.background_budget.exhausted);
}

test "daemon lazy tool hydration keeps Ctrl O open with its scroll and bookmark" {
    const alloc = std.testing.allocator;
    var app: DetailTestApp = .{ .alloc = alloc };
    defer app.deinit();
    app.shell.layout.cols = 80;
    app.shell.layout.rows = 24;
    const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "read-saved" };
    _ = try app.shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .presentation_group_id = .{ .turn_id = 1, .anchor_step_id = 4 },
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    _ = try app.shell.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Read saved.txt" },
        .result = "bounded preview",
    } });
    const entry_id = app.shell.toolActivityRecord(id).?.entry_id;
    try app.render.blocks.put(alloc, try alloc.dupe(u8, "saved-block"), .{ .kind = .tool, .entry_id = entry_id, .projected = true, .tool_phase = .settled });
    try std.testing.expect(try app.shell.setTranscriptPresentationDepth(alloc, .full));
    app.shell.full_transcript.bookmark_entry_id = entry_id;
    app.shell.full_transcript.bookmark_pending = true;
    app.shell.full_transcript.scroll_rows = 7;
    app.shell.full_transcript_page_anchor = .{ .entry_index = 0 };
    const viewport = app.shell.snapshotFullTranscriptViewport();
    const entry_count = app.shell.entries.items.len;
    const next_entry_id = app.shell.next_entry_id;
    const original = app.shell.toolDetailForEntry(entry_id).?.*;
    var result = try std.json.parseFromSlice(Value, alloc,
        \\{"output":"model presentation","raw_input":"{\"path\":\"saved.txt\"}","raw_result":"SAVED_FULL_RESULT_END"}
    , .{});
    defer result.deinit();
    try Runtime(DetailTestApp).apply_block_detail(&app, "parent-session", "saved-block", result.value);
    try std.testing.expect(app.shell.fullTranscriptActive());
    try std.testing.expectEqualDeep(viewport, app.shell.snapshotFullTranscriptViewport());
    try std.testing.expectEqual(entry_count, app.shell.entries.items.len);
    try std.testing.expectEqual(next_entry_id, app.shell.next_entry_id);
    try std.testing.expect(!app.render.rebuild_pending);
    const hydrated = app.shell.toolDetailForEntry(entry_id).?;
    try std.testing.expectEqualStrings("{\"path\":\"saved.txt\"}", hydrated.arguments_json.?);
    try std.testing.expectEqualStrings("SAVED_FULL_RESULT_END", hydrated.result.?);
    try std.testing.expectEqual(original.outcome, hydrated.outcome);
    try std.testing.expectEqual(original.created_at_ms, hydrated.created_at_ms);
    try std.testing.expectEqual(original.settled_at_ms, hydrated.settled_at_ms);
    try std.testing.expectEqual(original.presentation_group_id, hydrated.presentation_group_id);
    try std.testing.expectEqual(@as(u64, 1), hydrated.lifecycle_id.?.turn_id);
    try std.testing.expectEqualStrings("read-saved", hydrated.lifecycle_id.?.call_id);
    var projection = try app.shell.buildFullTranscriptProjection(alloc, null);
    defer projection.deinit(alloc);
    const visible = try full_transcript_screen.renderProjectionViewportSourceInterruptible(alloc, &projection, null, 80, 64, 0, null);
    defer alloc.free(visible);
    try std.testing.expect(std.mem.find(u8, visible, "SAVED_FULL_RESULT_END") != null);
    try std.testing.expect(std.mem.find(u8, visible, "bounded preview") == null);
    try std.testing.expect(!try app.shell.hydrateToolDetail(alloc, next_entry_id + 100, "{}", "unknown"));
    try std.testing.expectEqual(entry_count, app.shell.entries.items.len);
    try std.testing.expectEqual(next_entry_id, app.shell.next_entry_id);
}

test "daemon tool detail owns every materialized field and rejects unresolved blobs" {
    const alloc = std.testing.allocator;
    var detail: ToolDetail = undefined;
    {
        var parsed = try std.json.parseFromSlice(Value, alloc,
            \\{"output":"presented","raw_input":"{\"path\":\"child.txt\"}","raw_result":"original"}
        , .{ .allocate = .alloc_always });
        defer parsed.deinit();
        detail = try ToolDetail.from_wire(alloc, parsed.value);
    }
    defer detail.deinit(alloc);
    try std.testing.expectEqualStrings("presented", detail.output.?);
    try std.testing.expectEqualStrings("{\"path\":\"child.txt\"}", detail.raw_input.?);
    try std.testing.expectEqualStrings("original", detail.raw_result.?);
    var unresolved = try std.json.parseFromSlice(Value, alloc,
        \\{"raw_input_blob":{"blob_id":"lazy","size":8,"mime_type":"application/json"}}
    , .{});
    defer unresolved.deinit();
    try std.testing.expectError(error.DetailBlobNotMaterialized, ToolDetail.from_wire(alloc, unresolved.value));
}

test "daemon detail requests are lazy deduplicated and scoped by session and block" {
    const alloc = std.testing.allocator;
    var app: DetailTestApp = .{ .alloc = alloc };
    defer app.deinit();
    const R = Runtime(DetailTestApp);
    var pending = try std.json.parseFromSlice(Value, alloc,
        \\[{"block_id":"same-block","kind":"tool","status":"in_progress"}]
    , .{});
    defer pending.deinit();
    try std.testing.expectEqual(@as(usize, 0), app.detail_requests);
    try R.request_details(&app, "parent-session", pending.value.array.items);
    try R.request_details(&app, "parent-session", pending.value.array.items);
    try R.request_details(&app, "child-session", pending.value.array.items);
    try std.testing.expectEqual(@as(usize, 2), app.detail_requests);
    try std.testing.expectEqual(@as(u32, 2), app.render.details.count());
    const cached = app.render.details.getPtr(.{ .session_id = "parent-session", .block_id = "same-block" }).?;
    cached.inflight = false;
    var input_only = try std.json.parseFromSlice(Value, alloc,
        \\{"raw_input":"{\"path\":\"pending.txt\"}"}
    , .{});
    defer input_only.deinit();
    cached.* = try ToolDetail.from_wire(alloc, input_only.value);
    try std.testing.expectEqualStrings("{\"path\":\"pending.txt\"}", cached.raw_input.?);
    try R.request_details(&app, "parent-session", pending.value.array.items);
    try std.testing.expectEqual(@as(usize, 2), app.detail_requests);
    var terminal = try std.json.parseFromSlice(Value, alloc,
        \\[{"block_id":"same-block","kind":"tool","status":"completed"}]
    , .{});
    defer terminal.deinit();
    try R.request_details(&app, "parent-session", terminal.value.array.items);
    try R.request_details(&app, "parent-session", terminal.value.array.items);
    try std.testing.expectEqual(@as(usize, 3), app.detail_requests);
}

test "daemon genuinely turnless tool details never synthesize a lifecycle" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"legacy-tool","kind":"tool","tool_call_id":"legacy-read","name":"read_file","status":"completed","title":"Read legacy.txt","output":"legacy full result"}]}
    );
    try R.sync(&app);
    try std.testing.expectEqual(@as(usize, 1), app.shell.tool_details.items.len);
    const root = app.shell.tool_details.items[0];
    try std.testing.expect(root.lifecycle_id == null);
    try std.testing.expect(root.arguments_json == null);
    try std.testing.expectEqualStrings("legacy full result", root.result.?);
    try std.testing.expectEqual(@as(usize, 0), app.shell.activeToolActivityCount());
    try std.testing.expectEqual(@as(u32, 0), app.render.turns.count());
    const view = try R.build_agent_view(&app, array(field(app.snapshot().?, "blocks")), null, .{ .title = "legacy", .running = false, .state = .completed });
    defer view.destroy();
    try std.testing.expectEqual(@as(usize, 1), view.runtime.tool_details.items.len);
    try std.testing.expect(view.runtime.tool_details.items[0].lifecycle_id == null);
    try std.testing.expectEqualStrings("legacy full result", view.runtime.tool_details.items[0].result.?);
    try std.testing.expectEqual(@as(usize, 0), view.runtime.activeToolActivityCount());
    try std.testing.expectEqual(@as(u32, 0), app.render.turns.count());
}

test "daemon child tool detail projects full raw arguments and original result without parent collisions" {
    const alloc = std.testing.allocator;
    var app: DetailTestApp = .{ .alloc = alloc };
    defer app.deinit();
    const R = Runtime(DetailTestApp);
    var blocks = try std.json.parseFromSlice(Value, alloc,
        \\[{"block_id":"same-block","kind":"tool","turn_id":"child-turn","tool_call_id":"read-child","name":"read_file","title":"Read child.txt","tool_kind":"read","status":"completed","args_summary":"child.txt","output":"preview","output_truncated":true}]
    , .{});
    defer blocks.deinit();
    var wire = try std.json.parseFromSlice(Value, alloc,
        \\{"output":"model presentation","raw_input":"{\"path\":\"child.txt\"}","raw_result":"full child result"}
    , .{});
    defer wire.deinit();
    const parent = try R.ensure_detail(&app, "parent-session", "same-block");
    parent.* = .{ .raw_input = try alloc.dupe(u8, "{}"), .raw_result = try alloc.dupe(u8, "parent result"), .loaded = true };
    const child = try R.ensure_detail(&app, "child-session", "same-block");
    child.* = try ToolDetail.from_wire(alloc, wire.value);
    app.render.detail_target = .{ .child = try alloc.dupe(u8, "child-session") };
    const view = try R.build_agent_view(&app, blocks.value.array.items, null, .{ .title = "child", .running = false, .state = .completed });
    defer view.destroy();
    try std.testing.expectEqual(@as(usize, 1), view.runtime.tool_details.items.len);
    const projected = view.runtime.tool_details.items[0];
    try std.testing.expectEqualStrings("{\"path\":\"child.txt\"}", projected.arguments_json.?);
    try std.testing.expectEqualStrings("full child result", projected.result.?);
    const parent_out = (try R.full_output(&app, alloc, blocks.value.array.items[0])).?;
    defer parent_out.deinit(alloc);
    try std.testing.expectEqualStrings("parent result", parent_out.bytes);
}

test "daemon child rows are selectable and Enter resolves child identity rather than tool call identity" {
    const alloc = std.testing.allocator;
    var app: DetailTestApp = .{ .alloc = alloc };
    defer app.deinit();
    const R = Runtime(DetailTestApp);
    var snapshot = try std.json.parseFromSlice(Value, alloc,
        \\{"children":[{"child_id":"child-id","session_id":"child-session","name":"reviewer"}],"blocks":[{"block_id":"call-block","kind":"tool","tool_call_id":"message-call","name":"subagent","child_session_id":"child-session"},{"block_id":"receipt-block","kind":"tool","tool_call_id":"receipt-call","name":"subagent","output":"{\"child_id\":\"child-id\",\"work_id\":\"work-id\"}"},{"block_id":"named-block","kind":"tool","tool_call_id":"named-call","name":"subagent"}]}
    , .{});
    defer snapshot.deinit();
    app.snapshot_value = snapshot.value;
    try R.remember_children(&app, snapshot.value);
    var child_block = try std.json.parseFromSlice(Value, alloc,
        \\{"block_id":"child-row","kind":"subagent","turn_id":"parent-turn","child_id":"child-id","session_id":"child-session","name":"reviewer","title":"Review the diff","state":"running"}
    , .{});
    defer child_block.deinit();
    var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &app.shell, 0, 1);
    defer projection.deinit();
    var cursor: R.DetailCursor = .{ .app = &app, .projection = &projection, .session_id = "parent-session" };
    defer cursor.deinit();
    try cursor.project(child_block.value);
    try std.testing.expect(try projection.runtime.setTranscriptPresentationDepth(alloc, .full));
    try std.testing.expect(projection.runtime.selectFullTranscriptTask(.down));
    const selected = projection.runtime.selectedFullTranscriptSubagent().?;
    try std.testing.expectEqualStrings("child-id", selected.call_id);
    try R.open_child_detail(&app, selected.call_id, try ChildCall.init(alloc, .en, &projection.runtime, selected));
    try std.testing.expectEqualStrings("reviewer", app.render.child_call.?.name);
    try std.testing.expect(app.requested_child);
    app.requested_child = false;
    try R.open_child_detail(&app, "message-call", null);
    try std.testing.expect(app.render.child_call == null);
    try std.testing.expect(app.requested_child);
    try std.testing.expectEqualStrings("child-session", app.render.detail_target.child);
    try std.testing.expectEqualStrings("child-id", (try R.child_id_for_call(&app, "receipt-call")).?);
    const named = try R.ensure_detail(&app, "parent-session", "named-block");
    named.* = .{ .raw_input = try alloc.dupe(u8, "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\"}}"), .loaded = true };
    try std.testing.expectEqualStrings("child-id", (try R.child_id_for_call(&app, "named-call")).?);
    try R.apply_child_snapshot(&app, "stale-child-session", .null);
    try std.testing.expect(app.render.detail_inflight);
    try std.testing.expect(R.close_detail(&app));
    try std.testing.expect(app.render.detail_target == .none);
    try std.testing.expect(!app.render.detail_inflight);
}

/// Snapshots model the client store after applying an event. The transcript
/// and pacer are real; no daemon connection or product App is constructed.
const ProjectionTestApp = struct {
    alloc: Allocator = std.testing.allocator,
    shell: transcript_runtime.TranscriptRuntime,
    render: State = .{},
    pacer: assistant_pacer.AssistantPacer = .{},
    metrics: types.Metrics = .{},
    locale: i18n.Locale = .en,
    stream: types.StreamState = .{},
    background_requests: usize = 0,
    parsed: ?std.json.Parsed(Value) = null,
    terminal: std.Io.File,
    tmp: std.testing.TmpDir,

    fn init() !ProjectionTestApp {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const terminal = try tmp.dir.createFile(std.testing.io, "projection-terminal", .{ .read = true });
        var shell = transcript_runtime.TranscriptRuntime.init(terminal);
        shell.layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        };
        return .{ .shell = shell, .terminal = terminal, .tmp = tmp };
    }

    fn deinit(self: *ProjectionTestApp) void {
        self.pacer.deinit(self.alloc);
        self.render.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        if (self.parsed) |*parsed| parsed.deinit();
        self.terminal.close(std.testing.io);
        self.tmp.cleanup();
    }

    fn snapshot(self: *const ProjectionTestApp) ?Value {
        return if (self.parsed) |parsed| parsed.value else null;
    }

    fn session_id(_: *const ProjectionTestApp) ?[]const u8 {
        return "projection-session";
    }

    fn set_snapshot(self: *ProjectionTestApp, json: []const u8) !void {
        const parsed = try std.json.parseFromSlice(Value, self.alloc, json, .{ .allocate = .alloc_always });
        if (self.parsed) |*previous| previous.deinit();
        self.parsed = parsed;
    }

    // The generic event handler instantiates its child-event branch too.
    // Unexpected network work must fail rather than hide behind a no-op.
    fn request_child_snapshot(_: *ProjectionTestApp, _: []const u8) !void {
        return error.UnexpectedChildSnapshotRequest;
    }

    fn request_block_detail_for_session(_: *ProjectionTestApp, _: []const u8, _: []const u8) !void {
        return error.UnexpectedBlockDetailRequest;
    }

    fn request_background_snapshot(self: *ProjectionTestApp, _: []const u8) !void {
        self.background_requests += 1;
    }

    fn send(_: *ProjectionTestApp, method: []const u8, _: anytype) !u64 {
        if (!std.mem.eql(u8, method, "_reirin/session/background_unsubscribe")) return error.UnexpectedProjectionHostRequest;
        return 0;
    }

    fn event(self: *ProjectionTestApp, json: []const u8) !void {
        const parsed = try std.json.parseFromSlice(Value, self.alloc, json, .{});
        defer parsed.deinit();
        try Runtime(ProjectionTestApp).on_session_event(self, parsed.value);
        try Runtime(ProjectionTestApp).sync(self);
    }

    fn drain(self: *ProjectionTestApp) !void {
        try self.pacer.tick(self.alloc, 0, Runtime(ProjectionTestApp).pacer_callbacks(self));
        // The answer tail's frame commits before held blocks release.
        self.render.assistant_bytes_unpainted = false;
        try Runtime(ProjectionTestApp).resume_terminal_blocks(self);
    }

    fn expect_users(self: *const ProjectionTestApp, ids: []const []const u8, texts: []const []const u8) !void {
        try std.testing.expectEqual(ids.len, self.render.order.items.len);
        try std.testing.expectEqual(ids.len, self.shell.entries.items.len);
        try std.testing.expectEqual(@as(u32, @intCast(ids.len)), self.render.blocks.count());
        for (ids, texts, self.render.order.items, self.shell.entries.items) |id, text, actual_id, entry| {
            try std.testing.expectEqualStrings(id, actual_id);
            try std.testing.expect(entry == .user_turn);
            try std.testing.expectEqualStrings(text, entry.user_turn.turn.text);
            try std.testing.expectEqual(@as(?u32, entry.id()), self.render.blocks.get(id).?.entry_id);
        }
    }
};

test "daemon recording notice localizes capture disclosure and keeps silent notices full only" {
    inline for (.{ i18n.Locale.en, .zh, .ja }) |locale| {
        var app = try ProjectionTestApp.init();
        defer app.deinit();
        app.locale = locale;
        const path = "/capture/terminal.cast";
        try Runtime(ProjectionTestApp).recording_notice(&app, path, false);
        try std.testing.expectEqual(@as(usize, 1), app.render.notices.items.len);
        try std.testing.expect(!app.render.notices.items[0].inline_visible);
        try std.testing.expectEqual(@as(usize, 0), app.shell.entries.items.len);
        try std.testing.expectEqual(@as(usize, 1), app.shell.full_detail_records.items.len);
        const hidden = app.shell.full_detail_records.items[0].notice;
        try std.testing.expectEqual(types.NoticeVisibility.full_only, hidden.visibility);
        var expected = std.Io.Writer.Allocating.init(app.alloc);
        defer expected.deinit();
        try runtime_messages.Messages.format(&expected.writer, locale, .recording_notice, .{path});
        try std.testing.expectEqualStrings(expected.written(), hidden.body.literal);
        try std.testing.expect(std.mem.find(u8, hidden.body.literal, path) != null);
        try Runtime(ProjectionTestApp).recording_notice(&app, path, true);
        try std.testing.expectEqual(types.NoticeVisibility.compact_and_full, app.shell.entries.items[0].semantic_notice.visibility);
    }
}

test "daemon projection user cards preserve exact live tokens sparse image ids and borrowed correction" {
    const card_renderer = @import("assistant/user_message_card.zig");
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"u","kind":"user","created_at_ms":17,"text":"raw $review then $review [Image #2]","images":[{"blob_id":"image","mime_type":"image/png","size":1,"name":"/tmp/not-a-local-link.png","image_id":2}],"skills":["review"],"skill_tokens":[{"start":17,"end":24,"name":"review","path":"/skills/exact/SKILL.md","display_source":"workspace_codex","owns_trailing_separator":true}],"correction":{"original":"raw $review teh $review [Image #2]","edits":[{"from":"teh","to":"then"}]}}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    const entry = app.shell.entries.items[0].user_turn;
    try std.testing.expectEqual(@as(usize, 2), entry.turn.images[0].id);
    try std.testing.expectEqualStrings("", entry.turn.images[0].path);
    try std.testing.expectEqual(@as(usize, 1), entry.skill_tokens.len);
    try std.testing.expectEqual(@as(usize, 17), entry.skill_tokens[0].raw_start);
    try std.testing.expectEqualStrings("/skills/exact/SKILL.md", entry.skill_tokens[0].path);
    const card = try card_renderer.buildCorrectedUserPromptCardInterruptible(app.alloc, entry.turn, 120, entry.skill_tokens, .marker, null, .en);
    defer app.alloc.free(card);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, card, "$review"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, card, "[Image 2]"));
    try std.testing.expect(std.mem.find(u8, card, "file://") == null);
    var projection = try resume_projection.ResumeProjection.initEmpty(app.alloc, &app.shell, 0, 1);
    defer projection.deinit();
    var cursor: Runtime(ProjectionTestApp).DetailCursor = .{ .app = &app, .projection = &projection, .session_id = "session" };
    defer cursor.deinit();
    try cursor.project(array(field(app.snapshot().?, "blocks"))[0]);
    const detail = projection.runtime.entries.items[0].user_turn;
    try std.testing.expectEqual(@as(i64, 17), detail.created_at_ms);
    try std.testing.expectEqual(@as(usize, 2), detail.turn.images[0].id);
    try std.testing.expectEqualStrings("/skills/exact/SKILL.md", detail.skill_tokens[0].path);
    try app.set_snapshot("{\"blocks\":[]}");
    try std.testing.expectEqualStrings("raw $review teh $review [Image #2]", entry.turn.correction.?.original);
    try std.testing.expectEqualStrings("teh", entry.turn.correction.?.edits[0].from);
    try std.testing.expectEqualStrings("then", detail.turn.correction.?.edits[0].to);
}

test "daemon question resolution commits answers and cancellation once across replay and detail" {
    inline for (.{ i18n.Locale.en, .zh, .ja }) |locale| {
        var app = try ProjectionTestApp.init();
        defer app.deinit();
        app.locale = locale;
        app.shell.layout.cols = 60;
        try app.set_snapshot(
            \\{"blocks":[{"block_id":"answer","kind":"question_resolution","turn_id":"root-7","questions":[{"prompt":"Choose one","answers":["Yes"]},{"prompt":"Choose several","answers":["Alpha","Beta"]},{"prompt":"Explain","other_text":"plain other text"},{"prompt":"Choose and explain","answers":["Alpha","Beta"],"other_text":"custom answer"}],"cancelled":false},{"block_id":"cancel","kind":"question_resolution","turn_id":"root-7","questions":[{"prompt":"Never render cancelled prompt"}],"cancelled":true}]}
        );
        const R = Runtime(ProjectionTestApp);
        try R.sync(&app);
        try std.testing.expectEqual(@as(usize, 2), app.shell.entries.items.len);
        const answers = [_]types.QuestionAnswer{
            .{ .question = "Choose one", .answer = "Yes" },
            .{ .question = "Choose several", .answer = "Alpha, Beta" },
            .{ .question = "Explain", .answer = "plain other text" },
            .{ .question = "Choose and explain", .answer = "Alpha, Beta, custom answer" },
        };
        const answered = try question_ui.composeResolvedQuestionAnswers(app.alloc, &answers, 60);
        defer app.alloc.free(answered);
        const empty_prompt: question_prompt.QuestionPrompt = .{};
        const cancelled = try question_ui.composeQuestionResolutionsText(app.alloc, &empty_prompt, true, 60);
        defer cancelled.deinit(app.alloc);
        const cancelled_text = try cancelled.render(app.alloc, locale);
        defer app.alloc.free(cancelled_text);
        try std.testing.expectEqualStrings(answered, app.shell.entries.items[0].raw_bytes.bytes);
        try std.testing.expectEqualStrings(cancelled_text, app.shell.entries.items[1].raw_bytes.bytes);
        try std.testing.expect(std.mem.find(u8, cancelled_text, ui_render.red_style) != null);
        const next_id = app.shell.next_entry_id;
        for (0..3) |_| {
            try app.event(
                \\{"type":"block_added","after":"answer","block":{"block_id":"cancel","kind":"question_resolution","turn_id":"root-7","questions":[{"prompt":"Never render cancelled prompt"}],"cancelled":true}}
            );
            try R.sync(&app);
            try std.testing.expectEqual(@as(usize, 2), app.shell.entries.items.len);
            try std.testing.expectEqual(next_id, app.shell.next_entry_id);
        }
        var projection = try resume_projection.ResumeProjection.initEmpty(app.alloc, &app.shell, 0, 1);
        defer projection.deinit();
        var cursor: R.DetailCursor = .{ .app = &app, .projection = &projection, .session_id = "projection-session" };
        defer cursor.deinit();
        for (array(field(app.snapshot().?, "blocks"))) |block| try cursor.project(block);
        try std.testing.expectEqual(@as(usize, 2), projection.runtime.entries.items.len);
        for (app.shell.entries.items, projection.runtime.entries.items) |live, detail| {
            try std.testing.expectEqual(.question_resolution, live.raw_bytes.class);
            try std.testing.expectEqual(.question_resolution, detail.raw_bytes.class);
            try std.testing.expectEqualStrings(live.raw_bytes.bytes, detail.raw_bytes.bytes);
        }
    }
}

test "daemon question resolution background answers remain detail only after completion and rebuild" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    for ([_][]const u8{ "running", "completed" }) |state| {
        const snapshot = try std.fmt.allocPrint(app.alloc,
            \\{{"background":[{{"turn_id":"background-root","state":"{s}"}}],"blocks":[{{"block_id":"foreground-answer","kind":"question_resolution","turn_id":"foreground-root","questions":[{{"prompt":"Foreground question","answers":["Foreground answer"]}}],"cancelled":false}},{{"block_id":"background-answer","kind":"question_resolution","turn_id":"background-root","questions":[{{"prompt":"Background question","answers":["Background answer"]}}],"cancelled":false}},{{"block_id":"background-cancel","kind":"question_resolution","turn_id":"background-root","questions":[],"cancelled":true}}]}}
        , .{state});
        defer app.alloc.free(snapshot);
        try app.set_snapshot(snapshot);
        app.render.rebuild_pending = true;
        try R.sync(&app);
        try R.sync(&app);
        try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items.len);
        try std.testing.expect(std.mem.find(u8, app.shell.entries.items[0].raw_bytes.bytes, "Foreground question") != null);
        // Background blocks are skipped before foreground state is created.
        try std.testing.expect(app.render.blocks.get("background-answer") == null);
        try std.testing.expect(app.render.blocks.get("background-cancel") == null);
        var projection = try resume_projection.ResumeProjection.initEmpty(app.alloc, &app.shell, 0, 1);
        defer projection.deinit();
        var cursor: R.DetailCursor = .{ .app = &app, .projection = &projection, .session_id = "projection-session" };
        defer cursor.deinit();
        for (array(field(app.snapshot().?, "blocks"))) |block| {
            if (eql(string(field(block, "turn_id")), "background-root")) try cursor.project(block);
        }
        try std.testing.expectEqual(@as(usize, 2), projection.runtime.entries.items.len);
        try std.testing.expect(std.mem.find(u8, projection.runtime.entries.items[0].raw_bytes.bytes, "Background question") != null);
        try std.testing.expect(std.mem.find(u8, projection.runtime.entries.items[0].raw_bytes.bytes, "Background answer") != null);
        try std.testing.expect(std.mem.find(u8, projection.runtime.entries.items[1].raw_bytes.bytes, "Cancelled") != null);
    }
}

test "daemon question resolution fingerprint rebuilds changed labels other text prompts and cancellation" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const cases = [_]struct { wire: []const u8, question: []const u8, answer: []const u8 }{
        .{ .wire = "{\"prompt\":\"Question one\",\"answers\":[\"Alpha\"]}", .question = "Question one", .answer = "Alpha" },
        .{ .wire = "{\"prompt\":\"Question one\",\"answers\":[\"Beta\"]}", .question = "Question one", .answer = "Beta" },
        .{ .wire = "{\"prompt\":\"Question two\",\"answers\":[\"Beta\"]}", .question = "Question two", .answer = "Beta" },
        .{ .wire = "{\"prompt\":\"Question two\",\"other_text\":\"other\"}", .question = "Question two", .answer = "other" },
        .{ .wire = "{\"prompt\":\"Question two\",\"answers\":[\"Beta\"],\"other_text\":\"other\"}", .question = "Question two", .answer = "Beta, other" },
        .{ .wire = "{\"prompt\":\"Question two\",\"answers\":[\"Beta\"],\"other_text\":\"updated\"}", .question = "Question two", .answer = "Beta, updated" },
    };
    for (cases) |case| {
        const snapshot = try std.fmt.allocPrint(app.alloc, "{{\"blocks\":[{{\"block_id\":\"resolution\",\"kind\":\"question_resolution\",\"questions\":[{s}],\"cancelled\":false}}]}}", .{case.wire});
        defer app.alloc.free(snapshot);
        try app.set_snapshot(snapshot);
        try Runtime(ProjectionTestApp).sync(&app);
        try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items.len);
        const expected = try question_ui.composeResolvedQuestionAnswers(app.alloc, &.{.{ .question = case.question, .answer = case.answer }}, app.shell.layout.cols);
        defer app.alloc.free(expected);
        try std.testing.expectEqualStrings(expected, app.shell.entries.items[0].raw_bytes.bytes);
    }
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"resolution","kind":"question_resolution","questions":[{"prompt":"Question two","other_text":"other"}],"cancelled":true}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items.len);
    try std.testing.expect(std.mem.find(u8, app.shell.entries.items[0].raw_bytes.bytes, "Cancelled") != null);
    try std.testing.expect(std.mem.find(u8, app.shell.entries.items[0].raw_bytes.bytes, "Question two") == null);
}

test "daemon projection user metadata changes repaint and absent tokens stay plain with legacy image fallback" {
    const card_renderer = @import("assistant/user_message_card.zig");
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"u","kind":"user","text":"$review $review [Image #1]","images":[{"blob_id":"image","mime_type":"image/png","size":1}],"skills":["review"],"skill_tokens":[{"start":8,"end":15,"name":"review","path":"/skills/exact/SKILL.md"}]}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items[0].user_turn.skill_tokens.len);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"u","kind":"user","text":"$review $review [Image #1]","images":[{"blob_id":"image","mime_type":"image/png","size":1}],"skills":["review"]}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    const entry = app.shell.entries.items[0].user_turn;
    try std.testing.expectEqual(@as(usize, 0), entry.skill_tokens.len);
    try std.testing.expectEqual(@as(usize, 1), entry.turn.images[0].id);
    const card = try card_renderer.buildCorrectedUserPromptCardInterruptible(app.alloc, entry.turn, 120, entry.skill_tokens, .full, null, .en);
    defer app.alloc.free(card);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, card, "$review"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, card, "[Image 1]"));
    try std.testing.expect(std.mem.find(u8, card, "file://") == null);
}

test "daemon projection snapshot and replayed event sync write each block once" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"u","kind":"user","text":"question"},{"block_id":"a","kind":"assistant","text":"answer","streaming":false}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    try app.drain();
    try std.testing.expectEqual(@as(usize, 2), app.shell.entries.items.len);
    const user_id = app.shell.entries.items[0].id();
    const assistant_id = app.shell.entries.items[1].id();
    const next_id = app.shell.next_entry_id;
    const text = try app.alloc.dupe(u8, app.shell.entries.items[1].assistant_turn.segments.text.items);
    defer app.alloc.free(text);
    for (0..3) |_| {
        try app.event(
            \\{"type":"block_added","after":"u","block":{"block_id":"a","kind":"assistant","text":"answer","streaming":false}}
        );
        try app.drain();
        try std.testing.expectEqual(@as(usize, 2), app.shell.entries.items.len);
        try std.testing.expectEqual(next_id, app.shell.next_entry_id);
        try std.testing.expectEqual(user_id, app.shell.entries.items[0].id());
        try std.testing.expectEqual(assistant_id, app.shell.entries.items[1].id());
        try std.testing.expectEqualStrings(text, app.shell.entries.items[1].assistant_turn.segments.text.items);
        try std.testing.expect(!app.pacer.hasPending());
    }
}

test "daemon host rebuild keeps Ctrl O open and remaps its bookmark by block identity" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"first","kind":"user","text":"first"},{"block_id":"bookmarked","kind":"user","text":"keep this row"}]}
    );
    try R.sync(&app);
    const old_id = app.render.blocks.get("bookmarked").?.entry_id.?;
    try std.testing.expect(try app.shell.setTranscriptPresentationDepth(app.alloc, .full));
    app.shell.full_transcript.anchor_entry_id = old_id;
    app.shell.full_transcript.bookmark_entry_id = old_id;
    app.shell.full_transcript.bookmark_pending = true;
    app.shell.full_transcript.scroll_rows = 11;
    app.shell.full_transcript_page_anchor = .{ .entry_index = 1 };
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"inserted","kind":"user","text":"inserted"},{"block_id":"first","kind":"user","text":"updated first"},{"block_id":"bookmarked","kind":"user","text":"keep this row"}]}
    );
    app.render.rebuild_pending = true;
    try R.sync(&app);
    const remapped = app.render.blocks.get("bookmarked").?.entry_id.?;
    try std.testing.expect(remapped != old_id);
    try std.testing.expect(app.shell.fullTranscriptActive());
    try std.testing.expectEqual(@as(u32, 11), app.shell.full_transcript.scroll_rows);
    try std.testing.expectEqual(@as(?u32, remapped), app.shell.full_transcript.anchor_entry_id);
    try std.testing.expectEqual(@as(?u32, remapped), app.shell.full_transcript.bookmark_entry_id);
    try std.testing.expect(app.shell.full_transcript.bookmark_pending);
    try std.testing.expectEqual(@as(usize, 2), app.shell.full_transcript_page_anchor.entry_index);
    const root_viewport = app.shell.snapshotFullTranscriptViewport();
    const child = try R.build_agent_view(&app, &.{}, null, .{ .title = "child", .running = false, .state = .completed });
    app.shell.openFullTranscriptAgentView(child);
    app.shell.full_transcript.scroll_rows = 4;
    const child_viewport = app.shell.snapshotFullTranscriptViewport();
    app.render.rebuild_pending = true;
    try R.sync(&app);
    try std.testing.expect(app.shell.fullTranscriptActive());
    try std.testing.expectEqualDeep(child_viewport, app.shell.snapshotFullTranscriptViewport());
    try std.testing.expect(app.shell.fullTranscriptAgentView() == child);
    try std.testing.expect(app.shell.closeFullTranscriptAgentView());
    try std.testing.expectEqual(root_viewport.presentation.scroll_rows, app.shell.full_transcript.scroll_rows);
    try std.testing.expectEqual(app.render.blocks.get("bookmarked").?.entry_id, app.shell.full_transcript.bookmark_entry_id);
}

test "daemon projection blocks reset rebuilds changed history without duplicates" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"old","kind":"user","text":"old history"}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"new","kind":"user","text":"replacement"},{"block_id":"later","kind":"user","text":"tail"}]}
    );
    for (0..2) |_| {
        try app.event(
            \\{"type":"blocks_reset","blocks":[{"block_id":"new","kind":"user","text":"replacement"},{"block_id":"later","kind":"user","text":"tail"}]}
        );
        try app.expect_users(&.{ "new", "later" }, &.{ "replacement", "tail" });
        try std.testing.expect(!app.render.blocks.contains("old"));
        try std.testing.expect(!app.render.rebuild_pending);
        try std.testing.expect(!app.pacer.hasPending());
    }
}

test "daemon fresh session keeps native scrollback while a resumed session replaces it" {
    const R = Runtime(ProjectionTestApp);
    for ([_]struct { snapshot: []const u8, reset: bool }{
        // `/new` clears only the viewport.
        .{ .snapshot =
        \\{"blocks":[{"block_id":"w","kind":"welcome"},{"block_id":"n","kind":"notice","level":"info","code":"startup","text":"ready"}]}
        , .reset = false },
        // Resuming a conversation replaces the screen with its history.
        .{ .snapshot =
        \\{"blocks":[{"block_id":"u","kind":"user","text":"earlier"}]}
        , .reset = true },
    }) |case| {
        var app = try ProjectionTestApp.init();
        defer app.deinit();
        try app.set_snapshot(
            \\{"blocks":[{"block_id":"u0","kind":"user","text":"old session"}]}
        );
        try R.sync(&app);
        app.shell.has_committed_frame = true;
        R.change_session(&app);
        try app.set_snapshot(case.snapshot);
        try R.sync(&app);
        try std.testing.expectEqual(case.reset, app.shell.terminal_reset_pending);
        try std.testing.expect(!app.render.session_changed);
    }
}

test "daemon Ctrl L clear survives a host rebuild without replaying cleared history" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"u1","kind":"user","turn_id":"t1","text":"before clear"},{"block_id":"a1","kind":"assistant","turn_id":"t1","text":"old answer","streaming":false}]}
    );
    try R.sync(&app);
    try app.drain();
    try R.notice(&app, "warning", "old local notice");
    try std.testing.expect(try R.reset_visual_epoch(&app, .ctrl_l));
    // A denied tool, a steered reply, or a cancelled queue all make the next
    // snapshot diverge, which rebuilds the projection from every host block.
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"u1","kind":"user","turn_id":"t1","text":"before clear"},{"block_id":"a1","kind":"assistant","turn_id":"t1","text":"old answer","streaming":false},{"block_id":"u2","kind":"user","turn_id":"t2","text":"after clear"}]}
    );
    app.render.rebuild_pending = true;
    try R.sync(&app);
    try app.drain();
    var visible: std.ArrayList(u8) = .empty;
    defer visible.deinit(app.alloc);
    var hidden: usize = 0;
    for (app.shell.entries.items) |entry| {
        if (!render_engine.transcript_blocks.isEntryVisibleInCompactPresentation(entry)) {
            hidden += 1;
            continue;
        }
        switch (entry) {
            .user_turn => |user| try visible.appendSlice(app.alloc, user.turn.text),
            .assistant_turn => |assistant| try visible.appendSlice(app.alloc, assistant.segments.text.items),
            .semantic_notice => |notice| try visible.appendSlice(app.alloc, notice.body.literal),
            else => {},
        }
    }
    try std.testing.expect(std.mem.find(u8, visible.items, "after clear") != null);
    try std.testing.expect(std.mem.find(u8, visible.items, "before clear") == null);
    try std.testing.expect(std.mem.find(u8, visible.items, "old answer") == null);
    try std.testing.expect(std.mem.find(u8, visible.items, "old local notice") == null);
    // Ctrl+O still holds the cleared history.
    try std.testing.expect(hidden >= 3);
}

test "daemon projection assistant text deltas extend one entry and finalize once" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"a","kind":"assistant","text":"Hello ","streaming":true}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    try app.drain();
    try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items.len);
    const id = app.shell.entries.items[0].id();
    try std.testing.expectEqualStrings("Hello ", app.shell.entries.items[0].assistant_turn.segments.text.items);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"a","kind":"assistant","text":"Hello world ","streaming":true}]}
    );
    try app.event(
        \\{"type":"block_text_delta","block_id":"a","field":"text","delta":"world "}
    );
    try app.drain();
    try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items.len);
    try std.testing.expectEqual(id, app.shell.entries.items[0].id());
    try std.testing.expectEqualStrings("Hello world ", app.shell.entries.items[0].assistant_turn.segments.text.items);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"a","kind":"assistant","text":"Hello world complete","streaming":false}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    try app.drain();
    const completed = try app.alloc.dupe(u8, app.shell.entries.items[0].assistant_turn.segments.text.items);
    defer app.alloc.free(completed);
    try std.testing.expectEqualStrings("Hello world complete", std.mem.trim(u8, completed, "\n"));
    try Runtime(ProjectionTestApp).sync(&app);
    try app.drain();
    try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items.len);
    try std.testing.expectEqual(id, app.shell.entries.items[0].id());
    try std.testing.expectEqualStrings(completed, app.shell.entries.items[0].assistant_turn.segments.text.items);
    try std.testing.expect(app.render.blocks.get("a").?.markdown == null);
    try std.testing.expect(!app.render.blocks.get("a").?.streaming);
    try std.testing.expect(!app.pacer.hasPending());
}

test "daemon local notice does not split an open assistant reply" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"a","kind":"assistant","text":"Reply ","streaming":true},{"block_id":"network","kind":"notice","text":"Network details","visibility":"full_only"}]}
    );
    try R.sync(&app);
    try app.drain();
    try R.domain_notice(&app, "permissions", .neutral, "\nMode  auto\nConfigured rules  none\n");
    try R.notice(&app, "warning", "Another window already sent this prompt.");
    var preview: [3][]const u8 = undefined;
    R.fill_deferred_notice_rows(&app, &preview);
    try std.testing.expectEqualStrings("Another window already sent this prompt.", preview[0]);
    try std.testing.expectEqualStrings("Mode  auto", preview[1]);
    try std.testing.expectEqualStrings("Configured rules  none", preview[2]);
    try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items.len);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"a","kind":"assistant","text":"Reply to: race submit","streaming":false},{"block_id":"network","kind":"notice","text":"Network details","visibility":"full_only"}]}
    );
    for ([_]bool{ false, true }) |rebuild| {
        app.render.rebuild_pending = rebuild;
        try R.sync(&app);
        try app.drain();
        try std.testing.expectEqual(@as(usize, 0), app.render.pending_local_rows);
        try std.testing.expectEqual(@as(usize, 3), app.shell.entries.items.len);
        try std.testing.expectEqualStrings("Reply to: race submit", std.mem.trim(u8, app.shell.entries.items[0].assistant_turn.segments.text.items, "\n"));
        var source = try app.shell.prepareTranscriptSource(app.alloc, null);
        defer source.deinit(app.alloc);
        const reply = std.mem.find(u8, source.bytes, "Reply to: race submit") orelse return error.MissingReply;
        const notice = std.mem.find(u8, source.bytes, "Another window already sent this prompt.") orelse return error.MissingNotice;
        try std.testing.expect(notice > reply);
    }
}

test "daemon projection running turn keeps the drained answer tail out of scrollback" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    // Words arrive one chunk at a time; between chunks the pacer is empty
    // while the host turn still runs. The next word can re-wrap the last
    // row, so that row must stay mutable (short panes released it).
    try app.set_snapshot(
        \\{"status":{"phase":"thinking"},"blocks":[{"block_id":"a","kind":"assistant","turn_id":"t","text":"wp001 wp002 wp003 wp004 wp005 wp006","streaming":true}]}
    );
    try R.sync(&app);
    try app.drain();
    try std.testing.expect(!app.pacer.hasPending());
    R.update_assistant_tail_writability(&app);
    try std.testing.expect(app.shell.transcript_release.assistant_tail_writable);
    var running = try app.shell.prepareTranscriptSource(app.alloc, null);
    defer running.deinit(app.alloc);
    try std.testing.expect(app.shell.transcript_release.finality_floor(running.finality, app.shell.finalizedToolTurnWatermark(), null) != null);
    try app.set_snapshot(
        \\{"status":{"phase":"idle"},"blocks":[{"block_id":"a","kind":"assistant","turn_id":"t","text":"wp001 wp002 wp003 wp004 wp005 wp006","streaming":false}]}
    );
    try R.sync(&app);
    try app.drain();
    R.update_assistant_tail_writability(&app);
    try std.testing.expect(!app.shell.transcript_release.assistant_tail_writable);
}

test "daemon projection completed inline turns release settled lifecycle rows" {
    for ([_][]const u8{ "completed", "cancelled", "failed" }) |outcome| {
        var app = try ProjectionTestApp.init();
        defer app.deinit();
        const R = Runtime(ProjectionTestApp);
        try app.set_snapshot(
            \\{"blocks":[{"block_id":"root-tool","kind":"tool","turn_id":"root","tool_call_id":"root-call","name":"shell","status":"completed","title":"Root command"},{"block_id":"background-tool","kind":"tool","turn_id":"background","tool_call_id":"background-call","name":"shell","status":"completed","title":"Background command"}]}
        );
        try R.sync(&app);
        try std.testing.expectEqual(@as(u64, 0), app.shell.finalizedToolTurnWatermark());
        for ([_][]const u8{ "root", "background" }) |turn_id| {
            const local_turn = app.render.turns.get(turn_id).?;
            const event = try std.fmt.allocPrint(
                app.alloc,
                "{{\"type\":\"turn_finished\",\"turn_id\":\"{s}\",\"outcome\":\"{s}\"}}",
                .{ turn_id, outcome },
            );
            defer app.alloc.free(event);
            try app.event(event);
            try std.testing.expectEqual(local_turn, app.shell.finalizedToolTurnWatermark());
            const next_entry_id = app.shell.next_entry_id;
            // Replayed terminal events finalize once, not another transcript row.
            try app.event(event);
            try std.testing.expectEqual(next_entry_id, app.shell.next_entry_id);
        }
        try std.testing.expectEqual(@as(usize, 0), app.shell.lifecyclePinCount());
        const turns = app.render.turns.count();
        try app.event("{\"type\":\"turn_finished\",\"turn_id\":\"unobserved\",\"outcome\":\"completed\"}");
        try std.testing.expectEqual(turns, app.render.turns.count());
    }
}

test "daemon projection turn fence releases tables beyond viewport before live followup" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    var markdown: std.Io.Writer.Allocating = .init(app.alloc);
    defer markdown.deinit();
    try markdown.writer.writeAll("TABLE_INTRO\n\n| Document | Author |\n| --- | --- |\n");
    for (1..28) |row| try markdown.writer.print("| TABLE_ROW_{d:0>2}.md | Walter |\n", .{row});
    try markdown.writer.writeAll("\nTABLE_TAIL");
    var json: std.Io.Writer.Allocating = .init(app.alloc);
    defer json.deinit();
    try json.writer.writeAll("{\"blocks\":[{\"block_id\":\"tool\",\"kind\":\"tool\",\"turn_id\":\"table-turn\",\"tool_call_id\":\"command\",\"name\":\"shell\",\"status\":\"completed\",\"title\":\"Prepared documents\"},{\"block_id\":\"answer\",\"kind\":\"assistant\",\"turn_id\":\"table-turn\",\"streaming\":false,\"text\":");
    try std.json.Stringify.value(markdown.written(), .{}, &json.writer);
    try json.writer.writeAll("}]}");
    try app.set_snapshot(json.written());
    try R.sync(&app);
    try app.drain();
    const table_id = for (app.shell.entries.items) |entry| {
        if (entry == .assistant_table) break entry.id();
    } else return error.TestExpectedAssistantTable;
    const final_producers = app.shell.transcript_release.with_assistant_tail_writable(false);
    var held = try app.shell.prepareTranscriptSource(app.alloc, null);
    defer held.deinit(app.alloc);
    try std.testing.expect(held.preview.natural_visual_rows > app.shell.layout.content_bottom);
    try std.testing.expect(final_producers.finality_floor(held.finality, app.shell.finalizedToolTurnWatermark(), null) != null);
    try app.event("{\"type\":\"turn_finished\",\"turn_id\":\"table-turn\",\"outcome\":\"completed\"}");
    var released = try app.shell.prepareTranscriptSource(app.alloc, null);
    defer released.deinit(app.alloc);
    try std.testing.expectEqual(@as(?usize, null), final_producers.finality_floor(released.finality, app.shell.finalizedToolTurnWatermark(), null));
    var previous: usize = 0;
    for (1..28) |row| {
        var marker: [32]u8 = undefined;
        const label = try std.fmt.bufPrint(&marker, "TABLE_ROW_{d:0>2}.md", .{row});
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, released.bytes, label));
        const position = std.mem.find(u8, released.bytes, label).?;
        try std.testing.expect(position > previous);
        previous = position;
    }
    // A subsequent turn keeps the ordinary incremental pacer, rather than
    // republishing or rebuilding the complete historical table.
    json.writer.undo(2);
    try json.writer.writeAll(",{\"block_id\":\"next-user\",\"kind\":\"user\",\"text\":\"Continue\"},{\"block_id\":\"next-answer\",\"kind\":\"assistant\",\"turn_id\":\"next-turn\",\"text\":\"Live followup \",\"streaming\":true}]}");
    try app.set_snapshot(json.written());
    try R.sync(&app);
    try std.testing.expectEqual(true, app.pacer.hasPending());
    try app.drain();
    var tables: usize = 0;
    for (app.shell.entries.items) |entry| if (entry == .assistant_table) {
        tables += 1;
        try std.testing.expectEqual(table_id, entry.id());
    };
    try std.testing.expectEqual(@as(usize, 1), tables);
    try std.testing.expectEqualStrings("Live followup ", app.shell.entries.items[app.shell.entries.items.len - 1].assistant_turn.segments.text.items);
}

test "daemon projection background completion stays in its detached surface" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    try app.set_snapshot(
        \\{"background":[{"turn_id":"background","state":"running","title":"Background root"}],"blocks":[{"block_id":"root-tool","kind":"tool","turn_id":"root","tool_call_id":"root-call","name":"shell","status":"in_progress","title":"Live root command"},{"block_id":"background-tool","kind":"tool","turn_id":"background","tool_call_id":"background-call","name":"shell","status":"completed","title":"Background command"},{"block_id":"background-answer","kind":"assistant","turn_id":"background","text":"Background prose only","streaming":false}]}
    );
    try R.sync(&app);
    const root: types.ToolLifecycleId = .{ .turn_id = app.render.turns.get("root").?, .call_id = "root-call" };
    const root_entry = app.render.blocks.get("root-tool").?.entry_id.?;
    try app.event("{\"type\":\"turn_finished\",\"turn_id\":\"background\",\"outcome\":\"completed\"}");
    try std.testing.expectEqual(@as(u64, 0), app.shell.finalizedToolTurnWatermark());
    try std.testing.expectEqual(activity_runtime.ToolLifecyclePhase.authoritative, app.shell.toolActivityRecord(root).?.phase);
    try std.testing.expectEqual(@as(usize, 1), app.shell.lifecyclePinCount());
    try std.testing.expectEqual(root_entry, app.render.blocks.get("root-tool").?.entry_id.?);
    try std.testing.expect(!app.render.turns.contains("background"));
    try std.testing.expect(!app.render.blocks.contains("background-tool"));
    try std.testing.expect(std.mem.find(u8, app.shell.transcript.items, "Background prose only") == null);
    const view = try R.build_agent_view(&app, array(field(app.snapshot().?, "blocks")), "background", .{ .title = "Background root", .running = false, .state = .completed });
    defer view.destroy();
    const source = view.runtime.pendingResumeFlow();
    try std.testing.expect(std.mem.find(u8, source, "Background prose only") != null);
    try std.testing.expect(std.mem.find(u8, source, "Live root command") == null);
    try std.testing.expect(!app.render.turns.contains("background"));
    try app.event("{\"type\":\"turn_finished\",\"turn_id\":\"root\",\"outcome\":\"completed\"}");
    try std.testing.expectEqual(@as(usize, 0), app.shell.lifecyclePinCount());
}

test "daemon projection tool after streaming assistant drains pacer before tool entry" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"a","kind":"assistant","text":"Before tool ","streaming":true}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expect(app.pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 0), app.shell.entries.items.len);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"a","kind":"assistant","text":"Before tool ","streaming":true},{"block_id":"t","kind":"tool","turn_id":"turn","tool_call_id":"call","name":"read_file","status":"running","title":"Read fixture"}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expect(!app.pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 2), app.shell.entries.items.len);
    try std.testing.expectEqualStrings("Before tool ", app.shell.entries.items[0].assistant_turn.segments.text.items);
    try std.testing.expectEqual(.tool_status, app.shell.entries.items[1].raw_bytes.class);
    const tool_id = app.shell.entries.items[1].id();
    try std.testing.expectEqual(@as(?u32, tool_id), app.render.blocks.get("t").?.entry_id);
    try std.testing.expectEqualStrings("read_file", app.shell.toolDetailForEntry(tool_id).?.tool_name);
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expectEqual(@as(usize, 2), app.shell.entries.items.len);
    try std.testing.expectEqual(tool_id, app.shell.entries.items[1].id());
}

test "daemon projection boundary neutralizes incomplete pacer escape tails" {
    for ([_][]const u8{ "\x1b[1", "\x1b]52;c;unsafe" }) |tail| {
        var app = try ProjectionTestApp.init();
        defer app.deinit();
        try app.set_snapshot(
            \\{"blocks":[{"block_id":"a","kind":"assistant","text":"visible ","streaming":true}]}
        );
        try Runtime(ProjectionTestApp).sync(&app);
        // Seed a split control sequence, then project a host transcript block.
        // An out-of-band local notice is no longer a boundary while the reply is open.
        try app.pacer.enqueue(app.alloc, tail);
        try app.set_snapshot(
            \\{"blocks":[{"block_id":"a","kind":"assistant","text":"visible ","streaming":true},{"block_id":"notice","kind":"notice","level":"info","text":"safe boundary"}]}
        );
        try Runtime(ProjectionTestApp).sync(&app);
        try std.testing.expect(!app.pacer.hasPending());
        try std.testing.expect(!app.pacer.sgr.isActive());
        try std.testing.expectEqual(@as(usize, 2), app.shell.entries.items.len);
        const text = app.shell.entries.items[0].assistant_turn.segments.text.items;
        try std.testing.expectEqualStrings("visible \xef\xbf\xbd\x1b[0m", text);
        try std.testing.expect(std.mem.find(u8, text, tail) == null);
        try std.testing.expect(app.shell.entries.items[1] == .semantic_notice);
        try std.testing.expectEqualStrings("safe boundary", app.shell.entries.items[1].semantic_notice.body.literal);
    }
}

test "daemon projection command output streams suffix once and finalizes partial line" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"c","kind":"command_output","output":"first\nsec","streaming":true}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expectEqual(@as(usize, 1), app.shell.command_output_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 2), app.shell.command_output_blocks.items[0].lines.items.len);
    try std.testing.expectEqualStrings("sec", app.shell.command_output_blocks.items[0].lines.items[1].text);
    const next_id = app.shell.next_entry_id;
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expectEqual(next_id, app.shell.next_entry_id);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"c","kind":"command_output","output":"first\nsecond\nlast","streaming":true}]}
    );
    try app.event(
        \\{"type":"block_text_delta","block_id":"c","field":"output","delta":"ond\nlast"}
    );
    try std.testing.expectEqual(@as(usize, 1), app.shell.command_output_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 3), app.shell.command_output_blocks.items[0].lines.items.len);
    for (app.shell.command_output_blocks.items[0].lines.items, [_][]const u8{ "first", "second", "last" }) |line, expected| {
        try std.testing.expectEqualStrings(expected, line.text);
    }
    try std.testing.expect(app.shell.command_output_display.open_command_block != null);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"c","kind":"command_output","output":"first\nsecond\nlast","streaming":false}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expect(app.shell.command_output_display.open_command_block == null);
    try std.testing.expect(!app.render.blocks.get("c").?.streaming);
    try std.testing.expectEqual(@as(usize, 17), app.render.blocks.get("c").?.output_len);
    const entries_after_finish = app.shell.entries.items.len;
    const next_after_finish = app.shell.next_entry_id;
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expectEqual(entries_after_finish, app.shell.entries.items.len);
    try std.testing.expectEqual(next_after_finish, app.shell.next_entry_id);
    try std.testing.expectEqual(@as(usize, 1), app.shell.command_output_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 3), app.shell.command_output_blocks.items[0].total_lines);
    try std.testing.expectEqualStrings("last", app.shell.command_output_blocks.items[0].lines.items[2].text);
}

test "daemon projection opaque identities survive insert update and remove" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"opaque:z","kind":"user","text":"first"},{"block_id":"opaque:a","kind":"user","text":"last"}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    try app.expect_users(&.{ "opaque:z", "opaque:a" }, &.{ "first", "last" });
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"opaque:z","kind":"user","text":"first"},{"block_id":"opaque:middle","kind":"user","text":"inserted"},{"block_id":"opaque:a","kind":"user","text":"last"}]}
    );
    try app.event(
        \\{"type":"block_added","after":"opaque:z","block":{"block_id":"opaque:middle","kind":"user","text":"inserted"}}
    );
    try app.expect_users(&.{ "opaque:z", "opaque:middle", "opaque:a" }, &.{ "first", "inserted", "last" });
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"opaque:z","kind":"user","text":"FIRST"},{"block_id":"opaque:middle","kind":"user","text":"inserted"},{"block_id":"opaque:a","kind":"user","text":"last"}]}
    );
    try app.event(
        \\{"type":"block_updated","block":{"block_id":"opaque:z","kind":"user","text":"FIRST"}}
    );
    try app.expect_users(&.{ "opaque:z", "opaque:middle", "opaque:a" }, &.{ "FIRST", "inserted", "last" });
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"opaque:z","kind":"user","text":"FIRST"},{"block_id":"opaque:a","kind":"user","text":"last"}]}
    );
    try app.event(
        \\{"type":"block_removed","block_id":"opaque:middle"}
    );
    try app.expect_users(&.{ "opaque:z", "opaque:a" }, &.{ "FIRST", "last" });
    try std.testing.expect(!app.render.blocks.contains("opaque:middle"));
    const next_id = app.shell.next_entry_id;
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expectEqual(next_id, app.shell.next_entry_id);
}

test "daemon projection queued followup reset keeps delivery before its reply and summary" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"root","kind":"user","text":"question"},{"block_id":"final","kind":"assistant","text":"final reply","streaming":false},{"block_id":"followup","kind":"user","text":"followup","queued":"follow_up"},{"block_id":"reply","kind":"assistant","text":"followup reply","streaming":false},{"block_id":"summary","kind":"turn_summary","elapsed_ms":10,"usage":{}}]}
    );
    try R.sync(&app);
    try app.drain();
    try std.testing.expect(app.render.blocks.get("followup").?.entry_id == null);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"root","kind":"user","text":"question"},{"block_id":"final","kind":"assistant","text":"final reply","streaming":false},{"block_id":"followup","kind":"user","text":"followup","queued":null},{"block_id":"reply","kind":"assistant","text":"followup reply","streaming":false},{"block_id":"summary","kind":"turn_summary","elapsed_ms":10,"usage":{}}]}
    );
    try app.event(
        \\{"type":"blocks_reset"}
    );
    try app.drain();
    const final = app.render.blocks.get("final").?.entry_id.?;
    const followup = app.render.blocks.get("followup").?.entry_id.?;
    const reply = app.render.blocks.get("reply").?.entry_id.?;
    const summary = app.render.blocks.get("summary").?.entry_id.?;
    try std.testing.expect(final < followup and followup < reply and reply < summary);
    try std.testing.expectEqual(@as(usize, 5), app.shell.entries.items.len);
    try std.testing.expectEqualStrings("followup", app.shell.entries.items[2].user_turn.turn.text);
    try std.testing.expectEqualStrings("followup reply\n", app.shell.entries.items[3].assistant_turn.segments.text.items);
}

test "daemon projection attributes each root turn as one transcript turn closed by its summary" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"u1","kind":"user","turn_id":"t1","text":"first"},{"block_id":"a1","kind":"assistant","turn_id":"t1","text":"one","streaming":false},{"block_id":"c1","kind":"checklist","turn_id":"t1","items":[{"text":"step","state":"done"}]},{"block_id":"s1","kind":"turn_summary","turn_id":"t1","elapsed_ms":2000,"usage":{}},{"block_id":"n2","kind":"notice","turn_id":"t2","text":"report","level":"info","code":"background"},{"block_id":"a2","kind":"assistant","turn_id":"t2","text":"two","streaming":false}]}
    );
    try R.sync(&app);
    try app.drain();
    const last = app.shell.entries.items[app.shell.entries.items.len - 1].turnMetadata().?;
    try std.testing.expectEqual(@as(u64, 2), last.ordinal);
    try std.testing.expectEqual(@as(?u64, null), last.duration_ms);
    for (app.shell.entries.items) |entry| {
        const metadata = entry.turnMetadata() orelse continue;
        if (metadata.ordinal != 1) continue;
        try std.testing.expectEqual(@as(?u64, 2000), metadata.duration_ms);
        try std.testing.expectEqual(@as(usize, 1), metadata.checklist.?.done);
    }
    try std.testing.expectEqual(@as(u64, 1), app.shell.entries.items[0].turnMetadata().?.ordinal);
}

test "daemon projection closes a turn like main: evidence card, then usage row, under a timed turn rule" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"u1","kind":"user","turn_id":"t1","created_at_ms":1704164645006,"text":"first"},{"block_id":"a1","kind":"assistant","turn_id":"t1","text":"one","streaming":false},{"block_id":"s1","kind":"turn_summary","turn_id":"t1","elapsed_ms":2000,"usage":{},"evidence":{"commands":[{"command":"zig build","exit":{"kind":"code","code":0},"after_last_edit":true}]}}]}
    );
    try R.sync(&app);
    try app.drain();
    const entries = app.shell.entries.items;
    try std.testing.expectEqual(@as(?i64, 1_704_164_645_006), entries[0].turnMetadata().?.started_at_ms);
    var evidence: ?usize = null;
    var summary: ?usize = null;
    for (entries, 0..) |entry, index| switch (entry) {
        .semantic_notice => evidence = index,
        .raw_bytes => |raw| if (raw.class == .turn_summary) {
            summary = index;
        },
        else => {},
    };
    try std.testing.expect(evidence.? < summary.?);
}

test "daemon projection unknown block is one muted terminal safe raw entry" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"future","kind":"future-kind","raw":"future\u001b]52;c;payload\u0007\nline"}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items.len);
    const raw = app.shell.entries.items[0].raw_bytes;
    try std.testing.expectEqual(.unknown_raw, raw.class);
    const expected = try std.fmt.allocPrint(app.alloc, "{s}future\\x1b]52;c;payload\\x07 line{s}\n", .{ ui_render.dim_style, ui_render.reset_style });
    defer app.alloc.free(expected);
    try std.testing.expectEqualStrings(expected, raw.bytes);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, raw.bytes, "\n"));
    try std.testing.expect(std.mem.find(u8, raw.bytes, "\x1b]52;") == null);
    const id = raw.id;
    const next_id = app.shell.next_entry_id;
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items.len);
    try std.testing.expectEqual(id, app.shell.entries.items[0].id());
    try std.testing.expectEqual(next_id, app.shell.next_entry_id);
}

test "daemon projection visual block is one reflowing card rebuilt when its fingerprint changes" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"v1","kind":"visual","visual_id":"arch","title":"Architecture","summary":"Module map","placement":"inline","mode":"interactive","state_rev":1,"has_script":false,"closed":false,"scene":{"type":"text","text":"first revision"}}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items.len);
    const card = app.shell.entries.items[0].visual_card;
    try std.testing.expect(std.mem.find(u8, card.block_json, "first revision") != null);
    const first_fingerprint = app.render.blocks.get("v1").?.fingerprint;

    const rendered = try render_engine.transcript_blocks.renderEntryToBlock(app.alloc, app.shell.entries.items[0], 60, .{});
    defer rendered.deinit(app.alloc);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "Architecture") != null);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "\x1b_G") == null);
    try std.testing.expect(std.mem.find(u8, rendered.bytes, "\x1bP") == null);
    var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, rendered.bytes, "\n"), '\n');
    while (rows.next()) |row| try std.testing.expect(@import("../core/shared/display_width.zig").visibleWidth(row) <= 60);

    try app.set_snapshot(
        \\{"blocks":[{"block_id":"v1","kind":"visual","visual_id":"arch","title":"Architecture","summary":"Module map","placement":"inline","mode":"interactive","state_rev":2,"has_script":false,"closed":false,"scene":{"type":"text","text":"second revision"}}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items.len);
    try std.testing.expect(std.mem.find(u8, app.shell.entries.items[0].visual_card.block_json, "second revision") != null);
    try std.testing.expect(app.render.blocks.get("v1").?.fingerprint != first_fingerprint);
}

test "daemon projection omits non-failed code action glue inline and surfaces failures with full-only source" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"t1-code_action-77","kind":"code_action","turn_id":"t1","tool_call_id":"code_action_77","name":"code_action","title":"javascript","status":"in_progress","presentation_group_id":{"turn_id":1,"anchor_step_id":77},"source":"<reirin_code>\nreturn SOURCE_MARKER;\n</reirin_code>"}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expectEqual(@as(?u32, null), app.render.blocks.get("t1-code_action-77").?.entry_id);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"t1-code_action-77","kind":"code_action","turn_id":"t1","tool_call_id":"code_action_77","name":"code_action","title":"javascript  1.2s","status":"completed","outcome":"completed","presentation_group_id":{"turn_id":1,"anchor_step_id":77},"source":"<reirin_code>\nreturn SOURCE_MARKER;\n</reirin_code>"}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expectEqual(@as(?u32, null), app.render.blocks.get("t1-code_action-77").?.entry_id);

    // Failed code actions still surface inline with source preserved for Ctrl+O only.
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"t1-code_action-78","kind":"code_action","turn_id":"t1","tool_call_id":"code_action_78","name":"code_action","title":"lua  0.3s","status":"failed","outcome":"failed","presentation_group_id":{"turn_id":1,"anchor_step_id":78},"source":"<reirin_code>\nerror('boom')\n</reirin_code>"}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    const entry_id = app.render.blocks.get("t1-code_action-78").?.entry_id.?;
    const detail = app.shell.toolDetailForEntry(entry_id).?;
    try std.testing.expectEqualStrings("code_action", detail.tool_name);
    try std.testing.expectEqual(@as(?types.ToolOutcomeKind, .failed), detail.outcome);
    try std.testing.expectEqualStrings("<reirin_code>\nerror('boom')\n</reirin_code>", detail.result.?);
    var compact = try app.shell.prepareTranscriptSource(app.alloc, null);
    defer compact.deinit(app.alloc);
    try std.testing.expect(std.mem.find(u8, compact.bytes, "error('boom')") == null);
}

test "daemon progress projection uses wire kind clocks dependencies and readiness" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    try app.set_snapshot(
        \\{"blocks":[],"status":{"phase":"thinking","elapsed_ms":99999},"progress":{"plan_status":"ready","nodes":[{"id":"opaque-root","kind":"turn","title":"Goal","state":"active","started_ms":1234},{"id":"opaque-second","kind":"intent","title":"Dependent","state":"pending","parent":"opaque-root","started_ms":1456,"layer":1,"readiness":"blocked","deps":["opaque-first"],"points":5},{"id":"opaque-first","kind":"intent","title":"Prerequisite","state":"done","parent":"opaque-root","started_ms":1250,"ended_ms":1400,"layer":0,"readiness":"done"},{"id":"opaque-child","kind":"subagent","title":"reviewer","state":"active","parent":"opaque-second","started_ms":1500}]}}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    const progress = &app.render.progress;
    try std.testing.expectEqual(progress_graph.PlanStatus.ready, progress.plan_status);
    try std.testing.expectEqual(@as(i64, 1234), progress.turn_started_ms);
    try std.testing.expectEqual(progress_graph.NodeKind.subagent, progress.nodes.items[3].kind);
    try std.testing.expectEqual(@as(i64, 1500), progress.nodes.items[3].started_ms);
    try std.testing.expectEqual(@as(?u16, 1), progress.nodes.items[3].parent);
    try std.testing.expectEqual(@as(u16, 1), progress.nodes.items[1].layer);
    try std.testing.expectEqual(@as(?progress_graph.Readiness, .blocked), progress.nodes.items[1].readiness);
    try std.testing.expectEqual(@as(?u8, 5), progress.nodes.items[1].points);
    try std.testing.expectEqualSlices(u16, &.{2}, progress.dependencies(1));
    try std.testing.expectEqual(@as(?i64, 1400), progress.nodes.items[2].ended_ms);
    const generation = progress.generation;
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expectEqual(generation, progress.generation);
}

/// The frame coordinator, footer context, footer commit callback, transcript,
/// terminal shadow, and file-backed frame sink are production implementations.
/// Only the host request boundary is replaced with an acknowledgement counter.
const FrameAckTestApp = struct {
    alloc: Allocator = std.testing.allocator,
    shell: transcript_runtime.TranscriptRuntime,
    terminal: shell_runtime.TerminalState,
    render: State = .{},
    surfaces: daemon_surfaces.State = .{},
    input: daemon_input.State = .{},
    input_runtime: @import("../core/input/runtime.zig").Runtime = .{},
    terminal_input_runtime: @import("input/runtime.zig").Runtime = .{},
    pacer: assistant_pacer.AssistantPacer = .{},
    stream: types.StreamState = .{},
    metrics: types.Metrics = .{},
    locale: i18n.Locale = .en,
    pending_images: std.ArrayList(types.ImageAttachment) = .empty,
    submit_inflight: ?u64 = null,
    terminal_started: bool = true,
    intents: @import("../core/app/daemon_intents.zig").State = .{},
    attached: bool = true,
    connection_state: @import("../client/connection.zig").State = .connected,
    store: struct { suggestion: ?[]const u8 = null } = .{},
    workspace_root: []const u8 = "/frame-ack-test",
    parsed: ?std.json.Parsed(Value) = null,
    acknowledgements: usize = 0,
    input_pipe: [2]std.Io.File,
    tmp: std.testing.TmpDir,

    fn init() !FrameAckTestApp {
        if (comptime switch (@import("builtin").os.tag) {
            .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly => false,
            else => true,
        }) return @import("test_tier").skip(.platform_unsupported, "frame acknowledgement harness requires a POSIX input pipe");
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const output = try tmp.dir.createFile(std.testing.io, "frame-terminal", .{ .read = true });
        errdefer output.close(std.testing.io);
        var handles: [2]std.c.fd_t = undefined;
        if (std.c.pipe(&handles) != 0) return error.PipeFailed;
        const input_pipe = [2]std.Io.File{
            .{ .handle = handles[0], .flags = .{ .nonblocking = false } },
            .{ .handle = handles[1], .flags = .{ .nonblocking = false } },
        };
        errdefer for (input_pipe) |file| file.close(std.testing.io);
        var shell = transcript_runtime.TranscriptRuntime.init(output);
        errdefer shell.deinit(std.testing.allocator);
        shell.layout = .{
            .rows = 24,
            .cols = 100,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        };
        shell.render_requests.motion_level = .off;
        try shell.enableShadowVt(std.testing.allocator);
        return .{
            .shell = shell,
            .terminal = .{ .stdin_fd = input_pipe[0].handle },
            .input_pipe = input_pipe,
            .tmp = tmp,
        };
    }

    fn deinit(self: *FrameAckTestApp) void {
        self.intents.deinit(self.alloc);
        if (self.parsed) |*parsed| parsed.deinit();
        self.input.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        self.surfaces.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
        self.render.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        self.pending_images.deinit(self.alloc);
        self.shell.stdout_file.close(std.testing.io);
        for (self.input_pipe) |file| file.close(std.testing.io);
        self.tmp.cleanup();
    }

    fn set_config(self: *FrameAckTestApp, acknowledged: bool) !void {
        const json = try std.fmt.allocPrint(
            self.alloc,
            "{{\"config\":{{\"permission_mode\":\"full-access\",\"full_access_acknowledged\":{}}},\"status\":{{\"phase\":\"idle\"}}}}",
            .{acknowledged},
        );
        defer self.alloc.free(json);
        const parsed = try std.json.parseFromSlice(Value, self.alloc, json, .{ .allocate = .alloc_always });
        if (self.parsed) |*previous| previous.deinit();
        self.parsed = parsed;
    }

    pub fn snapshot(self: *const FrameAckTestApp) ?Value {
        return if (self.parsed) |parsed| parsed.value else null;
    }

    pub fn running(self: *const FrameAckTestApp) bool {
        return boolean(field(field(self.snapshot() orelse return false, "session") orelse return false, "running")) orelse false;
    }

    pub fn session_id(_: *const FrameAckTestApp) ?[]const u8 {
        return "frame-ack-session";
    }

    pub fn acknowledge_full_access(self: *FrameAckTestApp) !void {
        self.acknowledgements += 1;
    }

    // Generic renderer branches instantiate interaction failure handlers too.
    // None of these tests is allowed to issue unrelated host work.
    pub fn send(_: *FrameAckTestApp, _: []const u8, _: anytype) anyerror!u64 {
        return error.UnexpectedFrameTestHostRequest;
    }

    pub fn notice(self: *FrameAckTestApp, level: []const u8, text: []const u8) !void {
        return Runtime(FrameAckTestApp).notice(self, level, text);
    }

    pub fn admit_resize(_: *FrameAckTestApp) bool {
        @panic("unexpected frame test approval resize");
    }

    pub fn claimApprovalAffirmative(_: *FrameAckTestApp) bool {
        @panic("unexpected frame test approval claim");
    }

    pub fn releaseApprovalAffirmative(_: *FrameAckTestApp) void {
        @panic("unexpected frame test approval release");
    }

    pub fn submit_visual_action(_: *FrameAckTestApp, _: @import("../core/app/daemon_intents.zig").SubmitMode, _: Value) !void {
        return error.UnexpectedFrameTestVisualSubmit;
    }

    pub fn request_block_detail_for_session(_: *FrameAckTestApp, _: []const u8, _: []const u8) !void {
        return error.UnexpectedFrameTestBlockDetail;
    }

    pub fn request_background_snapshot(_: *FrameAckTestApp, _: []const u8) !void {
        return error.UnexpectedFrameTestBackgroundSnapshot;
    }

    pub fn request_child_snapshot(_: *FrameAckTestApp, _: []const u8) !void {
        return error.UnexpectedFrameTestChildSnapshot;
    }

    fn set_snapshot(self: *FrameAckTestApp, json: []const u8) !void {
        const parsed = try std.json.parseFromSlice(Value, self.alloc, json, .{ .allocate = .alloc_always });
        if (self.parsed) |*previous| previous.deinit();
        self.parsed = parsed;
    }

    fn screen_text(self: *FrameAckTestApp) ![]u8 {
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(self.alloc);
        const grid = self.shell.shadow_vt.?;
        var row: u16 = 1;
        while (row <= grid.rows) : (row += 1) {
            try grid.rowTextTrimmed(row, &text);
            try text.append(self.alloc, '\n');
        }
        return text.toOwnedSlice(self.alloc);
    }

    fn terminal_bytes(self: *FrameAckTestApp) ![]u8 {
        return self.tmp.dir.readFileAlloc(std.testing.io, "frame-terminal", self.alloc, .limited(1024 * 1024));
    }

    /// Fault only the acceptance receipt, after the real TranscriptRuntime
    /// sink has written a prefix into the real temporary terminal file.
    fn partial_frame(raw: *anyopaque, metrics: *types.Metrics, bytes: []const u8) render_engine.terminal_diff.FrameSinkWriteResult {
        const self: *FrameAckTestApp = @ptrCast(@alignCast(raw));
        const inject_partial = self.shell.test_frame_sink != null;
        self.shell.test_frame_sink = null;
        const sink = self.shell.frameSink();
        // Recovery writes use the same captured sink, and must reach the file.
        if (!inject_partial) return sink.write_frame(sink.ctx, metrics, bytes);
        const prefix = bytes[0..@min(bytes.len, 1)];
        return switch (sink.write_frame(sink.ctx, metrics, prefix)) {
            .complete => .{ .partial = .{ .accepted_bytes = prefix.len, .err = error.InjectedFramePartialWrite } },
            .partial => |partial| .{ .partial = partial },
        };
    }
};

test "daemon flush frame input pending cannot acknowledge before first visible commit" {
    var app = try FrameAckTestApp.init();
    defer app.deinit();
    const R = Runtime(FrameAckTestApp);
    try app.set_config(false);
    app.shell.render_requests.request(.first_frame);
    try app.input_pipe[1].writeStreamingAll(std.testing.io, "x");
    try std.testing.expect(!(try R.flush_frame(&app)));
    try std.testing.expectEqual(@as(u8, 1), app.shell.render_requests.consecutive_input_pending_aborts);
    try std.testing.expect(app.shell.render_requests.hasReason(.first_frame));
    try std.testing.expectEqual(@as(usize, 0), app.acknowledgements);
    try std.testing.expect(app.render.footer.warning.active);
    try std.testing.expectEqual(@as(?i64, null), app.render.footer.warning.visible_since_ms);
    try std.testing.expectEqual(@as(i64, 4000), app.render.footer.warning.remaining_visible_ms);
    try std.testing.expectEqual(@as(u64, 0), try app.shell.stdout_file.length(std.testing.io));

    var input: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try app.terminal.read(&input));
    try std.testing.expect(try R.flush_frame(&app));
    try std.testing.expect(app.shell.has_committed_frame);
    try std.testing.expectEqual(@as(usize, 1), app.acknowledgements);
    try std.testing.expect(app.render.footer.warning.visible_since_ms != null);
    const visible = try app.screen_text();
    defer app.alloc.free(visible);
    try std.testing.expect(std.mem.find(u8, visible, i18n.permissions.text(.en, .full_access_status_detail)) != null);
    const bytes = try app.terminal_bytes();
    defer app.alloc.free(bytes);
    try std.testing.expect(bytes.len > 0);

    app.shell.render_requests.request(.footer);
    try std.testing.expect(try R.flush_frame(&app));
    try std.testing.expectEqual(@as(usize, 1), app.acknowledgements);
}

test "daemon flush frame partial terminal write does not acknowledge an uncommitted warning" {
    var app = try FrameAckTestApp.init();
    defer app.deinit();
    const R = Runtime(FrameAckTestApp);
    try app.set_config(false);
    app.shell.test_frame_sink = .{ .ctx = &app, .write_frame = FrameAckTestApp.partial_frame };
    app.shell.render_requests.request(.first_frame);
    try std.testing.expect(!(try R.flush_frame(&app)));
    try std.testing.expect((try app.shell.stdout_file.length(std.testing.io)) > 1);
    try std.testing.expect(app.shell.test_frame_sink == null);
    try std.testing.expect(!app.shell.has_committed_frame);
    try std.testing.expect(app.shell.render_requests.hasReason(.first_frame));
    try std.testing.expectEqual(@as(usize, 0), app.acknowledgements);
    try std.testing.expectEqual(@as(?i64, null), app.render.footer.warning.visible_since_ms);
    try std.testing.expectEqual(@as(i64, 4000), app.render.footer.warning.remaining_visible_ms);

    try std.testing.expect(try R.flush_frame(&app));
    try std.testing.expectEqual(@as(usize, 1), app.acknowledgements);
}

test "daemon flush frame alternate screen hides warning without spending visible time or acknowledging" {
    var app = try FrameAckTestApp.init();
    defer app.deinit();
    const R = Runtime(FrameAckTestApp);
    try app.set_config(false);
    app.surfaces.crew.open = true;
    app.shell.render_requests.request(.first_frame);
    try std.testing.expect(try R.flush_frame(&app));
    try std.testing.expect(app.terminal.crewViewScreenActive());
    try std.testing.expectEqual(@as(usize, 0), app.acknowledgements);
    try std.testing.expect(app.render.footer.warning.active);
    try std.testing.expectEqual(@as(?i64, null), app.render.footer.warning.visible_since_ms);
    try std.testing.expectEqual(@as(?i64, null), app.render.footer.warning.expiryDeadlineMs());

    app.shell.render_requests.request(.footer);
    try std.testing.expect(try R.flush_frame(&app));
    try std.testing.expectEqual(@as(i64, 4000), app.render.footer.warning.remaining_visible_ms);
    try std.testing.expectEqual(@as(?i64, null), app.render.footer.warning.visible_since_ms);
    try std.testing.expectEqual(@as(usize, 0), app.acknowledgements);
    const hidden_bytes = try app.terminal_bytes();
    defer app.alloc.free(hidden_bytes);
    try std.testing.expect(hidden_bytes.len > 0);

    try std.testing.expect(try daemon_surfaces.Runtime(FrameAckTestApp).crew_dismiss(&app));
    app.shell.render_requests.request(.footer);
    try std.testing.expect(try R.flush_frame(&app));
    try std.testing.expectEqual(shell_runtime.AlternateScreenOwner.none, app.terminal.alternate_screen_owner);
    try std.testing.expectEqual(@as(usize, 1), app.acknowledgements);
    try std.testing.expectEqual(@as(i64, 4000), app.render.footer.warning.remaining_visible_ms);
    try std.testing.expect(app.render.footer.warning.visible_since_ms != null);
}

test "daemon visual viewer owns the alternate screen and closing restores the inline owner" {
    var app = try FrameAckTestApp.init();
    defer app.deinit();
    const R = Runtime(FrameAckTestApp);
    const S = daemon_surfaces.Runtime(FrameAckTestApp);
    try app.set_snapshot(
        \\{"config":{"permission_mode":"default","full_access_acknowledged":true},"status":{"phase":"idle"},"blocks":[{"block_id":"v1","kind":"visual","visual_id":"arch","title":"Architecture","summary":"Module map","placement":"inline","mode":"interactive","state_rev":1,"has_script":false,"closed":false,"scene":{"type":"text","text":"first revision"}}]}
    );
    app.shell.render_requests.request(.first_frame);
    try std.testing.expect(try R.flush_frame(&app));

    try S.open_visual_viewer(&app, null);
    try std.testing.expect(S.visual_open(&app));
    try std.testing.expect(!S.composer_visible(&app));
    try std.testing.expect(try R.flush_frame(&app));
    try std.testing.expect(app.terminal.visualViewerScreenActive());
    const screen = try app.screen_text();
    defer app.alloc.free(screen);
    try std.testing.expect(std.mem.find(u8, screen, "Architecture") != null);
    try std.testing.expect(std.mem.find(u8, screen, "first revision") != null);

    // `visual_state_changed` lands in the store first; the surface sync it
    // drives replaces the open scene without reopening the viewer.
    try app.set_snapshot(
        \\{"config":{"permission_mode":"default","full_access_acknowledged":true},"status":{"phase":"idle"},"blocks":[{"block_id":"v1","kind":"visual","visual_id":"arch","title":"Architecture","summary":"Module map","placement":"inline","mode":"interactive","state_rev":4,"has_script":false,"closed":false,"scene":{"type":"text","text":"fourth revision"}}]}
    );
    try S.sync_visual_from_store(&app, "arch");
    const viewer = &app.surfaces.visual.viewer.?;
    try std.testing.expectEqual(@as(u64, 4), viewer.state_rev);
    try std.testing.expect(std.mem.find(u8, viewer.scene_json, "fourth revision") != null);
    try std.testing.expect(try R.flush_frame(&app));
    const updated = try app.screen_text();
    defer app.alloc.free(updated);
    try std.testing.expect(std.mem.find(u8, updated, "fourth revision") != null);

    // `q` closes through the viewer's own intent.
    try std.testing.expect(try S.route_visual_viewer(&app, .{ .raw = .{ .byte = 'q' } }));
    try std.testing.expect(!app.surfaces.visual.open);
    try std.testing.expect(app.surfaces.visual.viewer == null);
    try std.testing.expectEqual(shell_runtime.AlternateScreenOwner.none, app.terminal.alternate_screen_owner);
    try std.testing.expect(try R.flush_frame(&app));
    try std.testing.expectEqual(shell_runtime.AlternateScreenOwner.none, app.terminal.alternate_screen_owner);
    try std.testing.expect(S.composer_visible(&app));
}

test "daemon visual viewer keeps terminal graphics out of the shadow VT" {
    var app = try FrameAckTestApp.init();
    defer app.deinit();
    const R = Runtime(FrameAckTestApp);
    const S = daemon_surfaces.Runtime(FrameAckTestApp);
    try app.set_snapshot(
        \\{"config":{"permission_mode":"default","full_access_acknowledged":true},"status":{"phase":"idle"},"blocks":[{"block_id":"v1","kind":"visual","visual_id":"chart","title":"Chart","summary":"","placement":"inline","mode":"passive","state_rev":1,"has_script":false,"closed":false,"scene":{"type":"text","text":"body"}}]}
    );
    app.shell.render_requests.request(.first_frame);
    try std.testing.expect(try R.flush_frame(&app));
    try S.open_visual_viewer(&app, "chart");
    try std.testing.expect(try R.flush_frame(&app));
    // A placed Kitty image that disappears is deleted with an APC, which
    // must reach the terminal but never the VT model.
    app.surfaces.visual.viewer.?.graphics_caps = .{ .kitty_graphics = true };
    app.surfaces.visual.viewer.?.raster_placed = true;
    app.shell.render_requests.request(.modal);
    try std.testing.expect(try R.flush_frame(&app));
    const bytes = try app.terminal_bytes();
    defer app.alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b_Ga=d") != null);
    const screen = try app.screen_text();
    defer app.alloc.free(screen);
    try std.testing.expect(std.mem.find(u8, screen, "a=d") == null);
    try S.close_visual_viewer(&app);
    try std.testing.expectEqual(shell_runtime.AlternateScreenOwner.none, app.terminal.alternate_screen_owner);
}

test "daemon flush frame later host acknowledgement preserves the full 4000 ms visible warning" {
    var app = try FrameAckTestApp.init();
    defer app.deinit();
    const R = Runtime(FrameAckTestApp);
    try app.set_config(false);
    app.shell.render_requests.request(.first_frame);
    try std.testing.expect(try R.flush_frame(&app));
    const started = app.render.footer.warning.visible_since_ms.?;
    try std.testing.expectEqual(@as(?i64, started + 4000), app.render.footer.warning.expiryDeadlineMs());

    try app.set_config(true);
    app.shell.render_requests.request(.footer);
    try std.testing.expect(try R.flush_frame(&app));
    try std.testing.expect(app.render.footer.warning.active);
    try std.testing.expectEqual(@as(?i64, started), app.render.footer.warning.visible_since_ms);
    try std.testing.expectEqual(@as(i64, 4000), app.render.footer.warning.remaining_visible_ms);
    try std.testing.expectEqual(@as(?i64, started + 4000), app.render.footer.warning.expiryDeadlineMs());
    try std.testing.expectEqual(@as(usize, 1), app.acknowledgements);
    const visible = try app.screen_text();
    defer app.alloc.free(visible);
    try std.testing.expect(std.mem.find(u8, visible, i18n.permissions.text(.en, .full_access_status_detail)) != null);

    // Advance the existing visible interval to its expiry without sleeping or
    // calling Footer's clock-only helpers: the next real frame must expire it.
    app.render.footer.warning.visible_since_ms = @import("../core/app/full_access_warning.zig").monotonicMillis() - 4000;
    app.shell.render_requests.request(.footer);
    try std.testing.expect(try R.flush_frame(&app));
    try std.testing.expect(!app.render.footer.warning.active);
    try std.testing.expectEqual(@as(usize, 1), app.acknowledgements);
    const expired = try app.screen_text();
    defer app.alloc.free(expired);
    try std.testing.expect(std.mem.find(u8, expired, i18n.permissions.text(.en, .full_access_status_detail)) == null);
}

test "daemon flush frame first zh welcome commits localized text before attach" {
    var app = try FrameAckTestApp.init();
    defer app.deinit();
    const R = Runtime(FrameAckTestApp);
    app.locale = .zh;
    app.shell.locale = .zh;
    app.input_runtime.locale = .zh;
    app.terminal.locale = .zh;
    app.attached = false;
    app.connection_state = .connecting;
    try R.present_launch_header(&app);
    try std.testing.expectEqual(@as(u64, 0), try app.shell.stdout_file.length(std.testing.io));
    app.shell.render_requests.request(.first_frame);
    try std.testing.expect(try R.flush_frame(&app));
    const visible = try app.screen_text();
    defer app.alloc.free(visible);
    try std.testing.expect(std.mem.find(u8, visible, "reirin " ++ @import("build_options").version) != null);
    try std.testing.expect(std.mem.find(u8, visible, "在下方输入请求即可开始。") != null);
    try std.testing.expect(std.mem.find(u8, visible, "Type a request below to get started.") == null);
    const bytes = try app.terminal_bytes();
    defer app.alloc.free(bytes);
    try std.testing.expect(bytes.len > 0);
    try std.testing.expectEqual(@as(usize, 0), app.acknowledgements);
}

test "daemon projection typed cancelled notice uses canonical summary once" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"cancelled-turn-1","kind":"notice","code":"cancelled","level":"cancel","text":"localized host cancellation"}]}
    );
    try Runtime(ProjectionTestApp).sync(&app);
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items.len);
    const raw = app.shell.entries.items[0].raw_bytes;
    try std.testing.expectEqual(.turn_cancellation, raw.class);
    try std.testing.expect(std.mem.find(u8, raw.bytes, "■") != null);
    try std.testing.expect(std.mem.find(u8, raw.bytes, "Cancelled") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, raw.bytes, "What can reirin do differently?"));
    try std.testing.expect(std.mem.find(u8, raw.bytes, "cancelled:") == null);
}

test "daemon projection cancelled command settles once across worker unwind rebuild and detail" {
    const host_transcript = @import("../core/host/transcript.zig");
    const Project = struct {
        fn sync(app: *ProjectionTestApp, model: *host_transcript.TranscriptModel) !void {
            var arena = std.heap.ArenaAllocator.init(app.alloc);
            defer arena.deinit();
            const value = try @import("../core/host/snapshot_value.zig").borrow(arena.allocator(), .{ .blocks = model.blocks.items }, .{});
            const bytes = try @import("../core/host/encode.zig").snapshot(app.alloc, value, .en);
            defer app.alloc.free(bytes);
            try app.set_snapshot(bytes);
            try Runtime(ProjectionTestApp).sync(app);
        }

        fn expectOneCancellation(runtime: *const transcript_runtime.TranscriptRuntime) !void {
            var count: usize = 0;
            for (runtime.entries.items) |entry| {
                if (entry != .raw_bytes) continue;
                const raw = entry.raw_bytes;
                // Cancellation can occupy the tool row or a separate turn notice.
                if (raw.class == .turn_cancellation) {
                    count += 1;
                } else if (raw.class == .tool_status) {
                    if (runtime.toolDetailForEntry(raw.id)) |detail| {
                        if (detail.outcome == .cancelled) count += 1;
                    }
                }
            }
            try std.testing.expectEqual(@as(usize, 1), count);
        }
    };
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const alloc = app.alloc;
    const R = Runtime(ProjectionTestApp);
    var model = host_transcript.TranscriptModel.init(alloc);
    defer model.deinit();
    try model.apply(.{ .begin_prompt = .{ .text = @constCast("run the held command") } });
    const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "held-command" };
    try model.apply(.{ .tool_lifecycle = .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"sh held.sh\"}",
    } } });
    try Project.sync(&app, &model);
    try model.cancelTurn(1);
    try Project.sync(&app, &model);
    try std.testing.expectEqual(@as(usize, 1), app.shell.activeToolActivityCount());
    try Project.expectOneCancellation(&app.shell);
    try model.apply(.{ .tool_lifecycle = .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .cancelled, .summary = "Cancelled sh held.sh" },
        .result = "cancelled result",
        .result_memory = .{ .terminal_action_presentation = .{ .returned = .cancelled } },
    } } });
    try std.testing.expectEqualStrings("failed", model.blocks.items[1].status.?);
    try std.testing.expectEqualStrings("cancelled", model.blocks.items[1].outcome.?);
    try Project.sync(&app, &model);
    try std.testing.expectEqual(@as(usize, 0), app.shell.activeToolActivityCount());
    for (0..2) |phase| {
        if (phase == 1) {
            app.render.rebuild_pending = true;
            try R.sync(&app);
        }
        var source = try app.shell.prepareTranscriptSource(alloc, null);
        defer source.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, source.bytes, "Cancelled") != null);
        try std.testing.expect(std.mem.find(u8, source.bytes, "sh held.sh") != null);
        try std.testing.expect(std.mem.find(u8, source.bytes, "1 failed") == null);
        try Project.expectOneCancellation(&app.shell);
        try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, app.shell.tool_details.items[0].outcome.?);
    }
    const view = try R.build_agent_view(&app, array(field(app.snapshot().?, "blocks")), null, .{ .title = "cancelled command", .running = false, .state = .cancelled });
    defer view.destroy();
    try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, view.runtime.tool_details.items[0].outcome.?);
    var detail = try view.runtime.prepareTranscriptSource(alloc, null);
    defer detail.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, detail.bytes, "Cancelled") != null);
    try std.testing.expect(std.mem.find(u8, detail.bytes, "sh held.sh") != null);
    try Project.expectOneCancellation(&view.runtime);
}

test "daemon projection typed notice visibility keeps full only out of inline and in detail" {
    const transcript_blocks = render_engine.transcript_blocks;
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"assembly","kind":"notice","code":"session_assembly","level":"info","text":"HIDDEN_ASSEMBLY","visibility":"full_only"},{"block_id":"plain","kind":"notice","code":"system","level":"info","text":"VISIBLE_PLAIN"}]}
    );
    const blocks = array(field(app.snapshot().?, "blocks"));
    const plain_full_only = try std.json.parseFromSlice(Value, app.alloc,
        \\{"block_id":"plain","kind":"notice","code":"system","level":"info","text":"VISIBLE_PLAIN","visibility":"full_only"}
    , .{});
    defer plain_full_only.deinit();
    try std.testing.expect(fingerprint(blocks[1], .notice) != fingerprint(plain_full_only.value, .notice));
    try Runtime(ProjectionTestApp).sync(&app);
    try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.shell.full_detail_records.items.len);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, app.shell.full_detail_records.items[0].notice.visibility);
    try std.testing.expectEqual(@as(?u32, null), app.render.blocks.get("assembly").?.entry_id);
    try std.testing.expectEqual(types.NoticeVisibility.compact_and_full, app.shell.entries.items[0].semantic_notice.visibility);
    try std.testing.expect(transcript_blocks.isEntryVisibleInCompactPresentation(app.shell.entries.items[0]));
    try std.testing.expect(std.mem.find(u8, app.shell.transcript.items, "HIDDEN_ASSEMBLY") == null);

    var projection = try resume_projection.ResumeProjection.initEmpty(app.alloc, &app.shell, 0, 1);
    defer projection.deinit();
    var cursor: Runtime(ProjectionTestApp).DetailCursor = .{ .app = &app, .projection = &projection, .session_id = "session" };
    defer cursor.deinit();
    for (blocks) |block| try cursor.project(block);
    try std.testing.expectEqual(@as(usize, 2), projection.runtime.entries.items.len);
    const detail = projection.runtime.entries.items[0].semantic_notice;
    try std.testing.expectEqual(types.NoticeVisibility.full_only, detail.visibility);
    try std.testing.expectEqualStrings("HIDDEN_ASSEMBLY", detail.body.literal);
}

test "daemon projection places a late full detail record at its event time" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"reply","kind":"assistant","turn_id":"turn-1","text":"FINAL_REPLY","streaming":false}]}
    );
    try R.sync(&app);
    try app.drain();
    const reply_time = app.shell.entries.items[0].timestampMs().?;
    const earlier = reply_time - 60_000;
    const later = reply_time + 60_000;
    const snapshot = try std.fmt.allocPrint(app.alloc,
        \\{{"blocks":[{{"block_id":"reply","kind":"assistant","turn_id":"turn-1","text":"FINAL_REPLY","streaming":false}},{{"block_id":"later","kind":"notice","code":"network","text":"LATER_RECORD","visibility":"full_only","created_at_ms":{d}}},{{"block_id":"earlier","kind":"notice","code":"network","text":"EARLIER_RECORD","visibility":"full_only","created_at_ms":{d}}}]}}
    , .{ later, earlier });
    defer app.alloc.free(snapshot);
    try app.set_snapshot(snapshot);
    try R.sync(&app);
    try app.shell.prewarmFullTranscriptPage(null, null);
    const task = app.shell.full_transcript_page_load.task orelse return error.TestUnexpectedResult;
    const entries = task.source.entries.items;
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expect(entries[0] == .semantic_notice);
    try std.testing.expectEqualStrings("EARLIER_RECORD", entries[0].semantic_notice.body.literal);
    try std.testing.expectEqual(earlier, entries[0].timestampMs().?);
    try std.testing.expect(entries[1] == .assistant_turn);
    try std.testing.expect(entries[2] == .semantic_notice);
    try std.testing.expectEqualStrings("LATER_RECORD", entries[2].semantic_notice.body.literal);
}

test "daemon transient notice event honors full only visibility and defaults inline" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    try app.event(
        \\{"type":"notice","code":"session_assembly","level":"info","text":"HIDDEN_EVENT","visibility":"full_only"}
    );
    try app.event(
        \\{"type":"notice","code":"system","level":"info","text":"VISIBLE_EVENT"}
    );
    try std.testing.expectEqual(@as(usize, 2), app.render.notices.items.len);
    try std.testing.expect(!app.render.notices.items[0].inline_visible);
    try std.testing.expect(app.render.notices.items[1].inline_visible);
    try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.shell.full_detail_records.items.len);
    const hidden = app.shell.full_detail_records.items[0].notice;
    try std.testing.expectEqual(types.NoticeVisibility.full_only, hidden.visibility);
    try std.testing.expectEqualStrings("HIDDEN_EVENT", hidden.body.literal);
    try std.testing.expectEqual(types.NoticeVisibility.compact_and_full, app.shell.entries.items[0].semantic_notice.visibility);
    try std.testing.expect(std.mem.find(u8, app.shell.transcript.items, "HIDDEN_EVENT") == null);
}

test "daemon theme facts own query writes and log each request failure and settlement once" {
    const test_env = @import("../core/shared/test_env.zig");
    var app = try FrameAckTestApp.init();
    defer app.deinit();
    const R = Runtime(FrameAckTestApp);
    const trace_path = try test_env.dirJoinPath(app.alloc, app.tmp.dir, "theme.jsonl");
    defer app.alloc.free(trace_path);
    const consent = telemetry.overrideConsentForTest(.{ .enabled = false });
    defer consent.restore();
    const debug = telemetry.overrideDebugForTest(.{ .log_level = .debug, .log_scopes = "theme", .telemetry_log = trace_path });
    defer debug.restore();
    ui_render.initTheme(false, null);
    defer ui_render.initTheme(false, null);

    // The production query writer targets the app's terminal sink.
    const monitor = &app.terminal_input_runtime.terminal_theme_monitor;
    monitor.start();
    const now_ms: i64 = 1_000_000;
    for ("\x1b[?997;2n") |byte| _ = monitor.feed(byte, now_ms);
    try R.collect_theme_facts(&app);
    try R.collect_theme_facts(&app);
    try std.testing.expect(monitor.ownsInput());
    for ("\x1b[?1;2c") |byte| _ = monitor.feed(byte, now_ms);
    try R.collect_theme_facts(&app);
    try R.collect_theme_facts(&app);
    for ("\x1b]11;rgb:0000/0000/0000\x1b\\\x1b[?1;2c") |byte| _ = monitor.feed(byte, now_ms);
    try R.collect_theme_facts(&app);
    try R.collect_theme_facts(&app);
    try std.testing.expect(!monitor.ownsInput());

    // A real failed write settles fallback once and never retries the query.
    for ("\x1b[?997;1n") |byte| _ = monitor.feed(byte, now_ms + 1);
    const sink = app.shell.stdout_file;
    const read_only = try app.tmp.dir.openFile(std.testing.io, "frame-terminal", .{});
    app.shell.stdout_file = read_only;
    try R.collect_theme_facts(&app);
    app.shell.stdout_file = sink;
    read_only.close(std.testing.io);
    try std.testing.expect(!monitor.ownsInput());
    try R.collect_theme_facts(&app);
    try R.collect_theme_facts(&app);
    try std.testing.expect(monitor.takeSettledUpdate() == null);

    const bytes = try app.terminal_bytes();
    defer app.alloc.free(bytes);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, "\x1b[c"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b]11;?\x1b\\"));
    telemetry.flush();
    const logs = try app.tmp.dir.readFileAlloc(std.testing.io, "theme.jsonl", app.alloc, .limited(64 * 1024));
    defer app.alloc.free(logs);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, logs, "theme_query_requested kind=response_fence"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, logs, "theme_query_requested kind=background"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, logs, "theme_query_failed kind=response_fence err="));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, logs, "theme_update_settled light=false rgb=terminal"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, logs, "theme_update_settled light=false rgb=fallback"));
    const input_source = @embedFile("daemon_input.zig");
    try std.testing.expect(std.mem.find(u8, input_source, "takeQueryRequest") == null);
    try std.testing.expect(std.mem.find(u8, input_source, "takeSettledUpdate") == null);
}

test "daemon tool folding reuses shared mixed summary and releases settled root pins" {
    const alloc = std.testing.allocator;
    const TestApp = struct {
        alloc: Allocator,
        shell: transcript_runtime.TranscriptRuntime,
        render: State = .{},
        pacer: assistant_pacer.AssistantPacer = .{},
        metrics: types.Metrics = .{},
        locale: i18n.Locale = .en,

        pub fn session_id(_: *@This()) ?[]const u8 {
            return "session";
        }

        pub fn snapshot(_: *@This()) ?Value {
            return null;
        }
    };
    var app: TestApp = .{ .alloc = alloc, .shell = .{ .stdout_file = std.Io.File.stdout(), .layout = .{ .cols = 120, .rows = 40, .content_bottom = 36, .divider_top_row = 37, .input_row = 38, .divider_bottom_row = 39, .hint_row = 40 } } };
    defer app.shell.deinit(alloc);
    defer app.render.deinit(alloc);
    defer app.pacer.deinit(alloc);
    const R = Runtime(TestApp);
    var parsed = try std.json.parseFromSlice(Value, alloc,
        \\{"blocks":[{"block_id":"r1","turn_id":"root","tool_call_id":"r1","name":"read_file","tool_kind":"read","status":"completed","created_at_ms":1000,"duration_ms":10,"presentation":{"title":"Read","summary":"first.txt","activity_kind":"read"}},{"block_id":"r2","turn_id":"root","tool_call_id":"r2","name":"read_file","tool_kind":"read","status":"completed","created_at_ms":1010,"duration_ms":10,"presentation":{"title":"Read","summary":"second.txt","activity_kind":"read"}},{"block_id":"w","turn_id":"root","tool_call_id":"w","name":"write_file","tool_kind":"edit","status":"completed","created_at_ms":1020,"duration_ms":10,"presentation":{"title":"Wrote","summary":"written.txt","activity_kind":"write"}},{"block_id":"f","turn_id":"root","tool_call_id":"f","name":"shell","tool_kind":"execute","status":"failed","created_at_ms":1030,"duration_ms":10,"presentation":{"title":"Exited 7","summary":"exit 7","command":"exit 7","terminal_action":"run","activity_kind":"command","process":{"kind":"exit_code","code":7}}},{"block_id":"held","turn_id":"root","tool_call_id":"held","name":"shell","tool_kind":"execute","status":"in_progress","created_at_ms":1040,"presentation":{"title":"Running","summary":"sh held.sh","command":"sh held.sh","terminal_action":"run","activity_kind":"command"}}]}
    , .{});
    defer parsed.deinit();
    const blocks = array(field(parsed.value, "blocks"));
    var states: [5]BlockState = @splat(.{ .kind = .tool });
    for (blocks, &states) |block, *state| try R.project_tool(&app, state, block);
    var source = try app.shell.prepareTranscriptSource(alloc, null);
    defer source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, source.bytes, "Read 2 files, edited 1 file") != null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "1 failed") != null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "Read first.txt") == null);
    try std.testing.expect(std.mem.find(u8, source.bytes, "Running sh held.sh") == null);
    try std.testing.expectEqual(types.ToolActivityKind.write, app.shell.toolDetailForEntry(states[2].entry_id.?).?.activity_kind.?);
    try std.testing.expectEqual(types.CommandProcessPresentation{ .exit_code = 7 }, app.shell.toolDetailForEntry(states[3].entry_id.?).?.command_process_presentation.?);

    var settled = try std.json.parseFromSlice(Value, alloc,
        \\{"block_id":"held","turn_id":"root","tool_call_id":"held","name":"shell","tool_kind":"execute","status":"completed","created_at_ms":1040,"duration_ms":2000,"presentation":{"title":"Ran","summary":"sh held.sh","command":"sh held.sh","terminal_action":"run","activity_kind":"command","process":{"kind":"exit_code","code":0}}}
    , .{});
    defer settled.deinit();
    try R.project_tool(&app, &states[4], settled.value);
    var finished = try std.json.parseFromSlice(Value, alloc, "{\"turn_id\":\"root\",\"outcome\":\"completed\"}", .{});
    defer finished.deinit();
    try R.finish_tool_turn(&app, finished.value);
    try std.testing.expectEqual(@as(usize, 0), app.shell.activeToolActivityCount());
    for (states) |state| try std.testing.expect(!app.shell.isLifecyclePinned(state.entry_id.?));
    var completed = try app.shell.prepareTranscriptSource(alloc, null);
    defer completed.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, completed.bytes, "Read 2 files, edited 1 file, ran 2 commands") != null);
    try std.testing.expect(std.mem.find(u8, completed.bytes, "1 failed") != null);

    // The same shared projector owns the canonical reads-only batch.
    app.shell.clearTranscript(alloc);
    var reads = try std.json.parseFromSlice(Value, alloc,
        \\[{"block_id":"a","turn_id":"reads","tool_call_id":"a","name":"read_file","status":"completed","created_at_ms":2000,"duration_ms":10,"presentation":{"title":"Read","summary":"a.txt","activity_kind":"read"}},{"block_id":"b","turn_id":"reads","tool_call_id":"b","name":"read_file","status":"completed","created_at_ms":2010,"duration_ms":10,"presentation":{"title":"Read","summary":"b.txt","activity_kind":"read"}},{"block_id":"c","turn_id":"reads","tool_call_id":"c","name":"read_file","status":"completed","created_at_ms":2020,"duration_ms":10,"presentation":{"title":"Read","summary":"c.txt","activity_kind":"read"}}]
    , .{});
    defer reads.deinit();
    var read_states: [3]BlockState = @splat(.{ .kind = .tool });
    for (reads.value.array.items, &read_states) |block, *state| try R.project_tool(&app, state, block);
    var read_source = try app.shell.prepareTranscriptSource(alloc, null);
    defer read_source.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, read_source.bytes, "Read 3 files") != null);

    // A background admission settles the parent call, not the child's work.
    app.shell.clearTranscript(alloc);
    var child = try std.json.parseFromSlice(Value, alloc,
        \\{"block_id":"delegate","turn_id":"delegation","tool_call_id":"delegate","name":"subagent","status":"completed","created_at_ms":3000,"duration_ms":200,"presentation":{"title":"reviewer","summary":"Inspect fixture  started in background","activity_kind":"subagent","subagent":{"name":"reviewer","action":"message","outcome":"background"}}}
    , .{});
    defer child.deinit();
    var child_state: BlockState = .{ .kind = .tool };
    try R.project_tool(&app, &child_state, child.value);
    var child_finish = try std.json.parseFromSlice(Value, alloc, "{\"turn_id\":\"delegation\",\"outcome\":\"completed\"}", .{});
    defer child_finish.deinit();
    try R.finish_tool_turn(&app, child_finish.value);
    var child_source = try app.shell.prepareTranscriptSource(alloc, null);
    defer child_source.deinit(alloc);
    // A batch under a second shows no wall time.
    try std.testing.expect(std.mem.find(u8, child_source.bytes, "Delegated to 1 agent") != null);
    try std.testing.expect(std.mem.find(u8, child_source.bytes, "0.2s") == null);
    try std.testing.expectEqual(@as(usize, 0), app.shell.activeToolActivityCount());
    try std.testing.expect(!app.shell.isLifecyclePinned(child_state.entry_id.?));
}

test "daemon projection interrupted attempt drains Markdown and starts replacement separately once" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"partial","kind":"assistant","text":"Partial output before EOF.","streaming":true}]}
    );
    try R.sync(&app);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"partial","kind":"assistant","text":"Partial output before EOF.\n\n[Response interrupted. Restarting.]\n\n","streaming":false,"attempt_interrupted":true},{"block_id":"replacement","kind":"assistant","text":"A complete replacement response.","streaming":false}]}
    );
    try R.sync(&app);
    try app.drain();
    try std.testing.expectEqual(@as(usize, 2), app.shell.entries.items.len);
    const partial = app.shell.entries.items[0];
    const replacement = app.shell.entries.items[1];
    try std.testing.expect(partial == .assistant_turn);
    try std.testing.expect(replacement == .assistant_turn);
    // Main keeps one reply: the replacement continues without a second `●`.
    try std.testing.expect(!partial.assistant_turn.continues_message);
    try std.testing.expect(replacement.assistant_turn.continues_message);
    try std.testing.expectEqualStrings("Partial output before EOF.\n\n[Response interrupted. Restarting.]", std.mem.trim(u8, partial.assistant_turn.segments.text.items, "\n"));
    try std.testing.expectEqualStrings("A complete replacement response.", std.mem.trim(u8, replacement.assistant_turn.segments.text.items, "\n"));
    try std.testing.expectEqual(@as(?u32, partial.id()), app.render.blocks.get("partial").?.entry_id);
    try std.testing.expectEqual(@as(?u32, replacement.id()), app.render.blocks.get("replacement").?.entry_id);
    const next_id = app.shell.next_entry_id;
    for (0..3) |_| {
        try R.sync(&app);
        try app.drain();
        try std.testing.expectEqual(next_id, app.shell.next_entry_id);
        try std.testing.expectEqual(@as(usize, 2), app.shell.entries.items.len);
        try std.testing.expect(!app.pacer.hasPending());
    }
}

test "daemon command reflow preserves host process failure labels" {
    const alloc = std.testing.allocator;
    var failed = try std.json.parseFromSlice(Value, alloc, "{\"presentation\":{\"title\":\"Exited 7\",\"terminal_action\":\"run\",\"command\":\"exit 7\",\"process\":{\"kind\":\"exit_code\",\"code\":7}}}", .{});
    defer failed.deinit();
    try std.testing.expect(tool_reflow_command(failed.value) == null);
    var succeeded = try std.json.parseFromSlice(Value, alloc, "{\"presentation\":{\"title\":\"Ran\",\"terminal_action\":\"run\",\"command\":\"printf ok\",\"process\":{\"kind\":\"exit_code\",\"code\":0}}}", .{});
    defer succeeded.deinit();
    try std.testing.expectEqualStrings("printf ok", tool_reflow_command(succeeded.value).?);
}

test "daemon flush frame commits immutable pending intent at the composer row before admission" {
    var app = try FrameAckTestApp.init();
    defer app.deinit();
    const R = Runtime(FrameAckTestApp);
    const prompt = "PENDING_PROMPT_ADOPTION_SENTINEL";
    try R.present_launch_header(&app);
    try app.input_runtime.edit_state.setText(app.alloc, prompt);
    app.shell.render_requests.request(.first_frame);
    try std.testing.expect(try R.flush_frame(&app));
    const before = try app.screen_text();
    defer app.alloc.free(before);
    const original = std.mem.find(u8, before, prompt) orelse return error.MissingComposerPrompt;
    const composer = app.shell.footer_viewport.geometry;
    try std.testing.expectEqual(@as(usize, composer.input_base), std.mem.count(u8, before[0..original], "\n") + 1);
    const entries = app.shell.entries.items.len;
    try app.intents.queue.ensureUnusedCapacity(app.alloc, 1);
    const draft = try std.json.parseFromSlice(Value, app.alloc,
        \\{"text":"PENDING_PROMPT_ADOPTION_SENTINEL","attachments":[],"skills":[]}
    , .{ .allocate = .alloc_always });
    app.intents.queue.appendAssumeCapacity(.{ .submission = .{ .id = 41, .mode = .prompt, .draft = draft, .edit_generation = 0 } });
    try app.input_runtime.edit_state.setText(app.alloc, "newer draft remains editable");
    app.shell.render_requests.request(.footer);
    try app.input_pipe[1].writeStreamingAll(std.testing.io, "x");
    try std.testing.expect(!(try R.flush_frame(&app)));
    try std.testing.expectEqual(@as(?u64, null), app.render.pending_submission_frame_id);
    var input: [1]u8 = undefined;
    _ = try app.terminal.read(&input);
    try std.testing.expect(try R.flush_frame(&app));
    try std.testing.expectEqual(@as(?u64, 41), app.render.pending_submission_frame_id);
    try std.testing.expectEqual(entries, app.shell.entries.items.len);
    const pending = try app.screen_text();
    defer app.alloc.free(pending);
    const offset = std.mem.find(u8, pending, prompt) orelse return error.MissingPendingPrompt;
    // The pending card takes the transcript row that the composer hairline
    // previously occupied, one row above the editable text.
    try std.testing.expectEqual(@as(usize, composer.top_divider), std.mem.count(u8, pending[0..offset], "\n") + 1);
    try std.testing.expectEqualStrings("newer draft remains editable", app.input_runtime.edit_state.input.items);
}

test "daemon pending prompt at a short terminal scrolls the launch header out once" {
    var app = try FrameAckTestApp.init();
    defer app.deinit();
    const R = Runtime(FrameAckTestApp);
    app.shell.layout = .{ .rows = 8, .cols = 80, .content_bottom = 4, .divider_top_row = 5, .input_row = 6, .divider_bottom_row = 7, .hint_row = 8 };
    app.shell.disableShadowVt();
    try app.shell.enableShadowVt(app.alloc);
    const title = "reirin " ++ @import("build_options").version;
    const invitation = i18n.composer.text(.en, .welcome_action);
    try R.present_launch_header(&app);
    app.shell.render_requests.request(.first_frame);
    try std.testing.expect(try R.flush_frame(&app));
    const initial = try app.screen_text();
    defer app.alloc.free(initial);
    try std.testing.expect(std.mem.find(u8, initial, title) != null);
    try std.testing.expect(std.mem.find(u8, initial, invitation) != null);
    // Leave room to show both welcome lines in the first frame, then add
    // enough transcript content for the pending-card frame to displace them.
    try R.recording_notice(&app, "/tmp/t.tape", true);
    try app.intents.queue.ensureUnusedCapacity(app.alloc, 1);
    const draft = try std.json.parseFromSlice(Value, app.alloc,
        \\{"text":"go LONG15 TAG=h","attachments":[],"skills":[]}
    , .{ .allocate = .alloc_always });
    app.intents.queue.appendAssumeCapacity(.{ .submission = .{ .id = 1, .mode = .prompt, .draft = draft, .edit_generation = 0 } });
    for (0..2) |_| {
        app.shell.render_requests.request(.transcript);
        app.shell.render_requests.request(.footer);
        try std.testing.expect(try R.flush_frame(&app));
    }
    try std.testing.expectEqual(@as(?u64, 1), app.render.pending_submission_frame_id);
    const pending_screen = try app.screen_text();
    defer app.alloc.free(pending_screen);
    try std.testing.expect(std.mem.find(u8, pending_screen, title) == null);
    try std.testing.expect(std.mem.find(u8, pending_screen, invitation) == null);
    // The host admits the prompt before its user block arrives.
    var admitted = app.intents.queue.pop().?;
    admitted.submission.draft.deinit();
    app.shell.render_requests.request(.transcript);
    app.shell.render_requests.request(.footer);
    try std.testing.expect(try R.flush_frame(&app));
    // A header repainted after the pending card scrolled it away would be
    // scrolled into native history a second time.
    const bytes = try app.terminal_bytes();
    defer app.alloc.free(bytes);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, title));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, invitation));
}

test "daemon settled marker schedules its resting frame after root traffic stops" {
    var requests: render_request.RenderRequestState = .{ .motion_level = .full, .motion_deadline = .{ .tweens_ms = 1033 } };
    var schedule: event_loop.WakeSchedule = .{};
    schedule_presentation_wake(&requests, &schedule, 1000, 10_000);
    try std.testing.expectEqual(@as(i32, 33), schedule.timeoutMs());
    try std.testing.expect(!requests.hasReason(.animation));
    schedule = .{};
    schedule_presentation_wake(&requests, &schedule, 1033, 10_033);
    try std.testing.expect(schedule.immediate);
    try std.testing.expect(requests.hasReason(.animation));
    var attempt = (try requests.beginAttempt()).?;
    attempt.commit(.{ .sample = .{ .now_ms = 1033 } });
    schedule = .{};
    schedule_presentation_wake(&requests, &schedule, 2000, 11_000);
    try std.testing.expectEqual(@as(i32, -1), schedule.timeoutMs());
    try std.testing.expect(!requests.hasReason(.animation));
}

test "daemon terminal summary waits for paced answer without forcing a boundary flush" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"answer","kind":"assistant","turn_id":"root","text":"PACED_TERMINAL_ANSWER","streaming":false},{"block_id":"summary","kind":"turn_summary","turn_id":"root","elapsed_ms":1000,"usage":{}},{"block_id":"after","kind":"notice","code":"after","level":"info","text":"AFTER_SUMMARY"}]}
    );
    try R.project_incremental(&app, array(field(app.snapshot().?, "blocks")), 0);
    try std.testing.expect(app.pacer.hasPending());
    try std.testing.expect(app.render.deferred_terminal_blocks);
    try std.testing.expectEqual(@as(usize, 1), app.render.deferred_block_index);
    try std.testing.expect(!app.render.blocks.contains("summary"));
    try std.testing.expect(!app.render.blocks.contains("after"));
    try std.testing.expect(std.mem.find(u8, app.shell.transcript.items, "PACED_TERMINAL_ANSWER") == null);
    try app.drain();
    try std.testing.expect(!app.pacer.hasPending());
    try std.testing.expect(!app.render.deferred_terminal_blocks);
    try std.testing.expect(app.render.blocks.get("summary").?.projected);
    const answer = std.mem.find(u8, app.shell.transcript.items, "PACED_TERMINAL_ANSWER").?;
    const after = std.mem.find(u8, app.shell.transcript.items, "AFTER_SUMMARY").?;
    try std.testing.expect(answer < after);
    const entries = app.shell.entries.items.len;
    try app.drain();
    try std.testing.expectEqual(entries, app.shell.entries.items.len);
}

test "daemon terminal summary stays held until the answer tail has painted" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"answer","kind":"assistant","turn_id":"root","text":"PAINT_FIRST_ANSWER","streaming":false},{"block_id":"summary","kind":"turn_summary","turn_id":"root","elapsed_ms":1000,"usage":{}},{"block_id":"report","kind":"notice","code":"plan_report","level":"info","text":"TALL_REPORT"}]}
    );
    try R.project_incremental(&app, array(field(app.snapshot().?, "blocks")), 0);
    try app.pacer.tick(app.alloc, 0, R.pacer_callbacks(&app));
    try std.testing.expect(!app.pacer.hasPending());
    try std.testing.expect(app.render.assistant_bytes_unpainted);
    // The pacer has emitted the tail, but no frame has shown it yet.
    try R.resume_terminal_blocks(&app);
    try std.testing.expect(app.render.deferred_terminal_blocks);
    try std.testing.expect(!app.render.blocks.contains("report"));
    app.render.assistant_bytes_unpainted = false;
    try R.resume_terminal_blocks(&app);
    try std.testing.expect(!app.render.deferred_terminal_blocks);
    try std.testing.expect(app.render.blocks.get("report").?.projected);
}

test "daemon terminal summary waits for the idle status that removes the activity row" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    try app.set_snapshot(
        \\{"status":{"phase":"thinking"},"blocks":[{"block_id":"answer","kind":"assistant","turn_id":"root","text":"SETTLED_ANSWER","streaming":false}]}
    );
    try R.project_incremental(&app, array(field(app.snapshot().?, "blocks")), 0);
    try app.drain();
    app.render.assistant_bytes_unpainted = false;
    try app.set_snapshot(
        \\{"status":{"phase":"thinking"},"blocks":[{"block_id":"answer","kind":"assistant","turn_id":"root","text":"SETTLED_ANSWER","streaming":false},{"block_id":"summary","kind":"turn_summary","turn_id":"root","elapsed_ms":1000,"usage":{}}]}
    );
    try R.project_incremental(&app, array(field(app.snapshot().?, "blocks")), 0);
    try std.testing.expect(!app.render.blocks.contains("summary"));
    try app.set_snapshot(
        \\{"status":{"phase":"idle"},"blocks":[{"block_id":"answer","kind":"assistant","turn_id":"root","text":"SETTLED_ANSWER","streaming":false},{"block_id":"summary","kind":"turn_summary","turn_id":"root","elapsed_ms":1000,"usage":{}}]}
    );
    try R.project_incremental(&app, array(field(app.snapshot().?, "blocks")), 0);
    try std.testing.expect(app.render.blocks.get("summary").?.projected);
}

test "daemon attach during a running turn paints every completed turn before the live one" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    try app.set_snapshot(
        \\{"status":{"phase":"thinking"},"blocks":[{"block_id":"u1","kind":"user","turn_id":"1","text":"FIRST"},{"block_id":"a1","kind":"assistant","turn_id":"1","text":"ONE","streaming":false},{"block_id":"s1","kind":"turn_summary","turn_id":"1","elapsed_ms":1000,"usage":{}},{"block_id":"u2","kind":"user","turn_id":"2","text":"SECOND"},{"block_id":"a2","kind":"assistant","turn_id":"2","text":"TWO","streaming":false},{"block_id":"s2","kind":"turn_summary","turn_id":"2","elapsed_ms":1000,"usage":{}},{"block_id":"u3","kind":"user","turn_id":"3","text":"LIVE"}]}
    );
    // Attach paints the history in passes, like the live client: each
    // pass stops at a summary until the answer above it has painted.
    for (0..3) |_| {
        try R.project_incremental(&app, array(field(app.snapshot().?, "blocks")), 0);
        try app.drain();
        app.render.assistant_bytes_unpainted = false;
    }
    for ([_][]const u8{ "u1", "a1", "s1", "u2", "a2", "s2", "u3" }) |id| {
        try std.testing.expect(app.render.blocks.get(id).?.projected);
    }
}

test "daemon wire presentation group keeps host anchor and local lifecycle root" {
    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, "{\"turn_id\":\"opaque-root\",\"presentation_group_id\":{\"turn_id\":991,\"anchor_step_id\":17}}", .{});
    defer parsed.deinit();
    const group = wire_presentation_group(parsed.value, .{ .turn_id = 3, .call_id = "call" }).?;
    try std.testing.expectEqual(@as(u64, 3), group.turn_id);
    try std.testing.expectEqual(@as(u64, 17), group.anchor_step_id);
    try std.testing.expect(wire_presentation_group(.null, .{ .turn_id = 3, .call_id = "call" }) == null);
}

test "daemon command live delta reaches retention before bounded snapshot sync" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"command","kind":"command_output","turn_id":"root","tool_call_id":"call","command":"cat output.txt","cwd":"/workspace","output":"","streaming":true}]}
    );
    try R.sync(&app);
    const prefix = "LIVE_PREFIX_MUST_REACH_TUI\n";
    const tail = "TAIL_ONLY\n";
    const snapshot = try std.fmt.allocPrint(app.alloc, "{{\"blocks\":[{{\"block_id\":\"command\",\"kind\":\"command_output\",\"turn_id\":\"root\",\"tool_call_id\":\"call\",\"command\":\"cat output.txt\",\"cwd\":\"/workspace\",\"output\":\"TAIL_ONLY\\n\",\"elided_bytes\":{d},\"streaming\":true}}]}}", .{prefix.len});
    defer app.alloc.free(snapshot);
    try app.set_snapshot(snapshot);
    try app.event(
        \\{"type":"block_text_delta","block_id":"command","field":"output","delta":"LIVE_PREFIX_MUST_REACH_TUI\nTAIL_ONLY\n","stream":"stderr"}
    );
    var projection = try app.shell.buildFullTranscriptProjection(app.alloc, null);
    defer projection.deinit(app.alloc);
    const rendered = try full_transcript_screen.renderProjectionViewportSourceInterruptible(app.alloc, &projection, null, 80, 64, 0, null);
    defer app.alloc.free(rendered);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "LIVE_PREFIX_MUST_REACH_TUI"));
    try std.testing.expectEqual(@as(usize, 1), app.shell.command_output_blocks.items.len);
    try std.testing.expectEqualStrings("LIVE_PREFIX_MUST_REACH_TUI", app.shell.command_output_blocks.items[0].lines.items[0].text);
    try std.testing.expectEqual(.stderr, app.shell.command_output_blocks.items[0].lines.items[0].stream);
    const entries = app.shell.entries.items.len;
    for (0..3) |_| try R.sync(&app);
    try std.testing.expectEqual(entries, app.shell.entries.items.len);
    try std.testing.expectEqual(@as(u64, prefix.len + tail.len), app.render.blocks.get("command").?.command_offset);
    try std.testing.expectEqual(@as(usize, 2), app.shell.command_output_blocks.items[0].lines.items.len);
}

test "daemon command snapshot and detail prepend localized byte elision once" {
    inline for (.{ i18n.Locale.en, .zh, .ja }) |locale| {
        var app = try ProjectionTestApp.init();
        defer app.deinit();
        app.locale = locale;
        const R = Runtime(ProjectionTestApp);
        try app.set_snapshot(
            \\{"blocks":[{"block_id":"command","kind":"command_output","command":"cat output.txt","cwd":"/workspace","output":"KEPT_COMMAND_TAIL\n","elided_bytes":123,"streaming":false}]}
        );
        try R.sync(&app);
        var label: std.Io.Writer.Allocating = .init(app.alloc);
        defer label.deinit();
        try i18n.ui_transcript.format(&label.writer, locale, .output_elided, .{@as(u64, 123)});
        const marker = std.mem.trim(u8, label.written(), "\n");
        var rendered = try app.shell.prepareTranscriptSource(app.alloc, null);
        defer rendered.deinit(app.alloc);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered.bytes, marker));
        const entries = app.shell.entries.items.len;
        try R.sync(&app);
        try std.testing.expectEqual(entries, app.shell.entries.items.len);
        const view = try R.build_agent_view(&app, array(field(app.snapshot().?, "blocks")), null, .{ .title = "Command tail", .running = false, .state = .completed });
        defer view.destroy();
        var projection = try view.runtime.buildFullTranscriptProjection(app.alloc, null);
        defer projection.deinit(app.alloc);
        const source = try full_transcript_screen.renderProjectionViewportSourceInterruptible(app.alloc, &projection, null, 80, 64, 0, null);
        defer app.alloc.free(source);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, marker));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "KEPT_COMMAND_TAIL"));
    }
}

test "daemon flush frame inline slash dismissal restores resized short transcript footer" {
    var app = try FrameAckTestApp.init();
    defer app.deinit();
    const R = Runtime(FrameAckTestApp);
    app.shell.layout = .{ .rows = 16, .cols = 72, .content_bottom = 12, .divider_top_row = 13, .input_row = 14, .divider_bottom_row = 15, .hint_row = 16 };
    try app.shell.shadow_vt.?.resize(72, 16);
    try R.present_launch_header(&app);
    try R.domain_notice(&app, "command", .success, "mode set to auto");
    app.shell.render_requests.request(.first_frame);
    try std.testing.expect(try R.flush_frame(&app));
    app.shell.layout = .{ .rows = 12, .cols = 60, .content_bottom = 8, .divider_top_row = 9, .input_row = 10, .divider_bottom_row = 11, .hint_row = 12 };
    try app.shell.shadow_vt.?.resize(60, 12);
    try shell_runtime.requestRedraw(&app.shell, .resize_light);
    try std.testing.expect(try R.flush_frame(&app));
    const baseline = app.shell.committed_frame_layout.footer_area;
    const blank_rows = struct {
        fn count(text: []const u8) usize {
            var rows = std.mem.splitScalar(u8, text, '\n');
            var result: usize = 0;
            while (rows.next()) |row| if (std.mem.trim(u8, row, " \r").len == 0) {
                result += 1;
            };
            return result;
        }
    };
    const before = try app.screen_text();
    defer app.alloc.free(before);
    var commands = try std.json.parseFromSlice(Value, app.alloc,
        \\{"commands":[{"name":"/model","aliases":[],"args":"","description":"Choose a model","category":"session","help":""}]}
    , .{});
    defer commands.deinit();
    try daemon_input.Runtime(FrameAckTestApp).install_commands(&app, commands.value);
    try app.input_runtime.edit_state.setText(app.alloc, "/mod");
    app.shell.render_requests.request(.footer);
    try std.testing.expect(try R.flush_frame(&app));
    try std.testing.expect(app.shell.extra_input_rows > 0);
    app.input_runtime.picker.dismissInlinePicker(.slash);
    app.shell.render_requests.request(.footer);
    try std.testing.expect(try R.flush_frame(&app));
    try std.testing.expectEqual(@as(u16, 0), app.shell.extra_input_rows);
    try std.testing.expectEqualDeep(baseline, app.shell.committed_frame_layout.footer_area);
    const after = try app.screen_text();
    defer app.alloc.free(after);
    try std.testing.expectEqual(blank_rows.count(before), blank_rows.count(after));
}

test "daemon authoritative group correction replaces provisional grouping without split summaries" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"read","kind":"tool","turn_id":"root","tool_call_id":"read","name":"read_file","status":"completed","created_at_ms":1000,"duration_ms":10,"presentation_group_id":{"turn_id":991,"anchor_step_id":1},"presentation":{"title":"Read","summary":"one.txt","activity_kind":"read"}},{"block_id":"held","kind":"tool","turn_id":"root","tool_call_id":"held","name":"shell","status":"pending","presentation_group_id":{"turn_id":991,"anchor_step_id":5},"presentation":{"title":"Running","summary":"sh held.sh","activity_kind":"command"}}]}
    );
    try R.sync(&app);
    const provisional = app.render.blocks.get("held").?.entry_id.?;
    try std.testing.expectEqual(@as(u64, 5), app.shell.toolDetailForEntry(provisional).?.presentation_group_id.?.anchor_step_id);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"read","kind":"tool","turn_id":"root","tool_call_id":"read","name":"read_file","status":"completed","created_at_ms":1000,"duration_ms":10,"presentation_group_id":{"turn_id":991,"anchor_step_id":1},"presentation":{"title":"Read","summary":"one.txt","activity_kind":"read"}},{"block_id":"held","kind":"tool","turn_id":"root","tool_call_id":"held","name":"shell","status":"completed","created_at_ms":1010,"duration_ms":200,"presentation_group_id":{"turn_id":991,"anchor_step_id":1},"presentation":{"title":"Ran","summary":"sh held.sh","activity_kind":"command"}}]}
    );
    try R.sync(&app);
    const authoritative = app.render.blocks.get("held").?.entry_id.?;
    try std.testing.expectEqual(@as(u64, 1), app.shell.toolDetailForEntry(authoritative).?.presentation_group_id.?.anchor_step_id);
    var source = try app.shell.prepareTranscriptSource(app.alloc, null);
    defer source.deinit(app.alloc);
    try std.testing.expect(std.mem.find(u8, source.bytes, "Read 1 file, ran 1 command") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source.bytes, "Read 1 file, ran 1 command"));
}

test "daemon ordinary chunked sentence stays one assistant row across presentation fragments" {
    for ([_][]const u8{ "raw variable prompt ", "mention space prompt " }) |prefix| {
        var app = try ProjectionTestApp.init();
        defer app.deinit();
        const R = Runtime(ProjectionTestApp);
        const first = try std.fmt.allocPrint(app.alloc, "{{\"blocks\":[{{\"block_id\":\"prefix\",\"kind\":\"assistant\",\"text\":\"{s}\",\"streaming\":true}}]}}", .{prefix});
        defer app.alloc.free(first);
        try app.set_snapshot(first);
        try R.sync(&app);
        try app.drain();
        const entry_id = app.shell.entries.items[0].id();
        const continued = try std.fmt.allocPrint(app.alloc, "{{\"blocks\":[{{\"block_id\":\"prefix\",\"kind\":\"assistant\",\"text\":\"{s}\",\"streaming\":true}},{{\"block_id\":\"suffix\",\"kind\":\"assistant\",\"text\":\"complete\",\"streaming\":false}}]}}", .{prefix});
        defer app.alloc.free(continued);
        try app.set_snapshot(continued);
        try R.sync(&app);
        try app.drain();
        try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items.len);
        try std.testing.expectEqual(entry_id, app.shell.entries.items[0].id());
        const expected = try std.mem.concat(app.alloc, u8, &.{ prefix, "complete" });
        defer app.alloc.free(expected);
        try std.testing.expectEqualStrings(expected, std.mem.trim(u8, app.shell.entries.items[0].assistant_turn.segments.text.items, "\n"));
        try std.testing.expectEqual(@as(?u32, entry_id), app.render.blocks.get("suffix").?.entry_id);
    }
}

test "daemon flush frame empty file picker keeps a blank row before status" {
    var app = try FrameAckTestApp.init();
    defer app.deinit();
    const R = Runtime(FrameAckTestApp);
    app.shell.layout = .{ .rows = 12, .cols = 60, .content_bottom = 8, .divider_top_row = 9, .input_row = 10, .divider_bottom_row = 11, .hint_row = 12 };
    try app.shell.shadow_vt.?.resize(60, 12);
    app.parsed = try std.json.parseFromSlice(Value, app.alloc,
        \\{"config":{"model":"gpt-5","permission_mode":"auto"}}
    , .{ .allocate = .alloc_always });
    try R.present_launch_header(&app);
    try app.input_runtime.edit_state.setText(app.alloc, "@AGx");
    app.input.completion = .{ .kind = .file, .query = try app.alloc.dupe(u8, "@AGx"), .start = 0, .end = 4, .generation = 1, .loaded = true };
    app.shell.render_requests.request(.first_frame);
    try std.testing.expect(try R.flush_frame(&app));
    const screen = try app.screen_text();
    defer app.alloc.free(screen);
    const empty = std.mem.find(u8, screen, "No matching files.") orelse return error.MissingEmptyFileState;
    const status = std.mem.find(u8, screen, "auto  gpt-5") orelse return error.MissingPermissionStatus;
    const empty_row = std.mem.count(u8, screen[0..empty], "\n");
    const status_row = std.mem.count(u8, screen[0..status], "\n");
    try std.testing.expect(status_row >= empty_row + 2);
}

test "daemon full only network record never splits the final Markdown sentence" {
    for ([_][]const u8{
        "raw variable prompt complete",
        "mention space prompt complete",
        "DIFFUSION_ALPHA First paragraph.\n\nDIFFUSION_BETA Second paragraph.\n\nDIFFUSION_OMEGA The final paragraph closes the reply.",
    }) |sentence| {
        var app = try ProjectionTestApp.init();
        defer app.deinit();
        const R = Runtime(ProjectionTestApp);
        const initial = try std.json.Stringify.valueAlloc(app.alloc, .{ .blocks = .{.{ .block_id = "answer", .kind = "assistant", .text = sentence, .streaming = true }} }, .{});
        defer app.alloc.free(initial);
        try app.set_snapshot(initial);
        try R.sync(&app);
        try app.drain();
        const first_id = app.shell.entries.items[0].id();
        for ([_]bool{ true, false }) |streaming| {
            const snapshot = try std.json.Stringify.valueAlloc(app.alloc, .{ .blocks = .{
                .{ .block_id = "answer", .kind = "assistant", .text = sentence, .streaming = streaming },
                .{ .block_id = "network", .kind = "notice", .code = "network", .level = "info", .text = "Network generation details", .visibility = "full_only" },
            } }, .{});
            defer app.alloc.free(snapshot);
            try app.set_snapshot(snapshot);
            try R.sync(&app);
            if (streaming) try app.event(
                \\{"type":"notice","code":"skills","level":"info","text":"Startup skill diagnostic","visibility":"full_only"}
            );
            try app.drain();
        }
        try std.testing.expectEqual(@as(usize, 1), app.shell.entries.items.len);
        try std.testing.expectEqual(first_id, app.shell.entries.items[0].id());
        try std.testing.expectEqualStrings(sentence, std.mem.trim(u8, app.shell.entries.items[0].assistant_turn.segments.text.items, "\n"));
        try std.testing.expectEqual(@as(usize, 2), app.shell.full_detail_records.items.len);
        try std.testing.expectEqualStrings("Network generation details", app.shell.full_detail_records.items[0].notice.body.literal);
        try std.testing.expectEqual(@as(?u32, null), app.render.blocks.get("network").?.entry_id);
    }
}

test "daemon CtrlO background command ledger shows retained tail and exact omission marker" {
    try @import("test_tier").requireSlow();
    const root_events = @import("../core/agent/root_turn_events.zig");
    const coordinator = @import("../core/agent/root_turn_coordinator.zig");
    const transcript = @import("../core/host/transcript.zig");
    const tail = @import("../core/output/command_output_tail.zig");
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const source = try app.alloc.alloc(u8, tail.max_bytes * 2 + 71);
    defer app.alloc.free(source);
    for (source, 0..) |*byte, index| byte.* = if (index % 80 == 79) '\n' else 'r';
    const end_marker = "\nLEDGER_TAIL_END\n";
    @memcpy(source[source.len - end_marker.len ..], end_marker);
    var owner: coordinator.Owner = .{ .id = 7, .request = &.{}, .state = .background_running };
    defer owner.clearDetail(app.alloc);
    try root_events.append(app.alloc, &owner, .{ .begin_prompt = .{ .text = @constCast("Show command tail"), .root_turn_id = 7 } });
    try root_events.append(app.alloc, &owner, .{ .command_output = .{ .lifecycle_id = null, .stream = .stdout, .text = source } });
    var model = transcript.TranscriptModel.init(app.alloc);
    defer model.deinit();
    for (owner.detail_events.items) |event| try model.apply(event.event);
    const encoded = try std.json.Stringify.valueAlloc(app.alloc, .{ .turn_id = "t7", .seq = 1, .blocks = model.blocks.items }, .{});
    defer app.alloc.free(encoded);
    const result = try std.json.parseFromSlice(Value, app.alloc, encoded, .{});
    defer result.deinit();
    try app.set_snapshot(
        \\{"blocks":[],"background":[{"turn_id":"t7","title":"Retained command tail","state":"running"}]}
    );
    app.render.detail_target = .{ .background = try app.alloc.dupe(u8, "t7") };
    try std.testing.expect(try app.shell.setTranscriptPresentationDepth(app.alloc, .full));
    try Runtime(ProjectionTestApp).apply_background_snapshot(&app, "t7", result.value);
    const view = app.shell.fullTranscriptAgentView().?;
    var projection = try view.runtime.buildFullTranscriptProjection(app.alloc, null);
    defer projection.deinit(app.alloc);
    const first = try full_transcript_screen.renderProjectionViewportSourceInterruptible(app.alloc, &projection, null, 120, 64, 0, null);
    defer app.alloc.free(first);
    const measurement = try full_transcript_screen.measureProjectionInterruptible(app.alloc, &projection, null, 120, null);
    const last = try full_transcript_screen.renderProjectionViewportSourceInterruptible(app.alloc, &projection, null, 120, 64, measurement.total_rows -| 64, null);
    defer app.alloc.free(last);
    const pages = try std.mem.concat(app.alloc, u8, &.{ first, last });
    defer app.alloc.free(pages);
    var label: std.Io.Writer.Allocating = .init(app.alloc);
    defer label.deinit();
    try i18n.ui_transcript.format(&label.writer, app.locale, .output_elided, .{@as(u64, source.len - tail.max_bytes)});
    if (std.mem.find(u8, pages, std.mem.trim(u8, label.written(), "\n")) == null) return error.MissingLedgerOmissionMarker;
    if (std.mem.find(u8, pages, "LEDGER_TAIL_END") == null) return error.MissingLedgerTailEnd;
    try std.testing.expectEqual(tail.max_bytes, owner.detail_command_bytes);
}

test "daemon rebuild projects settled history without lifecycle pins and compresses cold payloads" {
    var app = try ProjectionTestApp.init();
    defer app.deinit();
    const R = Runtime(ProjectionTestApp);
    const alloc = app.alloc;

    const tool_count: usize = 40;
    const cmd_line_count: usize = 80;

    var expected_tool_outputs = try alloc.alloc([]u8, tool_count);
    @memset(expected_tool_outputs, &.{});
    defer {
        for (expected_tool_outputs) |item| if (item.len > 0) alloc.free(item);
        alloc.free(expected_tool_outputs);
    }
    var expected_cmd_lines = try alloc.alloc([]u8, cmd_line_count);
    @memset(expected_cmd_lines, &.{});
    defer {
        for (expected_cmd_lines) |item| if (item.len > 0) alloc.free(item);
        alloc.free(expected_cmd_lines);
    }

    var cmd_output: std.Io.Writer.Allocating = .init(alloc);
    defer cmd_output.deinit();
    for (0..cmd_line_count) |i| {
        expected_cmd_lines[i] = try std.fmt.allocPrint(alloc, "cmd line {d:0>3}: repetitive sealed command output line for compression", .{i});
        try cmd_output.writer.writeAll(expected_cmd_lines[i]);
        try cmd_output.writer.writeByte('\n');
    }

    var snapshot_json: std.Io.Writer.Allocating = .init(alloc);
    defer snapshot_json.deinit();
    try snapshot_json.writer.writeAll("{\"blocks\":[");
    for (0..tool_count) |i| {
        expected_tool_outputs[i] = try std.fmt.allocPrint(
            alloc,
            "tool {d:0>2} output: {s}",
            .{ i, "repetitive historical tool output payload line\n" ** 60 },
        );
        if (i > 0) try snapshot_json.writer.writeByte(',');
        try snapshot_json.writer.print(
            "{{\"block_id\":\"tool-{d}\",\"kind\":\"tool\",\"turn_id\":\"turn-1\",\"tool_call_id\":\"call-{d}\",\"name\":\"read_file\",\"status\":\"completed\",\"title\":\"Read file {d}\",\"output\":",
            .{ i, i, i },
        );
        try std.json.Stringify.value(expected_tool_outputs[i], .{}, &snapshot_json.writer);
        try snapshot_json.writer.writeByte('}');
    }
    try snapshot_json.writer.writeAll(",{\"block_id\":\"cmd-1\",\"kind\":\"command_output\",\"turn_id\":\"turn-1\",\"tool_call_id\":\"call-0\",\"streaming\":false,\"output\":");
    try std.json.Stringify.value(cmd_output.written(), .{}, &snapshot_json.writer);
    try snapshot_json.writer.writeAll("},{\"block_id\":\"reply-1\",\"kind\":\"assistant\",\"turn_id\":\"turn-1\",\"text\":\"Final completed historical reply.\",\"streaming\":false}]}");

    try app.set_snapshot(snapshot_json.written());
    app.render.rebuild_pending = true;
    try R.sync(&app);

    // 1. Zero leaked lifecycle pins after rebuilding 40 settled tools.
    try std.testing.expectEqual(@as(usize, 0), app.shell.lifecyclePinCount());

    // 2. Completed historical assistant reply flushed out of pacer immediately.
    try std.testing.expect(!app.pacer.hasPending());
    try std.testing.expect(std.mem.find(u8, app.shell.transcript.items, "Final completed historical reply.") != null);

    // 3. Large sealed command output block is compressed and materializes 100% losslessly.
    try std.testing.expectEqual(@as(usize, 1), app.shell.command_output_blocks.items.len);
    const cmd_block = app.shell.command_output_blocks.items[0];
    try std.testing.expect(cmd_block.compressed_lines != null);
    try std.testing.expectEqual(@as(usize, 0), cmd_block.lines.items.len);
    try std.testing.expectEqual(cmd_line_count, cmd_block.lineCount());
    var materialized = try cmd_block.materializeLines(alloc);
    defer materialized.deinit(alloc);
    try std.testing.expectEqual(cmd_line_count, materialized.lines.len);
    for (expected_cmd_lines, materialized.lines) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual.text);
    }

    // 4. All 40 large settled tool details are compressed and loadResult returns exact output.
    try std.testing.expectEqual(tool_count, app.shell.tool_details.items.len);
    for (0..tool_count) |i| {
        const detail = app.shell.tool_details.items[i];
        try std.testing.expect(detail.result == null);
        try std.testing.expect(detail.compressed_result != null);
        const loaded = (try detail.loadResult(alloc)).?;
        defer loaded.deinit(alloc);
        try std.testing.expectEqualStrings(expected_tool_outputs[i], loaded.bytes);
    }
}

test "daemon tool detail compresses large payloads and round-trips losslessly" {
    const alloc = std.testing.allocator;
    const large_output = "command line output repeated payload for compression verification\n" ** 32;
    const large_input = "{\"content\":\"" ++ ("repetitive argument bytes for compression test " ** 24) ++ "\"}";
    const large_result = "result line payload with repetitive structure\n" ** 32;
    const wire_json = try std.json.Stringify.valueAlloc(alloc, .{
        .output = large_output,
        .raw_input = large_input,
        .raw_result = large_result,
    }, .{});
    defer alloc.free(wire_json);
    var parsed = try std.json.parseFromSlice(Value, alloc, wire_json, .{});
    defer parsed.deinit();

    var detail = try ToolDetail.from_wire(alloc, parsed.value);
    defer detail.deinit(alloc);
    try std.testing.expect(detail.output == null);
    try std.testing.expect(detail.compressed_output != null);
    try std.testing.expect(detail.raw_input == null);
    try std.testing.expect(detail.compressed_raw_input != null);
    try std.testing.expect(detail.raw_result == null);
    try std.testing.expect(detail.compressed_raw_result != null);

    const loaded_input = (try detail.load_raw_input(alloc)).?;
    defer loaded_input.deinit(alloc);
    try std.testing.expectEqualStrings(large_input, loaded_input.bytes);

    const loaded_output = (try detail.load_output_or_result(alloc)).?;
    defer loaded_output.deinit(alloc);
    try std.testing.expectEqualStrings(large_result, loaded_output.bytes);
}

test "daemon request_details bounds inflight concurrency and resumes as responses arrive" {
    const alloc = std.testing.allocator;
    var app: DetailTestApp = .{ .alloc = alloc };
    defer app.deinit();
    const R = Runtime(DetailTestApp);
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(alloc);
    try list.appendSlice(alloc, "{\"blocks\":[");
    for (0..40) |i| {
        if (i > 0) try list.append(alloc, ',');
        const entry = try std.fmt.allocPrint(alloc, "{{\"block_id\":\"tool-{d}\",\"kind\":\"tool\",\"status\":\"completed\"}}", .{i});
        defer alloc.free(entry);
        try list.appendSlice(alloc, entry);
    }
    try list.appendSlice(alloc, "]}");
    var parsed = try std.json.parseFromSlice(Value, alloc, list.items, .{});
    defer parsed.deinit();
    app.snapshot_value = parsed.value;
    try std.testing.expect(try app.shell.setTranscriptPresentationDepth(alloc, .full));

    try R.request_details(&app, "parent-session", array(field(parsed.value, "blocks")));
    try std.testing.expectEqual(@as(usize, 32), app.detail_requests);
    try std.testing.expect(app.render.root_details_throttled);

    var empty_result = try std.json.parseFromSlice(Value, alloc, "{}", .{});
    defer empty_result.deinit();
    for (0..40) |i| {
        const block_id = try std.fmt.allocPrint(alloc, "tool-{d}", .{i});
        defer alloc.free(block_id);
        try R.apply_block_detail(&app, "parent-session", block_id, empty_result.value);
    }
    try std.testing.expectEqual(@as(usize, 40), app.detail_requests);
    try std.testing.expect(!app.render.root_details_throttled);
}

test "daemon full transcript viewer Ctrl+L requests full alternate-screen redraw" {
    var app = try FrameAckTestApp.init();
    defer app.deinit();
    const R = Runtime(FrameAckTestApp);
    try app.set_snapshot(
        \\{"blocks":[{"block_id":"u1","kind":"user","turn_id":"t1","created_at_ms":1,"text":"hello viewer","images":[],"skills":[],"steering":false,"queued":null}]}
    );
    try R.sync(&app);
    try app_lifecycle.openFullTranscript(app.alloc, &app.terminal, &app.shell, &app.metrics);
    defer _ = app_lifecycle.closeFullTranscriptIfActive(app.alloc, &app.terminal, &app.shell, &app.metrics) catch {};
    try app.shell.prewarmFullTranscriptPage(null, null);
    if (app.shell.full_transcript_page_load.task) |task| {
        if (task.thread) |thread| {
            thread.join();
            task.thread = null;
        }
    }
    try std.testing.expect(try app.shell.pollFullTranscriptPageLoad());
    app.shell.render_requests.request(.modal);
    try std.testing.expectEqual(true, try R.flush_frame(&app));
    const before = try app.terminal_bytes();
    const before_len = before.len;
    app.alloc.free(before);

    try std.testing.expectEqual(true, try R.route_byte(&app, 12));
    try std.testing.expectEqual(true, app.shell.render_requests.hasReason(.modal));
    const pending = app.shell.render_requests.pendingInvalidations();
    try std.testing.expectEqual(@as(u8, 1), pending.len);
    try std.testing.expectEqual(render_engine.paint_plan.FrameInvalidationReason.external_clear, pending.ranges()[0].reason);
    try std.testing.expectEqual(@as(u16, 1), pending.ranges()[0].top);
    try std.testing.expectEqual(app.shell.layout.rows, pending.ranges()[0].bottom);

    try std.testing.expectEqual(true, try R.flush_frame(&app));
    const after = try app.terminal_bytes();
    defer app.alloc.free(after);
    try std.testing.expectEqual(true, after.len > before_len);
    try std.testing.expectEqual(true, std.mem.find(u8, after[before_len..], "\x1b[2K") != null);
    try std.testing.expectEqual(true, try R.route_action(&app, .{ .composer_shortcut = .redraw }));
    try std.testing.expectEqual(true, app.shell.render_requests.hasReason(.modal));
    try std.testing.expectEqual(@as(u8, 1), app.shell.render_requests.pendingInvalidations().len);
}

test "daemon render invalid resize marks dimensions invalid without wake spin and recovers on valid layout" {
    var app = try FrameAckTestApp.init();
    defer app.deinit();
    const R = Runtime(FrameAckTestApp);
    try app.set_config(true);
    var interlock = shell_runtime.ResizeApprovalInterlock{};
    interlock.noteResizeSignal();

    // FrameAckTestApp's stdin_fd is a pipe, so queryLayout fails with
    // UnableToReadTerminalSize before first commit (same catch path as TerminalTooSmall).
    try R.collect_facts(&app, &interlock);
    try std.testing.expect(app.shell.terminal_dimensions_invalid);
    try std.testing.expect(!app.shell.render_requests.resize_dirty);
    try std.testing.expect(!(try R.flush_frame(&app)));

    // Even with a stale settled-reflow deadline, invalid dimensions must not busy-spin.
    app.shell.render_requests.pending_settled_width_reflow = true;
    app.shell.render_requests.resize_apply_after_ms = 0;
    var schedule = event_loop.WakeSchedule{};
    R.schedule_wake(&app, &schedule, &interlock);
    try std.testing.expect(schedule.timeoutMs() < 0);

    // Growing back to a valid size clears invalid dimensions and commits cleanly.
    app.shell.render_requests.pending_settled_width_reflow = false;
    const recovered: types.Layout = .{
        .rows = 24,
        .cols = 100,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    };
    try shell_runtime.applyResizeWithLayout(&app.shell, &app.metrics, recovered, true);
    try std.testing.expect(!app.shell.terminal_dimensions_invalid);
    try std.testing.expect(try R.flush_frame(&app));
    try std.testing.expect(app.shell.has_committed_frame);
}
