const std = @import("std");
const mem_utils = @import("../../shared/mem_utils.zig");
const command_admission = @import("../../permissions/command_admission.zig");
const permission_auto_classifier = @import("../../permissions/auto_classifier.zig");
const types = @import("../../shared/types.zig");
const text_utils = @import("../../shared/text_utils.zig");
const otel = @import("../../telemetry/telemetry.zig");
const assistant_presentation = @import("../assistant_presentation.zig");
const io_mod = @import("../../shared/io.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const worker_runtime = @import("../worker_runtime.zig");
const test_builtin_tools = if (@import("builtin").is_test)
    @import("../../../builtins/tools.zig")
else
    struct {};

const runtime_deps = @import("deps.zig");
const runtime_telemetry = @import("telemetry.zig");
const runtime_tool_contracts = @import("tool_contracts.zig");
const runtime_tool_presentation = @import("tool_presentation.zig");
const code_action = @import("code_action.zig");
const CodeLanguage = @import("../../config/code_language.zig").Language;
const visual_stream_parser = @import("../../visual/stream_parser.zig");
const visual_inline_stream = @import("../../visual/inline_stream.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolCall = types.ToolCall;
const WorkerEvent = worker_runtime.WorkerEvent;
const sanitizeAssistantText = text_utils.sanitizeAssistantText;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;
const DiffEntryPayload = runtime_tool_contracts.DiffEntryPayload;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;
const TablePayload = assistant_presentation.TablePayload;
const CodeBlockPayload = assistant_presentation.CodeBlockPayload;

const test_tools = [_]tool_dispatch.Tool{
    test_builtin_tools.read_file,
    test_builtin_tools.write_file,
    test_builtin_tools.edit_file,
    test_builtin_tools.shell,
    test_builtin_tools.ask_user_question,
};
const test_tool_registry = tool_dispatch.Registry{ .tools = test_tools[0..] };

pub const SemanticPresentationSink = struct {
    ctx: *anyopaque,
    /// Takes ownership of `table` only when it returns successfully.
    table: *const fn (ctx: *anyopaque, table: TablePayload) anyerror!void,
    /// Takes ownership of `block` only when it returns successfully.
    code_block: *const fn (ctx: *anyopaque, block: CodeBlockPayload) anyerror!void,
    thematic_rule: *const fn (ctx: *anyopaque) anyerror!void,
};

pub const StreamChunkContext = struct {
    hooks: *const AgentRuntimeDeps,
    flush_assistant_stream_per_content_chunk: bool = false,
    semantic_presentation: ?SemanticPresentationSink = null,
    token_progress: ?*runtime_telemetry.TurnSummaryAccumulator = null,
    turn_id: u64,
    step_id: u64 = 0,
    telemetry_ctx: otel.Context = .{},
    alloc: Allocator = std.heap.c_allocator,
    saw_visible_text: bool = false,
    saw_tool_start: bool = false,
    saw_provider_tool_start: bool = false,
    saw_visible_text_after_tool_start: bool = false,
    last_byte_was_newline: bool = false,
    trailing_newline_count: u8 = 0,
    first_model_output_at_ms: ?i64 = null,
    /// First successfully published source event for this response, not its close.
    assistant_created_at_ms: ?i64 = null,
    markdown: assistant_presentation.MarkdownProcessor = .{},
    raw_text: std.ArrayList(u8) = .empty,
    /// Every streamed byte counts as progress for the stall detector: text,
    /// reasoning, and tool-input chunks alike. A turn composing one large
    /// tool call must not read as zero progress.
    streamed_output_bytes: usize = 0,
    interrupted_source: std.ArrayList(u8) = .empty,
    response_started: bool = false,
    published_phase: ?types.TurnPhase = null,
    initial_line_prefix: std.ArrayList(u8) = .empty,
    provisional_statuses: runtime_tool_presentation.ProvisionalToolStatuses = .{},
    code_mode: bool = false,
    code_language: CodeLanguage = .javascript,
    speculation: ?*@import("speculation.zig").Speculation = null,
    speculation_text_start: usize = 0,
    code_display_bytes: usize = 0,
    code_card_id: ?u64 = null,
    code_card_finished: bool = false,
    code_source_published: bool = false,
    /// Set when the runner starts; the settled header reports the duration.
    code_started_ms: ?i64 = null,
    /// Streaming projection state for `visual` tool call arguments and inline `<reirin-visual>` blocks.
    inline_visuals: visual_inline_stream.Splitter = .{},
    active_visual_tool: bool = false,
    visual_tool_args: std.ArrayList(u8) = .empty,
    visual_tool_last_emit_ms: i64 = 0,
    visual_tool_last_hash: u64 = 0,
    inline_visual_last_emit_ms: i64 = 0,
    inline_visual_last_hash: u64 = 0,

    /// Starts the action card once and keeps this step's calls in the
    /// action's presentation group.
    pub fn begin_code_action(self: *StreamChunkContext) !void {
        if (self.code_card_finished) return;
        self.provisional_statuses.presentation_group_id = .{ .turn_id = self.turn_id, .anchor_step_id = self.step_id };
        if (self.code_card_id != null) return;
        try flushAssistantStream(self);
        self.code_card_id = code_action.newActionId();
        var id_buffer: [64]u8 = undefined;
        try self.hooks.push_tool_lifecycle(self.hooks.ctx, .{ .provisional = .{
            .id = .{ .turn_id = self.turn_id, .call_id = self.code_card_call_id(&id_buffer) },
            .presentation_group_id = self.provisional_statuses.presentation_group_id,
            .tool_name = "code_action",
            .activity_kind = .read,
        } });
        try self.push_code_header(null);
    }

    /// Publishes the complete source to the full transcript before it runs.
    pub fn publish_code_source(self: *StreamChunkContext, source: []const u8) !void {
        if (self.code_source_published or self.code_card_finished) return;
        try self.push_code_header(source);
        self.code_source_published = true;
    }

    pub fn finish_code_action(self: *StreamChunkContext, kind: types.ToolOutcomeKind) !void {
        if (self.code_card_id == null or self.code_card_finished) return;
        var id_buffer: [64]u8 = undefined;
        var summary_buffer: [48]u8 = undefined;
        const elapsed: ?u64 = if (self.code_started_ms) |started| @intCast(@max(io_mod.milliTimestamp() - started, 0)) else null;
        try self.hooks.push_tool_lifecycle(self.hooks.ctx, .{ .terminal = .{
            .id = .{ .turn_id = self.turn_id, .call_id = self.code_card_call_id(&id_buffer) },
            .outcome = .{ .kind = kind, .summary = self.code_summary(&summary_buffer, elapsed) },
            .result = if (self.code_source_published) null else code_action.full_detail_source(self.raw_text.items, self.code_language),
        } });
        self.code_card_finished = true;
    }

    fn push_code_header(self: *StreamChunkContext, full_detail: ?[]const u8) !void {
        var id_buffer: [64]u8 = undefined;
        var summary_buffer: [48]u8 = undefined;
        try self.hooks.push_tool_lifecycle(self.hooks.ctx, .{ .progress = .{
            .id = .{ .turn_id = self.turn_id, .call_id = self.code_card_call_id(&id_buffer) },
            .text = self.code_summary(&summary_buffer, null),
            .full_detail = full_detail,
        } });
    }

    fn code_card_call_id(self: *const StreamChunkContext, buf: *[64]u8) []const u8 {
        return std.fmt.bufPrint(buf, "code_action_{d}", .{self.code_card_id.?}) catch unreachable;
    }

    fn code_summary(self: *const StreamChunkContext, buf: *[48]u8, elapsed_ms: ?u64) []const u8 {
        return code_action.headerSummary(buf, self.code_language, elapsed_ms);
    }

    pub fn complete_code_display(self: *StreamChunkContext) !void {
        return self.publish_code_prose(code_action.display_prefix(self.raw_text.items, false).prose);
    }

    /// The response ended as final text: shows what the code projection
    /// withheld, such as a fenced `tools.call(` example.
    pub fn release_final_display(self: *StreamChunkContext) !void {
        return self.publish_code_prose(code_action.final_prefix(self.raw_text.items).prose);
    }

    fn publish_code_prose(self: *StreamChunkContext, prose: []const u8) !void {
        if (!self.code_mode or self.code_card_id != null) return;
        if (prose.len < self.code_display_bytes) return;
        try publishAssistantDisplayChunk(self, prose[self.code_display_bytes..]);
        self.code_display_bytes = prose.len;
        try flushAssistantStream(self);
    }

    fn markModelOutput(self: *StreamChunkContext) void {
        if (self.first_model_output_at_ms == null) self.first_model_output_at_ms = io_mod.milliTimestamp();
    }

    fn recordTextOutput(self: *StreamChunkContext, text: []const u8) void {
        if (text.len > 0 and self.saw_tool_start) {
            self.saw_visible_text_after_tool_start = true;
        }
        var trailing: usize = 0;
        while (trailing < text.len and text[text.len - trailing - 1] == '\n') : (trailing += 1) {}
        if (trailing == 0) {
            self.last_byte_was_newline = false;
            self.trailing_newline_count = 0;
            return;
        }

        self.last_byte_was_newline = true;
        const bounded: u8 = @intCast(@min(trailing, @as(usize, 2)));
        self.trailing_newline_count = if (trailing == text.len)
            @min(2, self.trailing_newline_count + bounded)
        else
            bounded;
    }

    fn recordSemanticBoundary(self: *StreamChunkContext) void {
        if (self.saw_tool_start) {
            self.saw_visible_text_after_tool_start = true;
        }
        self.last_byte_was_newline = true;
        self.trailing_newline_count = 1;
    }

    pub fn deinit(self: *StreamChunkContext) void {
        self.discardSpeculation();
        self.markdown.deinit(self.alloc);
        self.raw_text.deinit(self.alloc);
        self.interrupted_source.deinit(self.alloc);
        self.initial_line_prefix.deinit(self.alloc);
        self.provisional_statuses.deinit(self.alloc);
        self.inline_visuals.deinit(self.alloc);
        self.visual_tool_args.deinit(self.alloc);
    }

    pub fn discardSpeculation(self: *StreamChunkContext) void {
        if (self.speculation) |speculation| speculation.destroy();
        self.speculation = null;
    }

    pub fn start_response(self: *StreamChunkContext) !void {
        if (self.response_started) return;
        try self.hooks.push_text(self.hooks.ctx, .assistant_started);
        self.response_started = true;
    }

    /// Reviewed output never becomes interruption or recovery evidence.
    pub fn discard_cot_review(self: *StreamChunkContext) !void {
        try self.provisional_statuses.finishTrackedCancelled(self.hooks, self.alloc, self.alloc, self.turn_id);
        try self.finish_code_action(.cancelled);
        self.raw_text.clearRetainingCapacity();
        self.interrupted_source.clearRetainingCapacity();
        try self.beginRecoveryAttempt();
    }

    pub fn beginRecoveryAttempt(self: *StreamChunkContext) !void {
        try self.finish_code_action(.failed);
        if (self.raw_text.items.len > 0) {
            try flushAssistantStream(self);
            try self.hooks.push_text(self.hooks.ctx, .{
                .assistant_restarted = "\n\n[Response interrupted. Restarting.]\n\n",
            });
            otel.log(.warn, "agent", self.telemetry_ctx, "restarting response preview_bytes={d} superseded_preview_bytes={d}", .{
                self.raw_text.items.len,
                self.interrupted_source.items.len,
            });
            std.mem.swap(std.ArrayList(u8), &self.raw_text, &self.interrupted_source);
            self.raw_text.clearRetainingCapacity();
        }
        self.markdown.deinit(self.alloc);
        self.markdown = .{};
        self.code_display_bytes = 0;
        self.code_card_id = null;
        self.code_card_finished = false;
        self.code_source_published = false;
        self.code_started_ms = null;
        self.initial_line_prefix.clearRetainingCapacity();
        self.saw_visible_text = false;
        self.response_started = false;
        self.assistant_created_at_ms = null;
        self.last_byte_was_newline = false;
        self.trailing_newline_count = 0;
        self.saw_tool_start = false;
        self.saw_provider_tool_start = false;
        self.saw_visible_text_after_tool_start = false;
        self.first_model_output_at_ms = null;
        self.streamed_output_bytes = 0;
        self.published_phase = null;
        self.inline_visuals.reset(self.alloc);
        self.active_visual_tool = false;
        self.visual_tool_args.clearRetainingCapacity();
        self.visual_tool_last_emit_ms = 0;
        self.visual_tool_last_hash = 0;
        self.inline_visual_last_emit_ms = 0;
        self.inline_visual_last_hash = 0;
    }

    pub fn accepted_source(self: *const StreamChunkContext) []const u8 {
        return self.raw_text.items;
    }

    pub fn accepted_source_or(self: *const StreamChunkContext, fallback: []const u8) []const u8 {
        return if (self.raw_text.items.len > 0) self.raw_text.items else fallback;
    }

    pub fn interruption_source_or(self: *const StreamChunkContext, fallback: []const u8) []const u8 {
        if (self.raw_text.items.len > 0) return self.raw_text.items;
        return if (fallback.len > 0) fallback else self.interrupted_source.items;
    }

    /// Restores durable partial source before a restarted turn sends anything.
    /// The next attempt retains it as interruption evidence and starts fresh.
    /// Surfaces that already show the preview do not emit it again here.
    pub fn restoreRecoverySource(
        self: *StreamChunkContext,
        source: []const u8,
        already_presented: bool,
    ) !void {
        if (source.len == 0) return;
        if (already_presented) {
            try self.raw_text.appendSlice(self.alloc, source);
            return;
        }
        try streamAssistantChunk(self, source);
        try flushAssistantStream(self);
    }
};

pub fn onStreamContentChunk(ctx: *anyopaque, chunk: []const u8) !void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    stream_ctx.markModelOutput();
    stream_ctx.streamed_output_bytes += chunk.len;
    try publishTurnPhase(stream_ctx, .generating);
    if (stream_ctx.token_progress) |progress| {
        try pushTokenProgressUpdate(stream_ctx, progress.consumeContent(chunk));
    }
    try streamAssistantChunk(stream_ctx, chunk);
    if (stream_ctx.speculation) |speculation| speculation.textInput(stream_ctx.raw_text.items[stream_ctx.speculation_text_start..]);
    if (stream_ctx.flush_assistant_stream_per_content_chunk) {
        try flushMarkdownOnly(stream_ctx);
    }
}

pub fn onStreamReasoningChunk(ctx: *anyopaque, chunk: []const u8) !void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    stream_ctx.markModelOutput();
    stream_ctx.streamed_output_bytes += chunk.len;
    try publishTurnPhase(stream_ctx, .thinking);
    if (stream_ctx.token_progress) |progress| {
        try pushTokenProgressUpdate(stream_ctx, progress.consumeReasoning(chunk));
    }
    if (stream_ctx.hooks.push_reasoning_delta) |push| {
        try push(stream_ctx.hooks.ctx, chunk);
    }
}

pub fn publishTurnPhase(stream_ctx: *StreamChunkContext, phase: types.TurnPhase) !void {
    if (stream_ctx.published_phase == phase) return;
    try stream_ctx.hooks.push_event(stream_ctx.hooks.ctx, .{ .turn_phase_update = .{
        .turn_id = stream_ctx.turn_id,
        .step_id = stream_ctx.step_id,
        .phase = phase,
    } });
    stream_ctx.published_phase = phase;
}

pub fn onStreamToolInputChunk(ctx: *anyopaque, chunk: []const u8) !void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    stream_ctx.streamed_output_bytes += chunk.len;
    if (stream_ctx.speculation) |speculation| speculation.nativeInput(chunk);
    if (stream_ctx.active_visual_tool and stream_ctx.hooks.push_visual_stream != null and chunk.len > 0) {
        try stream_ctx.visual_tool_args.appendSlice(stream_ctx.alloc, chunk);
        try maybeProjectStreamingVisualTool(stream_ctx, false);
    }
    try publishTurnPhase(stream_ctx, .running);
    if (stream_ctx.token_progress) |progress| {
        try pushTokenProgressUpdate(stream_ctx, progress.consumeToolInput(chunk));
    }
}

pub fn pushTokenProgressUpdate(stream_ctx: *StreamChunkContext, update: runtime_telemetry.TokenProgressUpdate) !void {
    switch (update) {
        .unchanged => {},
        .changed => {
            const progress = stream_ctx.token_progress orelse return;
            try stream_ctx.hooks.push_event(stream_ctx.hooks.ctx, .{ .turn_token_update = progress.tokenProgress() });
        },
        .invalid => otel.log(.debug, "agent", stream_ctx.telemetry_ctx, "token progress observation ignored reason=invalid_sequence", .{}),
    }
}

pub fn onStreamToolStart(ctx: *anyopaque, tool_id: []const u8, tool_name: []const u8, label_value: ?[]const u8, arguments_json: ?[]const u8) !void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    const first_tool_in_step = !stream_ctx.saw_tool_start;
    recordStreamToolStart(ctx, tool_name);
    const is_visual = std.mem.eql(u8, tool_name, "visual") and stream_ctx.hooks.push_visual_stream != null;
    if (stream_ctx.active_visual_tool and stream_ctx.visual_tool_args.items.len > 0) {
        try maybeProjectStreamingVisualTool(stream_ctx, true);
    }
    if (is_visual) {
        stream_ctx.active_visual_tool = true;
        stream_ctx.visual_tool_args.clearRetainingCapacity();
        stream_ctx.visual_tool_last_emit_ms = 0;
        stream_ctx.visual_tool_last_hash = 0;
    } else {
        stream_ctx.active_visual_tool = false;
    }
    const preflight = runtime_tool_presentation.ProvisionalToolStatuses.preflight(stream_ctx.hooks.tool_registry, tool_name) orelse {
        if (is_visual) {
            try flushAssistantStream(stream_ctx);
            if (arguments_json) |args| if (args.len > 0) {
                try stream_ctx.visual_tool_args.appendSlice(stream_ctx.alloc, args);
                try maybeProjectStreamingVisualTool(stream_ctx, true);
            };
        }
        try publishTurnPhase(stream_ctx, .running);
        return;
    };
    stream_ctx.markModelOutput();
    try flushAssistantStream(stream_ctx);
    if (is_visual) {
        if (arguments_json) |args| if (args.len > 0) {
            try stream_ctx.visual_tool_args.appendSlice(stream_ctx.alloc, args);
            try maybeProjectStreamingVisualTool(stream_ctx, true);
        };
    }
    if (stream_ctx.saw_visible_text and !stream_ctx.last_byte_was_newline) {
        try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = "\n" });
        stream_ctx.recordTextOutput("\n");
    }
    if (first_tool_in_step and
        stream_ctx.saw_visible_text and
        stream_ctx.turn_id != 0 and
        stream_ctx.step_id != 0)
    {
        stream_ctx.provisional_statuses.presentation_group_id = .{
            .turn_id = stream_ctx.turn_id,
            .anchor_step_id = stream_ctx.step_id,
        };
    }
    try publishTurnPhase(stream_ctx, .running);
    switch (preflight) {
        // Published last: the flush above can push the response's trailing
        // newline, and any text landing after the notice reopens the response
        // row.
        .ineligible => {},
        .eligible => |metadata| try stream_ctx.provisional_statuses.publish(
            stream_ctx.hooks,
            stream_ctx.alloc,
            stream_ctx.turn_id,
            tool_id,
            tool_name,
            metadata.activity_kind,
            metadata.action_label,
            label_value,
            arguments_json,
        ),
    }
}

pub fn recordStreamToolStart(ctx: *anyopaque, tool_name: []const u8) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    stream_ctx.saw_tool_start = true;
    if (runtime_tool_presentation.streamStartMayHaveExecutedAtProvider(
        stream_ctx.hooks.tool_registry,
        tool_name,
    )) {
        stream_ctx.saw_provider_tool_start = true;
    }
}

fn streamAssistantChunk(stream_ctx: *StreamChunkContext, chunk: []const u8) !void {
    if (chunk.len == 0) return;
    const alloc = stream_ctx.alloc;
    try stream_ctx.raw_text.appendSlice(alloc, chunk);
    try publishAssistantChunkResolved(stream_ctx, chunk);
}

fn publishAssistantChunkResolved(stream_ctx: *StreamChunkContext, raw_chunk: []const u8) !void {
    if (raw_chunk.len == 0) return;
    if (stream_ctx.hooks.push_visual_stream != null and !stream_ctx.code_mode) {
        const Adapter = struct {
            fn emit(raw: *anyopaque, ev: visual_inline_stream.Event) anyerror!void {
                const self: *StreamChunkContext = @ptrCast(@alignCast(raw));
                switch (ev) {
                    .prose => |prose| try emitProseChunk(self, prose),
                    .visual_chunk => |vc| try projectInlineVisualChunk(self, vc.meta, vc.body, vc.complete),
                }
            }
        };
        try stream_ctx.inline_visuals.push(stream_ctx.alloc, raw_chunk, .{ .ctx = stream_ctx, .emit_fn = Adapter.emit });
        return;
    }
    try emitProseChunk(stream_ctx, raw_chunk);
}

fn emitProseChunk(stream_ctx: *StreamChunkContext, raw_chunk: []const u8) !void {
    if (raw_chunk.len == 0) return;
    try stream_ctx.start_response();
    const created_at_ms = io_mod.milliTimestamp();
    try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_source = raw_chunk });
    if (stream_ctx.assistant_created_at_ms == null) stream_ctx.assistant_created_at_ms = created_at_ms;
    if (!stream_ctx.code_mode) return publishAssistantDisplayChunk(stream_ctx, raw_chunk);
    if (stream_ctx.code_card_id != null) return;
    const projection = code_action.display_prefix(stream_ctx.raw_text.items, true);
    // A closing fence line can still grow into text; never re-emit or rewind.
    const chunk = if (projection.prose.len > stream_ctx.code_display_bytes) projection.prose[stream_ctx.code_display_bytes..] else "";
    stream_ctx.code_display_bytes = @max(stream_ctx.code_display_bytes, projection.prose.len);
    try publishAssistantDisplayChunk(stream_ctx, chunk);
    if (projection.has_action) try stream_ctx.begin_code_action();
}

const visual_stream_throttle_ms: i64 = 60;

fn hashPartialVisual(p: *const visual_stream_parser.PartialVisual, complete: bool) u64 {
    var h = std.hash.Wyhash.init(0);
    if (p.visual_id) |v| h.update(v);
    h.update(&.{0});
    if (p.title) |v| h.update(v);
    h.update(&.{0});
    if (p.summary) |v| h.update(v);
    h.update(&.{0});
    if (p.scene_json) |v| h.update(v);
    h.update(&.{0});
    if (p.script) |v| h.update(v);
    h.update(&.{0});
    if (p.state_json) |v| h.update(v);
    h.update(&.{@intFromBool(complete)});
    return h.final();
}

fn maybeProjectStreamingVisualTool(stream_ctx: *StreamChunkContext, force: bool) !void {
    const push = stream_ctx.hooks.push_visual_stream orelse return;
    const now_ms = io_mod.milliTimestamp();
    if (!force and stream_ctx.visual_tool_last_emit_ms != 0 and now_ms - stream_ctx.visual_tool_last_emit_ms < visual_stream_throttle_ms) {
        const bytes = stream_ctx.visual_tool_args.items;
        const last = if (bytes.len > 0) bytes[bytes.len - 1] else 0;
        if (last != '}' and last != ']') return;
    }
    var partial = (try visual_stream_parser.parsePartialToolArgs(stream_ctx.alloc, stream_ctx.visual_tool_args.items)) orelse return;
    defer partial.deinit(stream_ctx.alloc);
    if (partial.action != .create and partial.action != .update) return;
    // Wait until at least a title, scene, or complete script is ready so we never render an empty box.
    if (partial.scene_json == null and partial.script == null and partial.title == null) return;
    const fp = hashPartialVisual(&partial, false);
    if (fp == stream_ctx.visual_tool_last_hash) return;
    stream_ctx.visual_tool_last_hash = fp;
    stream_ctx.visual_tool_last_emit_ms = now_ms;
    try push(stream_ctx.hooks.ctx, .{
        .visual_id = partial.visual_id.?,
        .title = partial.title orelse partial.visual_id.?,
        .summary = partial.summary orelse "",
        .placement = partial.placement orelse .inline_card,
        .mode = partial.mode orelse .interactive,
        .scene_json = partial.scene_json,
        .state_json = partial.state_json,
        .script = partial.script,
        .tick_ms = partial.tick_ms,
        .complete = false,
    });
}

fn projectInlineVisualChunk(
    stream_ctx: *StreamChunkContext,
    meta: visual_stream_parser.InlineHeaderMeta,
    body: []const u8,
    complete: bool,
) !void {
    const push = stream_ctx.hooks.push_visual_stream orelse return;
    const now_ms = io_mod.milliTimestamp();
    if (!complete and stream_ctx.inline_visual_last_emit_ms != 0 and now_ms - stream_ctx.inline_visual_last_emit_ms < visual_stream_throttle_ms) {
        const last = if (body.len > 0) body[body.len - 1] else 0;
        if (last != '}' and last != ']') return;
    }
    var partial = (try visual_stream_parser.parsePartialInlineBody(stream_ctx.alloc, body, meta)) orelse return;
    defer partial.deinit(stream_ctx.alloc);
    if (!complete and partial.scene_json == null and partial.script == null and partial.title == null) return;
    const fp = hashPartialVisual(&partial, complete);
    if (!complete and fp == stream_ctx.inline_visual_last_hash) return;
    stream_ctx.inline_visual_last_hash = if (complete) 0 else fp;
    stream_ctx.inline_visual_last_emit_ms = if (complete) 0 else now_ms;
    // Flush buffered pre-visual markdown before mounting/updating the visual block
    // so prose preceding `<reirin-visual>` without a newline stays before the visual.
    try flushMarkdownOnly(stream_ctx);
    try push(stream_ctx.hooks.ctx, .{
        .visual_id = partial.visual_id.?,
        .title = partial.title orelse partial.visual_id.?,
        .summary = partial.summary orelse "",
        .placement = partial.placement orelse .inline_card,
        .mode = partial.mode orelse .interactive,
        .scene_json = partial.scene_json,
        .state_json = partial.state_json,
        .script = partial.script,
        .tick_ms = partial.tick_ms,
        .complete = complete,
    });
}

pub fn finishInlineVisuals(stream_ctx: *StreamChunkContext) !void {
    if (stream_ctx.hooks.push_visual_stream == null or stream_ctx.code_mode) return;
    const Adapter = struct {
        fn emit(raw: *anyopaque, ev: visual_inline_stream.Event) anyerror!void {
            const self: *StreamChunkContext = @ptrCast(@alignCast(raw));
            switch (ev) {
                .prose => |prose| try emitProseChunk(self, prose),
                .visual_chunk => |vc| try projectInlineVisualChunk(self, vc.meta, vc.body, vc.complete),
            }
        }
    };
    try stream_ctx.inline_visuals.finish(stream_ctx.alloc, .{ .ctx = stream_ctx, .emit_fn = Adapter.emit });
}

fn publishAssistantDisplayChunk(stream_ctx: *StreamChunkContext, chunk: []const u8) !void {
    if (chunk.len == 0) return;
    const alloc = stream_ctx.alloc;
    if (!stream_ctx.hooks.render_assistant_text) {
        if (std.mem.trim(u8, chunk, " \t\r\n").len > 0) stream_ctx.saw_visible_text = true;
        stream_ctx.recordTextOutput(chunk);
        return;
    }

    var start: usize = 0;
    var initial_prefix_to_emit: ?[]const u8 = null;
    var clear_initial_line_prefix = false;
    defer if (clear_initial_line_prefix) stream_ctx.initial_line_prefix.clearRetainingCapacity();
    if (!stream_ctx.saw_visible_text) {
        while (start < chunk.len and isTrimmedAssistantPrefixByte(chunk[start])) : (start += 1) {
            switch (chunk[start]) {
                ' ', '\t' => try stream_ctx.initial_line_prefix.append(alloc, chunk[start]),
                '\n' => stream_ctx.initial_line_prefix.clearRetainingCapacity(),
                else => {},
            }
        }
        if (start == chunk.len) return;
        if (hasResponseLeadingIndentedCodePrefix(stream_ctx.initial_line_prefix.items)) {
            initial_prefix_to_emit = stream_ctx.initial_line_prefix.items;
        }
        stream_ctx.saw_visible_text = true;
        clear_initial_line_prefix = true;
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    var completion = assistant_presentation.TableCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticTable,
    };
    var code_completion = assistant_presentation.CodeBlockCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticCodeBlock,
    };
    var thematic_rule_completion = assistant_presentation.ThematicRuleCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticThematicRule,
    };
    const table_completion: ?*const assistant_presentation.TableCompletion = if (stream_ctx.semantic_presentation != null)
        &completion
    else
        null;
    const semantic_code_completion: ?*const assistant_presentation.CodeBlockCompletion = if (stream_ctx.semantic_presentation != null)
        &code_completion
    else
        null;
    const semantic_thematic_rule_completion: ?*const assistant_presentation.ThematicRuleCompletion = if (stream_ctx.semantic_presentation != null)
        &thematic_rule_completion
    else
        null;
    if (initial_prefix_to_emit) |prefix| {
        try stream_ctx.markdown.pushWithCompletions(alloc, prefix, &out, .{
            .table = table_completion,
            .code = semantic_code_completion,
            .thematic_rule = semantic_thematic_rule_completion,
        });
    }
    try stream_ctx.markdown.pushWithCompletions(alloc, chunk[start..], &out, .{
        .table = table_completion,
        .code = semantic_code_completion,
        .thematic_rule = semantic_thematic_rule_completion,
    });
    if (out.items.len == 0) return;
    try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = out.items });
    stream_ctx.recordTextOutput(out.items);
}

pub fn flushAssistantStream(stream_ctx: *StreamChunkContext) !void {
    try finishInlineVisuals(stream_ctx);
    try flushMarkdownOnly(stream_ctx);
}

fn flushMarkdownOnly(stream_ctx: *StreamChunkContext) !void {
    if (!stream_ctx.hooks.render_assistant_text) return;
    const alloc = stream_ctx.alloc;
    stream_ctx.initial_line_prefix.clearRetainingCapacity();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    var completion = assistant_presentation.TableCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticTable,
    };
    var code_completion = assistant_presentation.CodeBlockCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticCodeBlock,
    };
    var thematic_rule_completion = assistant_presentation.ThematicRuleCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticThematicRule,
    };
    const table_completion: ?*const assistant_presentation.TableCompletion = if (stream_ctx.semantic_presentation != null)
        &completion
    else
        null;
    const semantic_code_completion: ?*const assistant_presentation.CodeBlockCompletion = if (stream_ctx.semantic_presentation != null)
        &code_completion
    else
        null;
    const semantic_thematic_rule_completion: ?*const assistant_presentation.ThematicRuleCompletion = if (stream_ctx.semantic_presentation != null)
        &thematic_rule_completion
    else
        null;
    try stream_ctx.markdown.flushWithCompletions(alloc, &out, .{
        .table = table_completion,
        .code = semantic_code_completion,
        .thematic_rule = semantic_thematic_rule_completion,
    });
    if (out.items.len == 0) return;
    const text = if (stream_ctx.trailing_newline_count >= 2 and beginsFootnoteProjection(out.items))
        out.items[1..]
    else
        out.items;
    try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = text });
    stream_ctx.recordTextOutput(text);
}

fn beginsFootnoteProjection(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "\n\x1b[2m[");
}

fn deliverSemanticTable(raw: *anyopaque, table: TablePayload, out: *std.ArrayList(u8)) !void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(raw));

    if (out.items.len > 0) {
        try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = out.items });
        stream_ctx.recordTextOutput(out.items);
        out.clearRetainingCapacity();
    }

    const sink = stream_ctx.semantic_presentation.?;
    try sink.table(sink.ctx, table);
    stream_ctx.recordSemanticBoundary();
}

fn deliverSemanticCodeBlock(raw: *anyopaque, block: CodeBlockPayload, out: *std.ArrayList(u8)) !void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(raw));

    if (out.items.len > 0) {
        try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = out.items });
        stream_ctx.recordTextOutput(out.items);
        out.clearRetainingCapacity();
    }

    const sink = stream_ctx.semantic_presentation.?;
    try sink.code_block(sink.ctx, block);
    stream_ctx.recordSemanticBoundary();
}

fn deliverSemanticThematicRule(raw: *anyopaque, out: *std.ArrayList(u8)) !void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(raw));

    if (out.items.len > 0) {
        try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = out.items });
        stream_ctx.recordTextOutput(out.items);
        out.clearRetainingCapacity();
    }

    const sink = stream_ctx.semantic_presentation.?;
    try sink.thematic_rule(sink.ctx);
    stream_ctx.recordSemanticBoundary();
}

pub fn emitProviderLengthNotice(hooks: *const AgentRuntimeDeps, arena: Allocator, disposition: types.ProviderCompletionDisposition) !void {
    if (disposition != .length_limited) return;
    const line = try std.fmt.allocPrint(arena, "response hit provider length limit; output may be incomplete", .{});
    try hooks.push_system_notice(hooks.ctx, line);
}

pub fn finishLengthLimitedToolCallCompletion(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    completion: types.ModelCompletion,
    streamed_content_len: usize,
) ![]const u8 {
    const blocker = "Provider response hit the length limit, so I did not execute the returned tool calls. Latest partial response is preserved above; retry with a narrower prompt or inspect stored tool output before continuing.";

    const has_content = completion.content != null and completion.content.?.len > 0;
    const normalized = if (has_content) try normalizeAssistantTextForDisplay(arena, completion.content.?) else "";
    const rendered = if (normalized.len > 0)
        try std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ normalized, blocker })
    else
        blocker;

    if (!has_content or streamed_content_len == 0) {
        if (has_content) {
            try hooks.push_text(hooks.ctx, .{ .assistant_source = completion.content.? });
            try hooks.push_text(hooks.ctx, .{ .assistant_rendered = normalized });
            try hooks.push_text(hooks.ctx, .{ .operational = "\n\n" });
        }
        try hooks.push_text(hooks.ctx, .{ .operational = blocker });
        try hooks.push_text(hooks.ctx, .{ .operational = "\n" });
    } else {
        try hooks.push_text(hooks.ctx, .{ .operational = "\n" });
        try hooks.push_text(hooks.ctx, .{ .operational = blocker });
        try hooks.push_text(hooks.ctx, .{ .operational = "\n" });
    }
    return rendered;
}

pub fn normalizeAssistantTextForDisplay(alloc: Allocator, raw_text: []const u8) ![]u8 {
    const base = sanitizeAssistantText(raw_text);

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);

    var saw_visible_text = false;

    for (base) |byte| {
        if (!saw_visible_text and isTrimmedAssistantPrefixByte(byte)) {
            continue;
        }
        saw_visible_text = true;

        if (byte == '*') continue;

        if (byte == '`') continue;
        try out.writer.writeByte(byte);
    }

    const rendered = std.mem.trimEnd(u8, out.written(), " \t\r\n");
    const owned = try out.toOwnedSlice();
    if (rendered.len == owned.len) return owned;

    const trimmed = try mem_utils.dupe(alloc, rendered);
    mem_utils.free(alloc, owned);
    return trimmed;
}

pub fn textForCompletedPresentation(raw_text: []const u8, normalized_text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, raw_text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "```") or std.mem.startsWith(u8, trimmed, "~~~")) {
            return raw_text;
        }
    }
    return normalized_text;
}

test "completed presentation preserves fenced code while ordinary text stays normalized" {
    const fenced = "```\nconst hook = await resumeHook(token, { cleanup: true } as CleanupSignal);\n```";
    const tilde_fenced = "~~~zig\nconst hook = await resumeHook(token, { cleanup: true } as CleanupSignal);\n~~~";

    try std.testing.expectEqualStrings(
        fenced,
        textForCompletedPresentation(fenced, "const hook = await resumeHook(token, { cleanup: true } as CleanupSignal);"),
    );
    try std.testing.expectEqualStrings(
        tilde_fenced,
        textForCompletedPresentation(tilde_fenced, "const hook = await resumeHook(token, { cleanup: true } as CleanupSignal);"),
    );
    try std.testing.expectEqualStrings(
        "Hello",
        textForCompletedPresentation(" **Hello** ", "Hello"),
    );
}

fn isTrimmedAssistantPrefixByte(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

fn hasResponseLeadingIndentedCodePrefix(prefix: []const u8) bool {
    return prefix.len > 0 and (prefix[0] == '\t' or (prefix.len >= 4 and std.mem.eql(u8, prefix[0..4], "    ")));
}

const StreamCapture = struct {
    lifecycle_events: std.ArrayList(types.ToolLifecycleEvent) = .empty,
    source_spans: std.ArrayList([]u8) = .empty,
    text_spans: std.ArrayList([]u8) = .empty,
    tables: std.ArrayList(TablePayload) = .empty,
    code_blocks: std.ArrayList(assistant_presentation.CodeBlockPayload) = .empty,
    thematic_rule_count: usize = 0,
    presentation_order: std.ArrayList(PresentationEntry) = .empty,
    capture_alloc: Allocator = std.testing.allocator,

    fn deinit(self: *@This(), alloc: Allocator) void {
        for (self.lifecycle_events.items) |event| worker_runtime.freeToolLifecycleEvent(alloc, event);
        self.lifecycle_events.deinit(alloc);
        for (self.source_spans.items) |text| mem_utils.free(alloc, text);
        self.source_spans.deinit(alloc);
        for (self.text_spans.items) |text| mem_utils.free(alloc, text);
        self.text_spans.deinit(alloc);
        for (self.tables.items) |*table| table.deinit(alloc);
        self.tables.deinit(alloc);
        for (self.code_blocks.items) |*block| block.deinit(alloc);
        self.code_blocks.deinit(alloc);
        self.presentation_order.deinit(alloc);
    }

    fn hooks(self: *@This()) AgentRuntimeDeps {
        return .{
            .ctx = self,
            .tool_registry = test_tool_registry,
            .append_runtime_context = noopAppendRuntimeContext,
            .request_tool_permission = noopRequestPermission,
            .describe_tool_action = noopDescribeAction,
            .describe_tool_action_completed = noopDescribeAction,
            .describe_tool_action_denied = noopDescribeDenied,
            .permission_target_for_call = noopPermissionTarget,
            .execute_tool_call = noopExecute,
            .publish_committed_file_handoff = runtime_tool_contracts.skipCommittedFileHandoff,
            .propagate_history_turn = noopPropagateHistory,
            .propagate_grant = noopPropagateGrant,
            .push_event = captureEvent,
            .push_text = captureText,
            .push_tool_lifecycle = captureToolLifecycle,
            .push_diff_block = noopPushDiff,
            .push_system_notice = noopSystemNotice,
            .push_command_output_complete = noopCommandOutputComplete,
            .push_http_error = noopHttpError,
            .format_tool_execution_error = noopFormatError,
        };
    }

    fn semanticPresentationSink(self: *@This()) SemanticPresentationSink {
        return .{
            .ctx = self,
            .table = captureTable,
            .code_block = captureCodeBlock,
            .thematic_rule = captureThematicRule,
        };
    }

    fn noopAppendRuntimeContext(_: *anyopaque, _: Allocator, _: *std.ArrayList(ChatMessage)) !void {}
    fn noopRequestPermission(_: *anyopaque, _: Allocator, _: ToolCall, _: permission_auto_classifier.ReviewTurnContext, _: PermissionMode, _: []const PermissionGrant, _: ?runtime_tool_contracts.LiveToolAuthority, _: ?runtime_tool_contracts.LivePermissionRevalidation, _: []const []const u8, _: ?[]const u8) !command_admission.PermissionOutcome {
        return .{ .decision = .once, .execution_authority = .ordinary };
    }
    fn noopDescribeAction(_: *anyopaque, arena: Allocator, call: ToolCall, _: ?[]const u8, _: []const []const u8) ![]const u8 {
        return mem_utils.dupe(arena, call.name);
    }
    fn noopDescribeDenied(_: *anyopaque, arena: Allocator, call: ToolCall, _: ?[]const u8, label: []const u8, _: []const []const u8) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s} {s}", .{ label, call.name });
    }
    fn noopPermissionTarget(_: *anyopaque, arena: Allocator, _: ToolCall, _: []const []const u8) ![]const u8 {
        return mem_utils.dupe(arena, "");
    }
    fn noopExecute(_: *anyopaque, _: runtime_tool_contracts.ToolExecutionRequest) !ToolExecutionResult {
        return .{ .model_output = "" };
    }
    fn noopPropagateHistory(_: *anyopaque, _: HistoryTurn) !void {}
    fn noopPropagateGrant(_: *anyopaque, _: []const u8, _: []const u8) !void {}
    fn noopPushDiff(_: *anyopaque, _: DiffEntryPayload) !void {}
    fn noopSystemNotice(_: *anyopaque, _: []const u8) !void {}
    fn noopCommandOutputComplete(_: *anyopaque, _: ?types.ToolLifecycleId) !void {}
    fn noopHttpError(_: *anyopaque, _: Allocator, _: std.http.Status, _: []const u8, _: ?types.CredentialSource, _: ?[]const u8) !?@import("../../i18n/localized_text.zig").LocalizedText {
        return null;
    }
    fn noopFormatError(_: *anyopaque, arena: Allocator, _: []const u8, err: anyerror) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s}", .{@errorName(err)});
    }

    fn captureToolLifecycle(raw: *anyopaque, event: types.ToolLifecycleEvent) !void {
        const self: *StreamCapture = @ptrCast(@alignCast(raw));
        const owned = try worker_runtime.dupeToolLifecycleEvent(self.capture_alloc, event);
        errdefer worker_runtime.freeToolLifecycleEvent(self.capture_alloc, owned);
        try self.lifecycle_events.append(self.capture_alloc, owned);
    }

    fn captureEvent(_: *anyopaque, _: WorkerEvent) !void {}

    fn captureText(raw: *anyopaque, emission: runtime_deps.TextEmission) !void {
        const self: *StreamCapture = @ptrCast(@alignCast(raw));
        switch (emission) {
            .assistant_started => return,
            .assistant_source => |text| {
                try self.source_spans.ensureUnusedCapacity(self.capture_alloc, 1);
                const owned = try self.capture_alloc.dupe(u8, text);
                self.source_spans.appendAssumeCapacity(owned);
                return;
            },
            .assistant_rendered, .assistant_restarted, .operational => {},
        }

        const text = switch (emission) {
            .assistant_started => unreachable,
            .assistant_source => unreachable,
            .assistant_rendered => |text| text,
            .assistant_restarted => |text| text,
            .operational => |text| text,
        };

        try self.text_spans.ensureUnusedCapacity(self.capture_alloc, 1);
        try self.presentation_order.ensureUnusedCapacity(self.capture_alloc, 1);
        const owned = try self.capture_alloc.dupe(u8, text);
        self.text_spans.appendAssumeCapacity(owned);
        self.presentation_order.appendAssumeCapacity(.text);
    }

    fn captureTable(raw: *anyopaque, table: TablePayload) !void {
        const self: *StreamCapture = @ptrCast(@alignCast(raw));
        try self.tables.ensureUnusedCapacity(self.capture_alloc, 1);
        try self.presentation_order.ensureUnusedCapacity(self.capture_alloc, 1);
        self.tables.appendAssumeCapacity(table);
        self.presentation_order.appendAssumeCapacity(.table);
    }

    fn captureCodeBlock(raw: *anyopaque, block: assistant_presentation.CodeBlockPayload) !void {
        const self: *StreamCapture = @ptrCast(@alignCast(raw));
        try self.code_blocks.ensureUnusedCapacity(self.capture_alloc, 1);
        try self.presentation_order.ensureUnusedCapacity(self.capture_alloc, 1);
        self.code_blocks.appendAssumeCapacity(block);
        self.presentation_order.appendAssumeCapacity(.code_block);
    }

    fn captureThematicRule(raw: *anyopaque) !void {
        const self: *StreamCapture = @ptrCast(@alignCast(raw));
        try self.presentation_order.append(self.capture_alloc, .thematic_rule);
        self.thematic_rule_count += 1;
    }
};

const PresentationEntry = enum { text, table, code_block, thematic_rule };

test "streamed unknown tool start preserves the buffered stream boundary" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "buffered text");
    try onStreamToolStart(&stream_ctx, "unknown_1", "unknown_tool", null, null);

    try std.testing.expectEqualStrings("buffered text", stream_ctx.raw_text.items);
    // Only the finished words stream early; the open word stays buffered.
    try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
    try std.testing.expectEqualStrings("buffered ", capture.text_spans.items[0]);
    try std.testing.expectEqual(@as(usize, 0), capture.lifecycle_events.items.len);
}

test "streamed presentation preserves fragmented byte spans and raw capture" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, " \t");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);

    try streamAssistantChunk(&stream_ctx, "\n");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);

    try streamAssistantChunk(&stream_ctx, "first");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);

    try streamAssistantChunk(&stream_ctx, " line\n");
    try streamAssistantChunk(&stream_ctx, "second");
    try streamAssistantChunk(&stream_ctx, " line\n");

    try std.testing.expectEqualStrings(" \t\nfirst line\nsecond line\n", stream_ctx.raw_text.items);
    const expected_source_spans = [_][]const u8{ " \t", "\n", "first", " line\n", "second", " line\n" };
    try std.testing.expectEqual(expected_source_spans.len, capture.source_spans.items.len);
    for (expected_source_spans, capture.source_spans.items) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
    }
    try std.testing.expectEqual(@as(usize, 2), capture.text_spans.items.len);
    try std.testing.expectEqualStrings("first line\n", capture.text_spans.items[0]);
    try std.testing.expectEqualStrings("second line\n", capture.text_spans.items[1]);
}

test "code action streaming buffers split tags and keeps full source" {
    const alloc = std.testing.allocator;
    const source = "Plan.\n<reirin_code>return await tools.call('read_file', {});</reirin_code>";
    for (1..source.len) |split| {
        var capture = StreamCapture{};
        defer capture.deinit(alloc);
        var hooks = capture.hooks();
        var stream = StreamChunkContext{ .hooks = &hooks, .turn_id = 1, .alloc = alloc, .code_mode = true };
        defer stream.deinit();
        try streamAssistantChunk(&stream, source[0..split]);
        try flushAssistantStream(&stream);
        for (capture.text_spans.items) |span| try std.testing.expect(std.mem.findScalar(u8, span, '<') == null);
        try streamAssistantChunk(&stream, source[split..]);
        try flushAssistantStream(&stream);
        const rendered = try std.mem.join(alloc, "", capture.text_spans.items);
        defer alloc.free(rendered);
        const raw = try std.mem.join(alloc, "", capture.source_spans.items);
        defer alloc.free(raw);
        try std.testing.expectEqualStrings("Plan.\n", rendered);
        try std.testing.expectEqualStrings(source, raw);
        try std.testing.expectEqual(@as(usize, 2), capture.lifecycle_events.items.len);
    }
}

test "code action streaming preserves mid-line mentions and releases ambiguous prose" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "Use <reirin_code>return 1;</reirin_code> as an example.\n", "<reirin_coffee> is prose.\n", "Plan.\n<reirin_co" }) |source| {
        var capture = StreamCapture{};
        defer capture.deinit(alloc);
        var hooks = capture.hooks();
        var stream = StreamChunkContext{ .hooks = &hooks, .turn_id = 1, .alloc = alloc, .code_mode = true };
        defer stream.deinit();
        for (source, 0..) |_, index| try streamAssistantChunk(&stream, source[index .. index + 1]);
        try stream.complete_code_display();
        const rendered = try std.mem.join(alloc, "", capture.text_spans.items);
        defer alloc.free(rendered);
        try std.testing.expectEqualStrings(source, rendered);
        try std.testing.expectEqual(@as(usize, 0), capture.lifecycle_events.items.len);
    }
}

test "code action streaming hides malformed and repeated source with one terminal card" {
    const alloc = std.testing.allocator;
    for ([_]struct { source: []const u8, outcome: types.ToolOutcomeKind }{
        .{ .source = "Plan.\n<reirin_code invalid>SECRET", .outcome = .failed },
        .{ .source = "Plan.\n<reirin_code>SECRET</reirin_code>\n<reirin_code>SECRET</reirin_code>", .outcome = .completed },
    }) |case| {
        var capture = StreamCapture{};
        defer capture.deinit(alloc);
        var hooks = capture.hooks();
        var stream = StreamChunkContext{ .hooks = &hooks, .turn_id = 1, .alloc = alloc, .code_mode = true };
        defer stream.deinit();
        for (case.source, 0..) |_, index| try streamAssistantChunk(&stream, case.source[index .. index + 1]);
        try stream.finish_code_action(case.outcome);
        try stream.finish_code_action(.failed);
        const rendered = try std.mem.join(alloc, "", capture.text_spans.items);
        defer alloc.free(rendered);
        try std.testing.expectEqualStrings("Plan.\n", rendered);
        try std.testing.expectEqualStrings(case.source, stream.accepted_source());
        try std.testing.expectEqual(@as(usize, 3), capture.lifecycle_events.items.len);
        try std.testing.expectEqual(case.outcome, capture.lifecycle_events.items[2].terminal.outcome.kind);
    }
}

test "code action recovery keeps interrupted source in the failed card" {
    const alloc = std.testing.allocator;
    const source = "Plan.\n<reirin_code>return await tools.call('read_file', {});";
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hooks = capture.hooks();
    var stream = StreamChunkContext{ .hooks = &hooks, .turn_id = 1, .alloc = alloc, .code_mode = true };
    defer stream.deinit();

    try streamAssistantChunk(&stream, source);
    try stream.beginRecoveryAttempt();
    try streamAssistantChunk(&stream, "Recovered answer.\n");

    const terminal = capture.lifecycle_events.items[capture.lifecycle_events.items.len - 1].terminal;
    try std.testing.expectEqual(types.ToolOutcomeKind.failed, terminal.outcome.kind);
    try std.testing.expectEqualStrings(source, terminal.result.?);
}

test "source-only consumers preserve bytes without Markdown work across restart" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    hook_set.render_assistant_text = false;
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();
    const source = " \t\n# Heading\n[link](https://example.com)\n```zig\nconst n =";
    try streamAssistantChunk(&stream_ctx, source);
    try flushAssistantStream(&stream_ctx);
    try std.testing.expectEqualStrings(source, stream_ctx.accepted_source());
    try std.testing.expectEqualStrings(source, capture.source_spans.items[0]);
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);
    try std.testing.expectEqual(@as(usize, 0), capture.code_blocks.items.len);
    try stream_ctx.beginRecoveryAttempt();
    try streamAssistantChunk(&stream_ctx, "Replacement.");
    try flushAssistantStream(&stream_ctx);
    try std.testing.expectEqualStrings("Replacement.", stream_ctx.accepted_source());
    try std.testing.expectEqualStrings(source, stream_ctx.interrupted_source.items);
    try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
    try std.testing.expect(std.mem.find(u8, capture.text_spans.items[0], "Response interrupted") != null);
}

test "recovery starts a fresh response while retaining interrupted evidence" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "software");
    try stream_ctx.beginRecoveryAttempt();
    try std.testing.expectEqualStrings("", stream_ctx.accepted_source());
    try std.testing.expectEqualStrings("software", stream_ctx.interruption_source_or(""));
    try streamAssistantChunk(&stream_ctx, "2. A complete replacement.");
    try flushAssistantStream(&stream_ctx);
    try std.testing.expectEqualStrings("2. A complete replacement.", stream_ctx.accepted_source());
    try std.testing.expectEqualStrings("2. A complete replacement.", capture.source_spans.items[1]);

    try stream_ctx.beginRecoveryAttempt();
    try stream_ctx.beginRecoveryAttempt();
    try std.testing.expectEqualStrings("2. A complete replacement.", stream_ctx.interruption_source_or(""));
    try streamAssistantChunk(&stream_ctx, "2. A complete replacement.");
    try std.testing.expectEqualStrings("2. A complete replacement.", stream_ctx.accepted_source());
}

test "checkpoint recovery restarts Markdown without replaying an unfinished code fence" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    const partial = "Before code.\n```zig\nconst value =";
    try stream_ctx.restoreRecoverySource(partial, true);
    try std.testing.expectEqual(@as(usize, 0), capture.source_spans.items.len);
    try stream_ctx.beginRecoveryAttempt();
    const replacement = "```zig\nconst value = 2;\n```\nAfter code.\n";
    try streamAssistantChunk(&stream_ctx, replacement);
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqualStrings(replacement, stream_ctx.accepted_source());
    try std.testing.expectEqualStrings(partial, stream_ctx.interrupted_source.items);
    try std.testing.expectEqual(@as(usize, 1), capture.source_spans.items.len);
    try std.testing.expectEqualStrings(replacement, capture.source_spans.items[0]);
    try std.testing.expectEqual(@as(usize, 1), capture.code_blocks.items.len);
    try std.testing.expectEqualStrings("const value = 2;\n", capture.code_blocks.items[0].code);
    try std.testing.expectEqualStrings("After code.\n", capture.text_spans.items[capture.text_spans.items.len - 1]);
}

test "streamed hard breaks preserve raw source and EOF backslashes" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "hard\\");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);

    try streamAssistantChunk(&stream_ctx, "\n");
    try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
    try std.testing.expectEqualStrings("hard\n", capture.text_spans.items[0]);

    try streamAssistantChunk(&stream_ctx, "eof\\");
    try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqualStrings("hard\\\neof\\", stream_ctx.raw_text.items);
    try std.testing.expectEqual(@as(usize, 2), capture.text_spans.items.len);
    try std.testing.expectEqualStrings("eof\\", capture.text_spans.items[1]);
}

test "streamed setext heading waits for its underline and flushes before a tool" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "Streamed");
    try streamAssistantChunk(&stream_ctx, " title\n");
    try streamAssistantChunk(&stream_ctx, "--");
    try streamAssistantChunk(&stream_ctx, "-");
    try std.testing.expectEqual(@as(usize, 0), capture.text_spans.items.len);

    try onStreamToolStart(&stream_ctx, "read_1", "read_file", null, null);

    try std.testing.expectEqualStrings("Streamed title\n---", stream_ctx.raw_text.items);
    try std.testing.expectEqual(@as(usize, 0), capture.thematic_rule_count);
    try std.testing.expectEqual(@as(usize, 2), capture.text_spans.items.len);
    const shared_theme = @import("../../shared/theme.zig");
    const tone = shared_theme.roleStyle(.secondary);
    const expected_heading = try std.fmt.allocPrint(alloc, "{s}\x1b[1mStreamed title\x1b[22m{s}", .{ tone, shared_theme.closingFor(tone) });
    defer alloc.free(expected_heading);
    try std.testing.expectEqualStrings(expected_heading, capture.text_spans.items[0]);
    try std.testing.expectEqualStrings("\n", capture.text_spans.items[1]);
    try std.testing.expectEqualSlices(
        PresentationEntry,
        &.{ .text, .text },
        capture.presentation_order.items,
    );
}

test "streamed definition list retains source and clears before a tool" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "Sta");
    try streamAssistantChunk(&stream_ctx, "tus\n: **Run");
    try streamAssistantChunk(&stream_ctx, "ning**\n");
    try onStreamToolStart(&stream_ctx, "read_1", "read_file", null, null);
    try streamAssistantChunk(&stream_ctx, ": stale\n");
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqualStrings(
        "Status\n: **Running**\n: stale\n",
        stream_ctx.raw_text.items,
    );
    try std.testing.expectEqual(@as(usize, 2), capture.text_spans.items.len);
    try std.testing.expectEqualStrings(
        "Status\n\x1b[2m  \x1b[22m\x1b[1mRunning\x1b[22m\n",
        capture.text_spans.items[0],
    );
    try std.testing.expectEqualStrings(": stale\n", capture.text_spans.items[1]);
}

test "streamed footnotes retain raw source and flush before a tool" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "The deployment is stable[^status].\n");
    try streamAssistantChunk(
        &stream_ctx,
        "| Component | State |\n" ++
            "| --- | --- |\n" ++
            "| api | [^status] |\n",
    );
    try streamAssistantChunk(&stream_ctx, "[^status]: OBSERVER_FOOTNOTE_PROJECTION\n");
    try onStreamToolStart(&stream_ctx, "read_1", "read_file", null, null);

    try std.testing.expectEqualStrings(
        "The deployment is stable[^status].\n" ++
            "| Component | State |\n" ++
            "| --- | --- |\n" ++
            "| api | [^status] |\n" ++
            "[^status]: OBSERVER_FOOTNOTE_PROJECTION\n",
        stream_ctx.raw_text.items,
    );
    try std.testing.expectEqualSlices(
        PresentationEntry,
        &.{ .text, .table, .text },
        capture.presentation_order.items,
    );
    try std.testing.expect(std.mem.indexOf(u8, capture.text_spans.items[0], "\x1b[2m[1]\x1b[22m") != null);
    try std.testing.expectEqualStrings(
        "\n\x1b[2m[1] \x1b[22mOBSERVER_FOOTNOTE_PROJECTION\n",
        capture.text_spans.items[1],
    );
    try std.testing.expectEqual(@as(usize, 2), capture.lifecycle_events.items.len);
}

test "streamed footnotes keep one separator after a blank source line" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "The deployment is stable[^status].\n\n");
    try streamAssistantChunk(&stream_ctx, "[^status]: Deployment notes are deferred.\n");
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqual(@as(usize, 2), capture.text_spans.items.len);
    try std.testing.expectEqualStrings(
        "The deployment is stable\x1b[2m[1]\x1b[22m.\n\n",
        capture.text_spans.items[0],
    );
    try std.testing.expectEqualStrings(
        "\x1b[2m[1] \x1b[22mDeployment notes are deferred.\n",
        capture.text_spans.items[1],
    );
}

test "streamed leading indented code preserves fragmented spaces tabs and blank prefixes" {
    const cases = [_]struct { chunks: []const []const u8, raw: []const u8, code: []const u8, tail: ?[]const u8 }{
        .{ .chunks = &.{ "  ", "  const ready = true;\n", "After code.\n" }, .raw = "    const ready = true;\nAfter code.\n", .code = "const ready = true;\n", .tail = "After code.\n" },
        .{ .chunks = &.{"\t  const tabbed = true;\n"}, .raw = "\t  const tabbed = true;\n", .code = "  const tabbed = true;\n", .tail = null },
        .{ .chunks = &.{"\n    const blank_prefixed = true;\nAfter code.\n"}, .raw = "\n    const blank_prefixed = true;\nAfter code.\n", .code = "const blank_prefixed = true;\n", .tail = "After code.\n" },
    };
    const alloc = std.testing.allocator;
    for (cases) |case| {
        var capture = StreamCapture{};
        defer capture.deinit(alloc);
        var hook_set = capture.hooks();
        var stream_ctx = StreamChunkContext{
            .hooks = &hook_set,
            .semantic_presentation = capture.semanticPresentationSink(),
            .turn_id = 1,
            .alloc = alloc,
        };
        defer stream_ctx.deinit();
        for (case.chunks) |chunk| try streamAssistantChunk(&stream_ctx, chunk);
        try flushAssistantStream(&stream_ctx);
        try std.testing.expectEqualStrings(case.raw, stream_ctx.raw_text.items);
        try std.testing.expectEqual(@as(usize, 1), capture.code_blocks.items.len);
        try std.testing.expectEqualStrings("", capture.code_blocks.items[0].language);
        try std.testing.expectEqualStrings(case.code, capture.code_blocks.items[0].code);
        if (case.tail) |tail| {
            try std.testing.expectEqualStrings(tail, capture.text_spans.items[0]);
            try std.testing.expectEqualSlices(PresentationEntry, &.{ .code_block, .text }, capture.presentation_order.items);
        } else {
            try std.testing.expectEqualSlices(PresentationEntry, &.{.code_block}, capture.presentation_order.items);
        }
    }
}

test "streamed prefix without a code opener is discarded before a tool boundary" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "   ");
    try onStreamToolStart(&stream_ctx, "read_1", "read_file", "src/main.zig", null);
    try streamAssistantChunk(&stream_ctx, "after tool\n");

    try std.testing.expectEqualStrings("   after tool\n", stream_ctx.raw_text.items);
    try std.testing.expectEqual(@as(usize, 0), capture.code_blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1), capture.text_spans.items.len);
    try std.testing.expectEqualStrings("after tool\n", capture.text_spans.items[0]);
}

test "semantic tilde code block preserves split streamed text order" {
    const alloc = std.testing.allocator;
    var capture = StreamCapture{};
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "Before code.\n~~");
    try streamAssistantChunk(
        &stream_ctx,
        "~zig\n" ++
            "  const value = **1**;\n" ++
            "```\n" ++
            "~~~\n" ++
            "After code.\n",
    );
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqualStrings(
        "Before code.\n~~~zig\n  const value = **1**;\n```\n~~~\nAfter code.\n",
        stream_ctx.raw_text.items,
    );
    try std.testing.expectEqual(@as(usize, 1), capture.code_blocks.items.len);
    try std.testing.expectEqualStrings("zig", capture.code_blocks.items[0].language);
    try std.testing.expectEqualStrings("  const value = **1**;\n```\n", capture.code_blocks.items[0].code);
    try std.testing.expectEqualStrings("Before code.\n", capture.text_spans.items[0]);
    try std.testing.expectEqualStrings("After code.\n", capture.text_spans.items[1]);
    try std.testing.expectEqualSlices(
        PresentationEntry,
        &.{ .text, .code_block, .text },
        capture.presentation_order.items,
    );
}

fn checkStreamPresentationAllocationFailures(alloc: Allocator) !void {
    var capture = StreamCapture{ .capture_alloc = alloc };
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{ .hooks = &hook_set, .turn_id = 1, .alloc = alloc };
    defer stream_ctx.deinit();

    try streamAssistantChunk(&stream_ctx, "**rendered**\n");
    try streamAssistantChunk(&stream_ctx, "buffered **flush**");
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqualStrings(
        "**rendered**\nbuffered **flush**",
        stream_ctx.raw_text.items,
    );
    try std.testing.expectEqual(@as(usize, 3), capture.text_spans.items.len);
}

fn checkSemanticTableCaptureAllocationFailures(alloc: Allocator) !void {
    var capture = StreamCapture{ .capture_alloc = alloc };
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(
        &stream_ctx,
        "| Name | Count |\n" ++
            "|------|------:|\n" ++
            "| api  | 7     |\n",
    );
    try flushAssistantStream(&stream_ctx);

    try std.testing.expectEqual(@as(usize, 1), capture.tables.items.len);
}

fn checkSemanticCodeBlockCaptureAllocationFailures(alloc: Allocator) !void {
    var capture = StreamCapture{ .capture_alloc = alloc };
    defer capture.deinit(alloc);
    var hook_set = capture.hooks();
    var stream_ctx = StreamChunkContext{
        .hooks = &hook_set,
        .semantic_presentation = capture.semanticPresentationSink(),
        .turn_id = 1,
        .alloc = alloc,
    };
    defer stream_ctx.deinit();

    try streamAssistantChunk(
        &stream_ctx,
        "    const value = 1;\n" ++
            "after code\n",
    );

    try std.testing.expectEqual(@as(usize, 1), capture.code_blocks.items.len);
}

test "streamed text, table, and code block capture clean up every allocation failure" {
    const checks = .{
        checkStreamPresentationAllocationFailures,
        checkSemanticTableCaptureAllocationFailures,
        checkSemanticCodeBlockCaptureAllocationFailures,
    };
    inline for (checks) |check| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, check, .{});
    }
}

test "normalizeAssistantTextForDisplay removes leading blanks markdown emphasis backticks and trailing whitespace" {
    const alloc = std.testing.allocator;
    const normalized = try normalizeAssistantTextForDisplay(alloc, "\n\n\t **`Hello`** *world*  \n");
    defer alloc.free(normalized);

    try std.testing.expectEqualStrings("Hello world", normalized);
}
