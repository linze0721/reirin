//! Private Markdown trace artifacts and bounded tool-call diagnostics.
//! Local metrics use the requesting session's explicit telemetry context; native
//! provider search calls expose only the public web_search name and status.
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const diagnostics = @import("diagnostics.zig");
const tool_presentation = @import("../tooling/tool_presentation.zig");
const Locale = @import("../i18n/i18n.zig").Locale;
const messages = @import("../i18n/messages/app_commands.zig");
const session_title_generation = @import("../session/session_title_generation.zig");
const mcp_runtime = @import("../mcp/mcp_runtime.zig");

/// Caller owns the path. The destination must be an existing absolute directory.
pub fn writeTraceReportFileAt(alloc: std.mem.Allocator, contents: []const u8, tmp_dir: []const u8, now_ms: i64) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, tmp_dir, "/");
    const now_secs: i64 = @max(@divFloor(now_ms, 1000), 0);
    const epoch_secs: std.time.epoch.EpochSeconds = .{ .secs = @intCast(now_secs) };
    const day_seconds = epoch_secs.getDaySeconds();
    const year_day = epoch_secs.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    var attempts: u8 = 0;
    while (attempts < 8) : (attempts += 1) {
        var random_bytes: [6]u8 = undefined;
        io_mod.getIo().random(&random_bytes);
        const random_hex = std.fmt.bytesToHex(random_bytes, .lower);
        const path = try std.fmt.allocPrint(alloc, "{s}/reirin-trace-{d}-{d:0>2}-{d:0>2}-{d:0>2}{d:0>2}{d:0>2}-{s}.md", .{
            trimmed,
            year_day.year,
            month_day.month.numeric(),
            month_day.day_index + 1,
            day_seconds.getHoursIntoDay(),
            day_seconds.getMinutesIntoHour(),
            day_seconds.getSecondsIntoMinute(),
            random_hex,
        });
        errdefer mem_utils.free(alloc, path);

        var file = std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{
            .truncate = false,
            .exclusive = true,
            .permissions = io_mod.private_file_permissions,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => {
                mem_utils.free(alloc, path);
                continue;
            },
            else => return err,
        };
        defer file.close(io_mod.getIo());
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io_mod.getIo(), &buffer);
        try writeTraceTextNeutralized(&writer.interface, contents);
        try writer.interface.flush();
        try io_mod.syncFile(file);

        return path;
    }
    return error.PathAlreadyExists;
}

fn traceToolDisplayName(tool_name: []const u8) []const u8 {
    return if (tool_presentation.isProviderSearchAlias(tool_name))
        "web_search"
    else
        tool_name;
}

fn isTraceToolTokenByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn providerSearchAliasPrefixLen(token: []const u8) ?usize {
    var end: usize = 1;
    while (end <= token.len) : (end += 1) {
        if (!tool_presentation.isProviderSearchAlias(token[0..end])) continue;
        if (end == token.len or token[end] == '_') return end;
    }
    return null;
}

pub fn writeTraceTextNeutralized(writer: *std.Io.Writer, text: []const u8) !void {
    var token_start: usize = 0;
    var scan_index: usize = 0;
    var written_through: usize = 0;
    while (scan_index < text.len) {
        if (!isTraceToolTokenByte(text[scan_index])) {
            scan_index += 1;
            continue;
        }
        token_start = scan_index;
        while (scan_index < text.len and isTraceToolTokenByte(text[scan_index])) : (scan_index += 1) {}
        const alias_len = providerSearchAliasPrefixLen(text[token_start..scan_index]) orelse continue;
        try writer.writeAll(text[written_through..token_start]);
        try writer.writeAll("web_search");
        written_through = token_start + alias_len;
    }
    try writer.writeAll(text[written_through..]);
}

fn writeToolCallCompact(writer: *std.Io.Writer, call: diagnostics.ToolCallMetric) !void {
    try writeTraceTimestampUtc(writer, call.started_at_ms);
    try writer.print(" name={s} outcome={s} duration={d}ms", .{ traceToolDisplayName(call.name()), @tagName(call.outcome), call.duration_ms });
    if (call.subagent_id != 0) try writer.print(" source=subagent#{d}", .{call.subagent_id}) else try writer.writeAll(" source=parent");
    try writer.writeByte('\n');
}

const ProviderToolCallSummary = struct {
    call_id: []const u8,
    status: ?types.PersistedToolStatus,
};

fn findPersistedToolResult(
    execution: types.ExecutionMemory,
    call_id: []const u8,
) ?types.PersistedToolResult {
    for (execution.tool_steps) |step| {
        for (step.tool_results) |result| {
            if (std.mem.eql(u8, result.tool_call_id, call_id)) return result;
        }
    }
    return null;
}

fn projectProviderToolCalls(
    history: []const types.HistoryTurn,
    output: []ProviderToolCallSummary,
) usize {
    if (output.len == 0) return 0;
    var count: usize = 0;
    var next: usize = 0;
    for (history) |turn| {
        const execution: types.ExecutionMemory = switch (turn) {
            .assistant => |entry| entry.execution,
            .interrupted => |entry| entry.execution,
            .compacted_summary => continue,
        };
        for (execution.tool_steps) |step| {
            for (step.tool_calls) |call| {
                if (call.provenance != .provider_executed or
                    !tool_presentation.isProviderSearchAlias(call.name)) continue;
                output[next] = .{
                    .call_id = call.id,
                    .status = if (findPersistedToolResult(execution, call.id)) |result|
                        result.status
                    else
                        null,
                };
                next = (next + 1) % output.len;
                count = @min(count + 1, output.len);
            }
        }
    }
    if (count == output.len) std.mem.rotate(ProviderToolCallSummary, output, next);
    return count;
}

fn providerToolStatusLabel(status: ?types.PersistedToolStatus) []const u8 {
    return if (status) |value| switch (value) {
        .success => "ok",
        .failure => "err",
    } else "pending";
}

pub fn writeToolCallsSummary(
    selected: Locale,
    writer: *std.Io.Writer,
    alloc: std.mem.Allocator,
    ctx: telemetry.Context,
    history: []const types.HistoryTurn,
) !void {
    var buf: [diagnostics.tool_call_ring_capacity]diagnostics.ToolCallMetric = undefined;
    const n = diagnostics.snapshotToolCalls(ctx, &buf);
    var provider_buf: [diagnostics.tool_call_ring_capacity]ProviderToolCallSummary = undefined;
    const provider_n = projectProviderToolCalls(history, &provider_buf);
    if (n == 0 and provider_n == 0) {
        try writer.writeAll(messages.text(selected, .trace_tools_empty));
        return;
    }

    try writer.writeAll(messages.text(selected, .trace_tools_local));
    if (n == 0) {
        try writer.writeAll(messages.text(selected, .trace_tools_no_local));
    } else {
        var succeeded_count: u32 = 0;
        var rejected_count: u32 = 0;
        var command_failed_count: u32 = 0;
        var tool_failed_count: u32 = 0;
        var runtime_failed_count: u32 = 0;
        var total_ms: u64 = 0;
        for (buf[0..n]) |call| {
            switch (call.outcome) {
                .succeeded => succeeded_count += 1,
                .rejected => rejected_count += 1,
                .command_failed => command_failed_count += 1,
                .tool_failed => tool_failed_count += 1,
                .runtime_failed => runtime_failed_count += 1,
            }
            total_ms += call.duration_ms;
        }

        try writer.print(
            "last={d} succeeded={d} rejected={d} command_failed={d} tool_failed={d} runtime_failed={d} total={d}ms\n",
            .{ n, succeeded_count, rejected_count, command_failed_count, tool_failed_count, runtime_failed_count, total_ms },
        );
        const lifetime = diagnostics.toolCallLifetimeStats(ctx);
        try writer.print(
            "session: calls={d} succeeded={d} rejected={d} command_failed={d} tool_failed={d} runtime_failed={d} total_time={d}s\n",
            .{
                lifetime.total_calls,
                lifetime.countFor(.succeeded),
                lifetime.countFor(.rejected),
                lifetime.countFor(.command_failed),
                lifetime.countFor(.tool_failed),
                lifetime.countFor(.runtime_failed),
                lifetime.total_duration_ms / 1000,
            },
        );
        if (lifetime.total_calls > n) {
            try messages.format(
                writer,
                selected,
                .trace_tool_coverage,
                .{ n, lifetime.total_calls },
            );
        } else {
            try writer.writeAll(messages.text(selected, .trace_tool_complete));
        }
        if (succeeded_count != n) {
            try writer.writeAll(messages.text(selected, .trace_tool_failures));
            for (buf[0..n]) |call| {
                if (call.outcome == .succeeded) continue;
                try writeToolCallCompact(writer, call);
                try writeToolFieldBlock(writer, alloc, "args", call.args(), call.args_len, call.args_total_bytes);
                try writeToolFieldBlock(writer, alloc, "result", call.result(), call.result_len, call.result_total_bytes);
            }
            try writer.writeAll(messages.text(selected, .trace_tool_successes));
        } else {
            try writer.writeAll(messages.text(selected, .trace_tool_successes));
        }
        for (buf[0..n]) |call| {
            if (call.outcome != .succeeded) continue;
            try writeToolCallCompact(writer, call);
            try writeToolFieldBlock(writer, alloc, "args", call.args(), call.args_len, call.args_total_bytes);
            try writeToolResultPreview(writer, alloc, call.result(), call.result_total_bytes);
        }
    }

    try writer.writeAll(messages.text(selected, .trace_web_search));
    if (provider_n == 0) {
        try writer.writeAll(messages.text(selected, .trace_none_retained));
        return;
    }
    try writer.print("last={d}\n", .{provider_n});
    for (provider_buf[0..provider_n]) |call| {
        try writer.print(
            "name=web_search status={s}\n",
            .{providerToolStatusLabel(call.status)},
        );
    }
}

pub const SessionTitle = struct {
    setting: bool,
    /// Null while the session has no literal title yet.
    title: ?[]const u8,
    /// Joined attempts only; a running task is reported by `running`.
    last: *const session_title_generation.LastResult,
    /// Present while a task is spawned or being joined; the model may be empty
    /// when the task is mid-join and its fields are not readable.
    running: ?struct { model: []const u8, started_at_ms: i64 } = null,
};

/// The session's captured terminal environment and MCP server health, so a
/// shared trace shows which terminal host and servers the session ran under.
pub fn writeRuntimeContextSummary(
    selected: Locale,
    writer: *std.Io.Writer,
    alloc: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    mcp: ?*mcp_runtime.McpRuntime,
) !void {
    try writer.writeAll(messages.text(selected, .trace_context));
    try writer.print("TERM: {s}\n", .{environment.get("TERM") orelse "(unset)"});
    try writer.print("TERM_PROGRAM: {s}\n", .{environment.get("TERM_PROGRAM") orelse "(unset)"});
    try writer.print("LANG: {s}\n", .{environment.get("LANG") orelse "(unset)"});
    try writer.print("terminal_hosts: tmux={s} cmux={s}\n", .{
        if (environment.get("TMUX") != null) "true" else "false",
        if (environment.get("CMUX_WORKSPACE_ID") != null) "true" else "false",
    });
    const runtime = mcp orelse return writer.writeAll("mcp_servers: runtime not loaded\n");
    if (runtime.isDiscovering()) return writer.writeAll("mcp_servers: discovery in progress\n");
    var servers = try runtime.snapshotServerDiagnostics(alloc);
    defer servers.deinit(alloc);
    if (servers.items.len == 0) return writer.writeAll("mcp_servers: none\n");
    try writer.print("mcp_servers ({d}):\n", .{servers.items.len});
    for (servers.items) |server| {
        try writer.print("  - {s} state={s} status={s} tools={d} command=", .{ server.name, @tagName(server.state), @tagName(server.status), server.tool_count });
        try writeMaskedInline(writer, alloc, server.command);
        try writer.writeByte('\n');
        if (server.last_error) |err| {
            try writer.writeAll("    error: ");
            try writeMaskedInline(writer, alloc, err);
            try writer.writeByte('\n');
        }
    }
}

fn writeMaskedInline(writer: *std.Io.Writer, alloc: std.mem.Allocator, text: []const u8) !void {
    const masked = try text_utils.maskSecrets(alloc, text);
    defer if (masked.ptr != text.ptr) mem_utils.free(alloc, masked);
    try writer.writeAll(masked);
}

/// Renders the retained session title generation outcome so a shared trace can
/// explain why a session has no generated title.
pub fn writeSessionTitleSummary(selected: Locale, writer: *std.Io.Writer, alloc: std.mem.Allocator, session_id: []const u8, state: SessionTitle) !void {
    try writer.writeAll(messages.text(selected, .trace_session_title));
    try writer.print("setting: {s}\n", .{if (state.setting) "true" else "false"});
    if (state.title) |title| {
        const masked = try text_utils.maskSecrets(alloc, title);
        defer if (masked.ptr != title.ptr) mem_utils.free(alloc, masked);
        try writer.writeAll("title: ");
        try writeTraceTextNeutralized(writer, masked);
        try writer.writeByte('\n');
    } else try writer.writeAll("title: (none)\n");
    if (state.running) |running| {
        try writer.print("generation: status=running session={s}", .{session_id});
        if (running.model.len > 0) try writer.print(" model={s}", .{running.model});
        if (running.started_at_ms > 0) {
            const elapsed = io_mod.milliTimestamp() - running.started_at_ms;
            if (elapsed >= 0) try writer.print(" elapsed={d}ms", .{elapsed});
        }
        try writer.writeByte('\n');
        return;
    }
    const last = state.last;
    try writer.print("generation: status={s}", .{@tagName(last.status)});
    if (last.sessionId().len > 0) try writer.print(" session={s}", .{last.sessionId()});
    if (last.model().len > 0) try writer.print(" model={s}", .{last.model()});
    if (last.reason) |reason| try writer.print(" reason={s}", .{@tagName(reason)});
    if (last.detail.len > 0) try writer.print(" detail={s}", .{last.detail});
    if (last.elapsed_ms >= 0) try writer.print(" elapsed={d}ms", .{last.elapsed_ms});
    try writer.writeByte('\n');
}

/// Reads the requesting session's always-on sink, not daemon-global state.
pub fn writeSessionDiagnostics(selected: Locale, writer: *std.Io.Writer, alloc: std.mem.Allocator, ctx: telemetry.Context, title_generation: *const session_title_generation.LastResult) !void {
    var events: [diagnostics.compaction_ring_capacity]diagnostics.CompactionEvent = undefined;
    const total = diagnostics.snapshotCompactionEvents(ctx, &events);
    try writer.writeAll(messages.text(selected, .trace_problems));
    var problem_count: usize = 0;
    var problems: [diagnostics.problem_capacity]diagnostics.Problem = undefined;
    const count = diagnostics.snapshotProblems(ctx, &problems);
    for (problems[0..count]) |*problem| {
        try writer.writeAll("- ");
        try writeTraceTimestampUtc(writer, problem.t);
        try writer.print(" level={s} scope={s} ", .{ @tagName(problem.level), problem.scope() });
        try writeTraceTextNeutralized(writer, problem.body());
        try writer.writeByte('\n');
        problem_count += 1;
    }
    var reported: usize = 0;
    var index = total;
    while (index > 0 and reported < 3) {
        index -= 1;
        const event = &events[index];
        if (!event.failed) continue;
        try writer.writeAll(messages.text(selected, .trace_compaction_problem));
        try writer.print("{s}", .{event.name()});
        if (event.turn_id != 0) try writer.print(" turn_id={d}", .{event.turn_id});
        if (event.detail_len != 0) {
            try writer.writeAll(" detail=");
            try writeTraceTextNeutralized(writer, text_utils.utf8PrefixByBytes(event.detail(), 160));
            if (event.detail_len > 160) try writer.writeAll(" ...");
        }
        try writer.writeByte('\n');
        reported += 1;
    }
    if (title_generation.status == .failed or title_generation.status == .dropped) {
        problem_count += 1;
        try messages.format(writer, selected, .trace_title_generation, .{@tagName(title_generation.status)});
        if (title_generation.reason) |reason| try writer.print(" reason={s}", .{@tagName(reason)});
        if (title_generation.detail.len > 0) try writer.print(" detail={s}", .{title_generation.detail});
        try writer.writeByte('\n');
    }
    if (problem_count == 0 and reported == 0) try writer.writeAll(messages.text(selected, .trace_none));
    try writeLastShutdownSection(selected, writer, alloc);

    try writer.writeAll(messages.text(selected, .trace_compaction));
    if (total == 0) {
        try writer.writeAll(messages.text(selected, .trace_none));
    } else {
        var failed: usize = 0;
        for (events[0..total]) |event| if (event.failed) {
            failed += 1;
        };
        try writer.print("last={d} failed={d}", .{ total, failed });
        const overwritten = events[0].sequence -| 1;
        if (overwritten > 0) try writer.print(" overwritten_before={d}", .{overwritten});
        try writer.writeAll(messages.text(selected, .trace_always_recorded));
        const start = total -| 24;
        if (start != 0) try messages.format(writer, selected, .trace_older_events, .{start});
        for (events[start..total]) |*event| {
            try writeTraceTimestampUtc(writer, event.timestamp_ms);
            try writer.print(" event={s}", .{event.name()});
            if (event.turn_id != 0) try writer.print(" turn_id={d}", .{event.turn_id});
            if (event.step_id != 0) try writer.print(" step_id={d}", .{event.step_id});
            if (event.subagent_id != 0) try writer.print(" subagent_id={d}", .{event.subagent_id});
            if (event.failed) try writer.writeAll(" failed");
            if (event.detail_len != 0) {
                try writer.writeByte(' ');
                try writeTraceTextNeutralized(writer, text_utils.utf8PrefixByBytes(event.detail(), 300));
            }
            if (event.truncated or event.detail_len > 300) try writer.writeAll(" ...");
            try writer.writeByte('\n');
        }
    }
    var path_buffer: [telemetry.max_path_bytes]u8 = undefined;
    if (telemetry.currentPath(ctx, &path_buffer)) |path| try writeTraceLogTail(selected, writer, alloc, path);
}

/// The terminal client's Renderer State section, as main writes it.
pub fn writeRendererState(selected: Locale, writer: *std.Io.Writer, alloc: std.mem.Allocator, shell: anytype) !void {
    const transcript_commit = shell.transcriptCommitDiagnostic();
    try writer.writeAll(messages.text(selected, .trace_renderer));
    try writer.print(
        "layout: cols={d} rows={d} content_bottom={d} divider_top={d} input_row={d}\n",
        .{ shell.layout.cols, shell.layout.rows, shell.layout.content_bottom, shell.layout.divider_top_row, shell.layout.input_row },
    );
    try writer.print(
        "cursor: row={d} col={d} viewport_top={d} owned_top={d} last_visible_top={d} last_start_line={d} partial_skip={d}\n",
        .{ shell.cursor_row, shell.cursor_col, shell.viewport_top_row, shell.owned_top_row, shell.last_visible_transcript_top_row, shell.last_visible_transcript_start_line, shell.last_visible_transcript_partial_skip_rows },
    );
    try writer.print(
        "transcript: bytes={d} entries={d} last_rendered_cols={d} dirty={} has_painted={} commit_state={s} committed_start_line={d} pending_compact={}\n",
        .{ shell.transcript.items.len, shell.entries.items.len, shell.last_rendered_cols, shell.transcript_band_dirty, shell.has_painted_transcript, @tagName(transcript_commit.state), transcript_commit.stable_start_line orelse 0, shell.pending_scroll_compact },
    );
    try writer.print(
        "projection: view={d} history={d} total_rows={d} source_bytes={d} recovery={} catchup={}\n",
        .{ transcript_commit.visual_offset, transcript_commit.history_visual_offset, transcript_commit.total_visual_rows, transcript_commit.source_bytes, shell.normalBufferRecoveryPending(), shell.historyCatchupPending() },
    );
    try writer.print("replaceable: active={} row={d} start={d}\n", .{ shell.replaceable_last_line, shell.replaceable_row, shell.replaceable_start });
    const grid = shell.shadow_vt orelse return writer.writeAll("shadow_grid: unavailable\n");
    try writer.print(
        "shadow_grid: cols={d} rows={d} cursor={d},{d} visible={} sync_active={}\n",
        .{ grid.cols, grid.rows, grid.cursor_row, grid.cursor_col, grid.cursor_visible, grid.sync_active },
    );
    try writer.writeAll("shadow_grid_visible_rows:\n");
    var emitted_any = false;
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(grid.alloc);
    var row: u16 = 1;
    while (row <= grid.rows) : (row += 1) {
        row_text.clearRetainingCapacity();
        try grid.rowTextTrimmed(row, &row_text);
        const trimmed = std.mem.trimEnd(u8, row_text.items, " \t\r");
        if (trimmed.len == 0) continue;
        emitted_any = true;
        try writer.print("  {d:0>3}: ", .{row});
        try writeMaskedInline(writer, alloc, trimmed);
        try writer.writeByte('\n');
    }
    if (!emitted_any) try writer.writeAll("  (empty)\n");
}

/// The terminal client's Recent Renderer Events, read from its own log.
pub fn writeRendererEvents(selected: Locale, writer: *std.Io.Writer, alloc: std.mem.Allocator) !void {
    var events: [diagnostics.render_ring_capacity]diagnostics.RenderEvent = undefined;
    const count = diagnostics.snapshotRenderEvents(.{}, &events);
    try writer.writeAll(messages.text(selected, .trace_renderer_events));
    try writer.writeAll(messages.text(selected, .trace_renderer_description));
    if (count == 0) return writer.writeAll(messages.text(selected, .trace_none));
    try writer.print("retained={d} capacity={d} overwritten_before={d}\n", .{ count, diagnostics.render_ring_capacity, events[0].sequence -| 1 });
    for (events[0..count]) |*event| {
        try writeTraceTimestampUtc(writer, event.timestamp_ms);
        try writer.print(" seq={d} kind={s} ", .{ event.sequence, @tagName(event.kind) });
        try writeMaskedInline(writer, alloc, event.detail());
        if (event.truncated) try writer.writeAll(" [truncated]");
        try writer.writeByte('\n');
    }
}

pub const client_sections_max_bytes: usize = 64 * 1024;

/// Writes the requesting terminal client's own sections. They are untrusted:
/// bounded, UTF-8 only, and stripped of control characters other than line
/// breaks and tabs before the report's usual masking.
pub fn writeClientSections(writer: *std.Io.Writer, sections: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(sections)) return error.InvalidParams;
    const kept = text_utils.utf8PrefixByBytes(sections, client_sections_max_bytes);
    var view = std.unicode.Utf8View.initUnchecked(kept);
    var it = view.iterator();
    while (it.nextCodepointSlice()) |slice| {
        const code = std.unicode.utf8Decode(slice) catch unreachable;
        if (code == '\n' or code == '\t' or (code >= 0x20 and code != 0x7f and (code < 0x80 or code > 0x9f))) {
            try writer.writeAll(slice);
        } else try writer.print("\\u{{{x}}}", .{code});
    }
    if (kept.len < sections.len) try writer.print("\n(client sections cut at {d} of {d} bytes)\n", .{ kept.len, sections.len });
}

fn writeTraceLogTail(selected: Locale, writer: *std.Io.Writer, alloc: std.mem.Allocator, path: []const u8) !void {
    telemetry.flush();
    var file = std.Io.Dir.cwd().openFile(io_mod.getIo(), path, .{}) catch return;
    defer file.close(io_mod.getIo());
    const stat = file.stat(io_mod.getIo()) catch return;
    if (stat.kind != .file or stat.size == 0) return;
    var buffer: [6 * 1024]u8 = undefined;
    const size: usize = @intCast(@min(stat.size, buffer.len));
    const offset = stat.size - size;
    const n = file.readPositionalAll(io_mod.getIo(), buffer[0..size], offset) catch return;
    if (n == 0) return;
    try messages.format(writer, selected, .trace_tail_header, .{ path, n });
    try writer.writeAll(messages.text(selected, .trace_tail_masking));
    if (offset != 0) try writer.writeAll(messages.text(selected, .trace_tail_truncated));
    var lines: [80][]const u8 = undefined;
    var count: usize = 0;
    var next: usize = 0;
    var it = std.mem.splitScalar(u8, buffer[0..n], '\n');
    // A cut record may begin inside private content or a multibyte character.
    if (offset != 0) _ = it.next();
    while (it.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        lines[next] = trimmed;
        next = (next + 1) % lines.len;
        count = @min(count + 1, lines.len);
    }
    if (count == lines.len) std.mem.rotate([]const u8, &lines, next);
    for (lines[0..count]) |line| {
        const masked = try text_utils.maskSecrets(alloc, line);
        defer if (masked.ptr != line.ptr) mem_utils.free(alloc, masked);
        const visible = text_utils.utf8PrefixByBytes(masked, 300);
        try writeTraceTextNeutralized(writer, visible);
        if (visible.len < masked.len) try writer.writeAll(" ...");
        try writer.writeByte('\n');
    }
}

fn writeToolResultPreview(writer: *std.Io.Writer, alloc: std.mem.Allocator, body: []const u8, total_bytes: u32) !void {
    if (total_bytes == 0) return;
    const raw_trimmed = std.mem.trim(u8, body, " \t\r\n");
    const masked = try text_utils.maskSecrets(alloc, raw_trimmed);
    defer if (masked.ptr != raw_trimmed.ptr) mem_utils.free(alloc, masked);
    const trimmed = std.mem.trim(u8, masked, " \t\r\n");
    if (trimmed.len == 0) return;

    const preview = firstUsefulPreviewLine(trimmed);
    try writer.writeAll("  result_preview: ");
    if (preview.len > 180) {
        try writer.writeAll(preview[0..180]);
        try writer.writeAll(" ...");
    } else {
        try writer.writeAll(preview);
    }
    if (total_bytes > preview.len) try writer.print(" ({d} bytes total)", .{total_bytes});
    try writer.writeByte('\n');
}

fn firstUsefulPreviewLine(text: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (std.mem.eql(u8, trimmed, ":")) continue;
        return trimmed;
    }
    return text[0..@min(text.len, 180)];
}

fn writeToolFieldBlock(writer: *std.Io.Writer, alloc: std.mem.Allocator, label: []const u8, body: []const u8, body_len: u16, total_bytes: u32) !void {
    if (total_bytes == 0) return;
    const raw_trimmed = std.mem.trim(u8, body, " \t\r\n");
    const masked = try text_utils.maskSecrets(alloc, raw_trimmed);
    defer if (masked.ptr != raw_trimmed.ptr) mem_utils.free(alloc, masked);
    const trimmed = std.mem.trim(u8, masked, " \t\r\n");
    if (trimmed.len == 0) return;

    if (std.mem.findScalar(u8, trimmed, '\n') == null) {
        try writer.print("  {s}: {s}", .{ label, trimmed });
        if (total_bytes > body_len) {
            try writer.print(" ... ({d} more bytes)", .{total_bytes - body_len});
        }
        try writer.writeByte('\n');
        return;
    }

    try writer.print("  {s}:\n", .{label});
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    while (it.next()) |line| {
        try writer.print("    {s}\n", .{std.mem.trimEnd(u8, line, " \t\r")});
    }
    if (total_bytes > body_len) {
        try writer.print("    ... ({d} more bytes)\n", .{total_bytes - body_len});
    }
}

fn writeLastShutdownSection(selected: Locale, writer: *std.Io.Writer, alloc: std.mem.Allocator) !void {
    try writer.writeAll(messages.text(selected, .trace_shutdown));
    const report = diagnostics.latestShutdown(alloc) orelse {
        try writer.writeAll(messages.text(selected, .trace_none));
        return;
    };
    try writer.print("total_ms={d}", .{report.total_ms});
    if (report.recorded_at_ms >= 0) {
        const epoch_secs: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divFloor(report.recorded_at_ms, 1000)) };
        const day_seconds = epoch_secs.getDaySeconds();
        const year_day = epoch_secs.getEpochDay().calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        try writer.print(" recorded={d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
            year_day.year,                 month_day.month.numeric(),        month_day.day_index + 1,
            day_seconds.getHoursIntoDay(), day_seconds.getMinutesIntoHour(), day_seconds.getSecondsIntoMinute(),
        });
    }
    try writer.writeByte('\n');
    for (report.stages[0..report.stages_len]) |*stage| {
        try writer.print("- {s} step_ms={d}\n", .{ stage.name(), stage.step_ms });
    }
}

fn writeTraceTimestampUtc(writer: *std.Io.Writer, ms: i64) !void {
    if (ms <= 0) {
        try writer.writeAll("[----------T--:--:--Z]");
        return;
    }
    const secs: u64 = @intCast(@divFloor(ms, 1000));
    const ms_part: u64 = @intCast(@mod(ms, 1000));
    const epoch_secs: std.time.epoch.EpochSeconds = .{ .secs = @intCast(secs) };
    const day_seconds = epoch_secs.getDaySeconds();
    const year_day = epoch_secs.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    try writer.print("[{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z]", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
        ms_part,
    });
}

test "trace report file uses private randomized markdown path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try writeTraceReportFileAt(alloc, "hello\n", root, 0);
    defer alloc.free(path);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};

    try std.testing.expect(std.mem.startsWith(u8, path, root));
    try std.testing.expect(std.mem.find(u8, path, "/reirin-trace-1970-01-01-000000-") != null);
    try std.testing.expect(std.mem.endsWith(u8, path, ".md"));

    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, path, .{});
    defer file.close(std.testing.io);
    const stat = try file.stat(std.testing.io);
    try std.testing.expectEqual(@as(u64, 6), stat.size);
    const other_path = try writeTraceReportFileAt(alloc, "hello\n", root, 0);
    defer alloc.free(other_path);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, other_path) catch {};
    try std.testing.expect(!std.mem.eql(u8, path, other_path));
    if (@import("builtin").os.tag != .windows) {
        try std.testing.expectEqual(@as(std.posix.mode_t, 0), stat.permissions.toMode() & 0o077);
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }
}

const TraceReportFixture = struct {
    tmp: std.testing.TmpDir,
    path: []u8,
    previous: [telemetry.max_path_bytes]u8 = undefined,
    previous_len: usize = 0,

    fn init(bytes: []const u8) !TraceReportFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "telemetry.jsonl", .data = bytes });
        const path = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "telemetry.jsonl");
        var fixture: TraceReportFixture = .{ .tmp = tmp, .path = path };
        fixture.previous_len = telemetry.logPathOverride(&fixture.previous).len;
        telemetry.setLogPath(path);
        return fixture;
    }

    fn deinit(self: *TraceReportFixture) void {
        telemetry.setLogPath(self.previous[0..self.previous_len]);
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }
};

test "trace client sections are bounded UTF-8 without terminal controls" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeClientSections(&out.writer, "\n## Renderer State\nrow\x1b[2J\tok\u{9b}\n");
    try std.testing.expectEqualStrings("\n## Renderer State\nrow\\u{1b}[2J\tok\\u{9b}\n", out.written());
    try std.testing.expectError(error.InvalidParams, writeClientSections(&out.writer, "bad \xff"));

    out.clearRetainingCapacity();
    const long = try std.testing.allocator.alloc(u8, client_sections_max_bytes + 10);
    defer std.testing.allocator.free(long);
    @memset(long, 'x');
    try writeClientSections(&out.writer, long);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "(client sections cut at 65536 of 65546 bytes)\n"));
    try std.testing.expectEqual(client_sections_max_bytes + "\n(client sections cut at 65536 of 65546 bytes)\n".len, out.written().len);
}

test "trace runtime context reads the session's captured terminal environment" {
    const alloc = std.testing.allocator;
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("TERM", "tmux-256color");
    try environment.put("TMUX", "/tmp/tmux-0/default,1,0");
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeRuntimeContextSummary(.en, &out.writer, alloc, &environment, null);
    try std.testing.expectEqualStrings(
        "\n## Runtime Context\nTERM: tmux-256color\nTERM_PROGRAM: (unset)\nLANG: (unset)\nterminal_hosts: tmux=true cmux=false\nmcp_servers: runtime not loaded\n",
        out.written(),
    );
}

test "trace tool calls preserve outcomes and mask obvious secrets" {
    const alloc = std.testing.allocator;
    var fixture = try TraceReportFixture.init(
        \\{"type":"span","t":1000,"ms":1,"name":"execute_tool read_file","status":"ok","attrs":{"reirin.tool.outcome":"succeeded"}}
        \\{"type":"span","t":1001,"ms":1,"name":"execute_tool edit_file","status":"error","attrs":{"reirin.tool.outcome":"rejected"}}
        \\{"type":"span","t":1002,"ms":1,"name":"execute_tool shell","status":"error","attrs":{"reirin.tool.outcome":"command_failed"}}
        \\{"type":"span","t":1003,"ms":1,"name":"execute_tool read_file","status":"error","attrs":{"reirin.tool.outcome":"tool_failed"}}
        \\{"type":"span","t":1004,"ms":1,"name":"execute_tool run_command","status":"error","attrs":{"reirin.tool.outcome":"runtime_failed","reirin.subagent_id":3,"gen_ai.tool.call.arguments":"AI_GATEWAY_API_KEY=abcdefghijklmnop zig build","gen_ai.tool.call.result":"failed with PASSWORD=abcdefghijklmnop"}}
    );
    defer fixture.deinit();

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeToolCallsSummary(.en, &out.writer, alloc, .{}, &.{});
    const text = out.written();

    try std.testing.expect(std.mem.find(u8, text, "last=5 succeeded=1 rejected=1 command_failed=1 tool_failed=1 runtime_failed=1") != null);
    try std.testing.expect(std.mem.find(u8, text, "name=edit_file outcome=rejected") != null);
    try std.testing.expect(std.mem.find(u8, text, "name=shell outcome=command_failed") != null);
    try std.testing.expect(std.mem.find(u8, text, "name=read_file outcome=tool_failed") != null);
    try std.testing.expect(std.mem.find(u8, text, "name=run_command outcome=runtime_failed") != null);
    const non_success_pos = std.mem.find(u8, text, "name=run_command") orelse return error.TestExpectedEqual;
    const success_pos = std.mem.find(u8, text, "name=read_file outcome=succeeded") orelse return error.TestExpectedEqual;
    try std.testing.expect(non_success_pos < success_pos);
    try std.testing.expect(std.mem.find(u8, text, "source=subagent#3") != null);
    try std.testing.expect(std.mem.find(u8, text, "abcdefghijklmnop") == null);
    try std.testing.expect(std.mem.find(u8, text, "AI_GATEWAY_API_KEY=[redacted]") != null);
    try std.testing.expect(std.mem.find(u8, text, "PASSWORD=[redacted]") != null);
}

test "trace web search calls hide provider names and payloads" {
    const alloc = std.testing.allocator;
    var fixture = try TraceReportFixture.init("");
    defer fixture.deinit();

    var calls = [_]types.ToolCall{
        .{
            .id = "call_exa",
            .name = "exa_search",
            .arguments_json = "{\"query\":\"PROVIDER_ARGUMENT_SECRET\"}",
            .provenance = .provider_executed,
        },
        .{
            .id = "call_parallel",
            .name = "parallel_search",
            .arguments_json = "{}",
            .provenance = .provider_executed,
        },
        .{
            .id = "call_pending",
            .name = "perplexity_search",
            .arguments_json = "{}",
            .provenance = .provider_executed,
        },
        .{
            .id = "call_local",
            .name = "read_file",
            .arguments_json = "{}",
            .provenance = .reirin_local,
        },
    };
    var results = [_]types.PersistedToolResult{
        .{
            .tool_call_id = @constCast("call_parallel"),
            .tool_name = @constCast("parallel_search"),
            .status = .failure,
            .output = @constCast("PROVIDER_RESULT_SECRET"),
            .output_bytes = 22,
            .stored_output_bytes = 22,
            .provider_native = true,
        },
        .{
            .tool_call_id = @constCast("call_exa"),
            .tool_name = @constCast("exa_search"),
            .status = .success,
            .output = @constCast("{\"results\":[]}"),
            .output_bytes = 14,
            .stored_output_bytes = 14,
            .provider_native = true,
        },
    };
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = &calls,
        .tool_results = &results,
    }};
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("search") },
        .assistant = @constCast("answer"),
        .execution = .{ .tool_steps = &steps },
    } }};

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeToolCallsSummary(.en, &out.writer, alloc, .{}, &history);
    const text = out.written();

    try std.testing.expect(std.mem.find(u8, text, "name=web_search status=ok") != null);
    try std.testing.expect(std.mem.find(u8, text, "name=web_search status=err") != null);
    try std.testing.expect(std.mem.find(u8, text, "name=web_search status=pending") != null);
    try std.testing.expect(std.mem.find(u8, text, "call_id=") == null);
    try std.testing.expect(std.mem.find(u8, text, "exa_search") == null);
    try std.testing.expect(std.mem.find(u8, text, "parallel_search") == null);
    try std.testing.expect(std.mem.find(u8, text, "perplexity_search") == null);
    try std.testing.expect(std.mem.find(u8, text, "name=read_file") == null);
    try std.testing.expect(std.mem.find(u8, text, "PROVIDER_ARGUMENT_SECRET") == null);
    try std.testing.expect(std.mem.find(u8, text, "PROVIDER_RESULT_SECRET") == null);
    try std.testing.expect(std.mem.find(u8, text, "(none recorded)") == null);
}

test "trace text normalizes internal search aliases" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeTraceTextNeutralized(
        &out.writer,
        "name=exa_search call_id=exa_search_0 fallback=parallel_search legacy=perplexity_search visible=web_search",
    );

    try std.testing.expectEqualStrings(
        "name=web_search call_id=web_search_0 fallback=web_search legacy=web_search visible=web_search",
        out.written(),
    );
}

test "trace provider tool projection keeps the most recent bounded calls" {
    const alloc = std.testing.allocator;
    var fixture = try TraceReportFixture.init("");
    defer fixture.deinit();
    var calls: [diagnostics.tool_call_ring_capacity + 1]types.ToolCall = undefined;
    for (&calls, 0..) |*call, index| {
        call.* = .{
            .id = if (index == 0)
                "oldest"
            else if (index + 1 == calls.len)
                "newest"
            else
                "middle",
            .name = "exa_search",
            .arguments_json = "{}",
            .provenance = .provider_executed,
        };
    }
    var results = [_]types.PersistedToolResult{
        .{ .tool_call_id = @constCast("oldest"), .tool_name = @constCast("exa_search"), .status = .failure, .output = @constCast(""), .output_bytes = 0, .stored_output_bytes = 0, .provider_native = true },
        .{ .tool_call_id = @constCast("newest"), .tool_name = @constCast("exa_search"), .status = .success, .output = @constCast(""), .output_bytes = 0, .stored_output_bytes = 0, .provider_native = true },
    };
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("search") },
        .assistant = @constCast("answer"),
        .execution = .{ .tool_steps = &steps },
    } }};
    var summaries: [diagnostics.tool_call_ring_capacity]ProviderToolCallSummary = undefined;

    const count = projectProviderToolCalls(&history, &summaries);

    try std.testing.expectEqual(diagnostics.tool_call_ring_capacity, count);
    try std.testing.expectEqualStrings("middle", summaries[0].call_id);
    try std.testing.expectEqualStrings("newest", summaries[count - 1].call_id);
    try std.testing.expectEqual(@as(usize, 0), projectProviderToolCalls(&history, &.{}));
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeToolCallsSummary(.en, &out.writer, alloc, .{}, &history);
    try std.testing.expectEqual(diagnostics.tool_call_ring_capacity - 1, std.mem.count(u8, out.written(), "name=web_search status=pending\n"));
    try std.testing.expect(std.mem.find(u8, out.written(), "name=web_search status=err") == null);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "name=web_search status=ok\n"));
}
