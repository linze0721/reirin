const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const tool_contracts = @import("../agent/runtime/tool_contracts.zig");
const diff_mod = @import("../output/diff.zig");
const committed_files_mod = @import("committed_files.zig");
const file_mutation = @import("file_mutation.zig");
const file_mutation_contract = @import("file_mutation_contract.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_result_limits = @import("tool_result_limits.zig");
const types = @import("../shared/types.zig");
const code_result_schema = @import("code_result_schema.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const ToolExecutionResult = tool_contracts.ToolExecutionResult;
const max_file_mutation_success_bytes: usize = 12 * 1024;

const FileMutationPrepareError = @typeInfo(
    @typeInfo(@TypeOf(file_mutation.prepare)).@"fn".return_type.?,
).error_union.error_set;

const FileMutationApplyError = @typeInfo(
    @typeInfo(@TypeOf(file_mutation.apply)).@"fn".return_type.?,
).error_union.error_set;

pub const Input = struct {
    telemetry_ctx: telemetry.Context = .{},
    call_allocator: Allocator,
    result_allocator: Allocator,
    call: ToolCall,
    authorization: ?file_mutation_contract.FileExecutionAuthorization,
    maybe_cancel_flag: ?*std.atomic.Value(bool) = null,
    lifecycle_id: ?types.ToolLifecycleId = null,
    /// Code-mode child call: also report ToolResultMemory.code_result.
    structured_result: bool = false,
    /// Optional session/turn committed file ledger for `file_edit_count`.
    committed_files: ?*const committed_files_mod.Ledger = null,
};

pub const Error = error{
    OutOfMemory,
    Cancelled,
    Unexpected,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
};

pub fn execute(input: Input) Error!ToolExecutionResult {
    var authorization = input.authorization orelse return fileMutationFailure(
        input.result_allocator,
        "file mutation execution authority is invalid",
        "preflight failed",
        .denied,
    );
    if (allocatorsEqual(input.call_allocator, input.result_allocator)) {
        return fileMutationFailure(
            input.result_allocator,
            "file mutation execution requires distinct call and result owners",
            "preflight failed",
            .preflight,
        );
    }
    if (authorization.prepared == null) {
        if (authorization.policy_targets.prompt_required) {
            return fileMutationFailure(
                input.result_allocator,
                "file mutation execution requires prepared approval",
                "preflight failed",
                .denied,
            );
        }
        authorization.prepared = switch (file_mutation.prepare(
            input.call_allocator,
            input.call,
            authorization.input,
            authorization.policy_targets,
        ) catch |err| return mapFileMutationOperationalError(err)) {
            .prepared => |prepared| prepared,
            .semantic_failure => |reason| return fileMutationFailure(
                input.result_allocator,
                reason,
                "preflight failed",
                .preflight,
            ),
        };
    }

    const prepared = authorization.prepared.?;
    const changed = !file_mutation_contract.preparedMutationIsNoop(prepared);
    const file_edit_count: usize = if (input.committed_files) |ledger| blk: {
        const prior = ledger.editCountForPath(prepared.policy_targets.canonical_target_path);
        break :blk if (changed) prior + 1 else prior;
    } else 0;
    const edit_view = if (prepared.kind == .edit and authorization.edit_context_allowed)
        try buildEditView(input.call_allocator, prepared.after_content, prepared.edit_ranges)
    else
        null;
    defer if (edit_view) |view| input.call_allocator.free(view.snippet);
    const write_snippet = if (prepared.kind == .write and changed)
        try buildPostWriteSnippet(input.call_allocator, prepared)
    else
        null;
    defer if (write_snippet) |snippet| input.call_allocator.free(snippet);

    var prepared_result = try prepareFileMutationSuccessResult(
        input.call_allocator,
        input.result_allocator,
        prepared,
        changed,
        edit_view,
        write_snippet,
        file_edit_count,
    );
    var prepared_result_owned = true;
    defer if (prepared_result_owned) {
        input.result_allocator.free(prepared_result.model_output);
        if (prepared_result.memory.code_result) |value| input.result_allocator.free(value);
    };
    if (input.structured_result) {
        prepared_result.memory.code_result = try fileMutationCodeResult(input.result_allocator, prepared, changed, edit_view);
    }
    if (!changed) {
        prepared_result_owned = false;
        return .{
            .status = .success,
            .model_output = prepared_result.model_output,
            .tool_result_memory = if (input.structured_result) prepared_result.memory else null,
        };
    }

    var fallback_cancel_flag = std.atomic.Value(bool).init(false);
    const applied = file_mutation.apply(
        input.call_allocator,
        input.result_allocator,
        input.call,
        authorization,
        input.maybe_cancel_flag orelse &fallback_cancel_flag,
    ) catch |err| return mapFileMutationApplyError(
        input.result_allocator,
        err,
    );
    return switch (applied) {
        .committed => |committed_file_handoff| blk: {
            var handoff = committed_file_handoff;
            if (input.lifecycle_id) |lifecycle_id| {
                captureFullViewAfterCommit(
                    input.telemetry_ctx,
                    &handoff,
                    input.result_allocator,
                    prepared.after_content,
                    lifecycle_id,
                );
            }
            prepared_result_owned = false;
            break :blk .{
                .status = .success,
                .model_output = prepared_result.model_output,
                .tool_result_memory = prepared_result.memory,
                .tool_result_memory_prepared = true,
                .committed_file_handoff = handoff,
            };
        },
        .rejected => |rejection| fileMutationRejectionResult(
            input.telemetry_ctx,
            input.result_allocator,
            authorization.policy_targets,
            input.call,
            rejection,
        ),
    };
}

fn captureFullViewAfterCommit(
    telemetry_ctx: telemetry.Context,
    handoff: *file_mutation.CommittedFileHandoff,
    alloc: Allocator,
    after_content: []const u8,
    lifecycle_id: types.ToolLifecycleId,
) void {
    handoff.attachFullView(alloc, after_content, lifecycle_id) catch |err| {
        telemetry.log(.warn, "tool", telemetry_ctx, "committed file full-view capture unavailable call_id={s} err={s}", .{ lifecycle_id.call_id, @errorName(err) });
    };
}

fn writeXmlAttrEscaped(writer: *std.Io.Writer, value: []const u8) !void {
    for (value) |ch| {
        switch (ch) {
            '&' => try writer.writeAll("&amp;"),
            '"' => try writer.writeAll("&quot;"),
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            else => try writer.writeByte(ch),
        }
    }
}

fn prepareFileMutationSuccessResult(
    call_alloc: Allocator,
    result_alloc: Allocator,
    prepared: file_mutation_contract.PreparedFileMutation,
    changed: bool,
    edit_view: ?EditView,
    write_snippet: ?[]const u8,
    file_edit_count: usize,
) Allocator.Error!tool_result_limits.PreparedInlineResult {
    var out: std.Io.Writer.Allocating = .init(call_alloc);
    defer out.deinit();
    const tag = if (prepared.kind == .write) "write_file" else "edit_file";
    var encoded_path = try text_utils.encodeTerminalSafe(
        call_alloc,
        if (changed) fileMutationDisplayTargetPath(prepared.policy_targets) else prepared.display_path,
        diff_mod.max_encoded_path_bytes,
    );
    defer encoded_path.deinit(call_alloc);

    if (prepared.kind == .write) {
        const mode = switch (prepared.preimage) {
            .absent => "create",
            .present => "overwrite",
        };
        const is_binary = prepared.after_content.len > 0 and
            (std.mem.findScalar(u8, prepared.after_content, 0) != null or !std.unicode.utf8ValidateSlice(prepared.after_content));
        out.writer.writeAll("<write_file path=\"") catch return error.OutOfMemory;
        writeXmlAttrEscaped(&out.writer, encoded_path.bytes) catch return error.OutOfMemory;
        out.writer.print("\" mode=\"{s}\" bytes=\"{d}\"", .{
            mode,
            prepared.after_content.len,
        }) catch return error.OutOfMemory;
        if (is_binary) {
            out.writer.writeAll(" binary=\"true\"") catch return error.OutOfMemory;
        } else {
            const total_lines = countTotalLines(prepared.after_content);
            out.writer.print(" total_lines=\"{d}\"", .{total_lines}) catch return error.OutOfMemory;
            if (changed) {
                out.writer.print(" added_lines=\"{d}\" removed_lines=\"{d}\"", .{
                    prepared.preview.additions,
                    prepared.preview.deletions,
                }) catch return error.OutOfMemory;
            }
        }
        if (file_edit_count > 0) {
            out.writer.print(" file_edit_count=\"{d}\"", .{file_edit_count}) catch return error.OutOfMemory;
        }
        if (!changed) {
            out.writer.writeAll(" changed=\"false\">No changes; file already contains the requested content</write_file>") catch return error.OutOfMemory;
        } else if (is_binary) {
            out.writer.print(">\n(binary content, {d} bytes)\n</write_file>", .{prepared.after_content.len}) catch return error.OutOfMemory;
        } else {
            out.writer.writeAll(">\n") catch return error.OutOfMemory;
            if (write_snippet) |snippet| {
                out.writer.writeAll(snippet) catch return error.OutOfMemory;
            } else {
                out.writer.writeAll("(0 lines)\n") catch return error.OutOfMemory;
            }
            out.writer.writeAll("</write_file>") catch return error.OutOfMemory;
        }
    } else {
        out.writer.print("<{s} path=\"", .{tag}) catch return error.OutOfMemory;
        writeXmlAttrEscaped(&out.writer, encoded_path.bytes) catch return error.OutOfMemory;
        out.writer.print("\" bytes=\"{d}\"", .{prepared.after_content.len}) catch return error.OutOfMemory;
        if (file_edit_count > 0) {
            out.writer.print(" file_edit_count=\"{d}\"", .{file_edit_count}) catch return error.OutOfMemory;
        }
        if (!changed) {
            out.writer.writeAll(" changed=\"false\"") catch return error.OutOfMemory;
        }
        if (edit_view) |view| {
            out.writer.print(" total_lines=\"{d}\">\n", .{view.total_lines}) catch return error.OutOfMemory;
            if (view.snippet.len > 0) {
                out.writer.writeAll(view.snippet) catch return error.OutOfMemory;
            } else if (view.total_lines == 0) {
                out.writer.writeAll("(0 lines)\n") catch return error.OutOfMemory;
            }
            if (view.trailing_omitted) {
                out.writer.writeAll("...\n") catch return error.OutOfMemory;
            }
            out.writer.print("</{s}>", .{tag}) catch return error.OutOfMemory;
        } else if (!changed) {
            out.writer.print(">No changes; file already contains the requested content</{s}>", .{tag}) catch return error.OutOfMemory;
        } else {
            out.writer.writeAll("/>") catch return error.OutOfMemory;
        }
    }
    return tool_result_limits.prepareInlineResult(
        result_alloc,
        prepared.tool_name,
        out.written(),
        max_file_mutation_success_bytes,
    );
}

fn countTotalLines(bytes: []const u8) usize {
    if (bytes.len == 0) return 0;
    const newlines = countNewlines(bytes);
    return if (bytes[bytes.len - 1] == '\n') newlines else newlines + 1;
}

const CodeResult = struct {
    path: []const u8,
    bytes: usize,
    added_lines: usize,
    removed_lines: usize,
    changed: bool,
    applied: bool,
    replacements: ?usize = null,
    total_lines: ?usize = null,
    context_omitted: ?bool = null,
    snippet: ?[]const u8 = null,
};

const code_result_options: std.json.Stringify.Options = .{
    .emit_null_optional_fields = false,
};

const max_code_snippet_bytes: usize = 2048;
const max_write_snippet_lines: usize = 16;
const max_write_snippet_head_lines: usize = 10;
const max_write_snippet_tail_lines: usize = 6;
const max_write_snippet_line_bytes: usize = 240;
const code_snippet_context_lines: usize = 3;
const max_edit_snippet_bytes = max_file_mutation_success_bytes - diff_mod.max_encoded_path_bytes - 192;
const max_edit_snippet_lines: usize = 40;
const max_edit_hunk_lines: usize = 16;
const max_edit_snippet_line_bytes: usize = 512;

const EditView = struct {
    total_lines: usize,
    snippet: []u8,
    context_omitted: bool = false,
    trailing_omitted: bool = false,
};

pub const code_result_shape = code_result_schema.describe(CodeResult, code_result_options);

/// Code-mode result for a successful write_file/edit_file, built from the
/// prepared mutation rather than the display text. `changed` is false when
/// the file already held the requested content.
fn fileMutationCodeResult(
    alloc: Allocator,
    prepared: file_mutation_contract.PreparedFileMutation,
    changed: bool,
    edit_view: ?EditView,
) Allocator.Error![]u8 {
    const write_snippet = if (changed and prepared.kind == .write) try buildPostWriteSnippet(alloc, prepared) else null;
    defer if (write_snippet) |value| alloc.free(value);
    return std.json.Stringify.valueAlloc(alloc, CodeResult{
        .path = fileMutationDisplayTargetPath(prepared.policy_targets),
        .bytes = prepared.after_content.len,
        .added_lines = if (changed) prepared.preview.additions else 0,
        .removed_lines = if (changed) prepared.preview.deletions else 0,
        .changed = changed,
        .applied = true,
        .replacements = if (prepared.kind == .edit) prepared.edit_replacements else null,
        .total_lines = if (edit_view) |view| view.total_lines else null,
        .context_omitted = if (edit_view) |view| view.context_omitted else null,
        .snippet = if (edit_view) |view| view.snippet else write_snippet,
    }, code_result_options);
}

/// Builds the edited file's final line windows, using the byte ranges recorded
/// by preparation rather than guessing a single region from a textual diff.
fn buildEditView(alloc: Allocator, after: []const u8, edit_ranges: []const file_mutation_contract.EditRange) Allocator.Error!EditView {
    if (after.len == 0) return .{ .total_lines = 0, .snippet = &.{} };

    const Window = struct { first: usize, last: usize };
    var windows: [file_mutation_contract.max_edit_hunks]Window = undefined;
    var window_count: usize = 0;
    var byte_offset: usize = 0;
    var line_no: usize = 1;
    for (edit_ranges) |range| {
        // A deletion uses the line at the insertion point, or the last real
        // line at EOF. A trailing newline belongs to the preceding line.
        const start = @min(range.start, after.len - 1);
        const end = @max(start, range.end -| 1);
        line_no += countNewlines(after[byte_offset..start]);
        const first = @max(1, line_no -| code_snippet_context_lines);
        line_no += countNewlines(after[start..end]);
        byte_offset = end;
        const last = line_no + code_snippet_context_lines;
        if (window_count > 0 and first <= windows[window_count - 1].last + 1) {
            windows[window_count - 1].last = last;
        } else {
            windows[window_count] = .{ .first = first, .last = last };
            window_count += 1;
        }
    }
    const total_lines = line_no + countNewlines(after[byte_offset..]) - @as(usize, @intFromBool(after[after.len - 1] == '\n'));

    const per_hunk_cap: usize = if (window_count <= 1) max_edit_snippet_lines else max_edit_hunk_lines;
    var wanted: usize = 0;
    for (windows[0..window_count]) |window| {
        const window_end = @min(window.last, total_lines);
        const window_len = if (window_end >= window.first) window_end - window.first + 1 else 0;
        wanted += @min(per_hunk_cap, window_len);
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var pos: usize = 0;
    var remaining_lines: usize = max_edit_snippet_lines;
    var last_emitted_line: usize = 0;
    var clipped = false;
    var trailing_omitted = false;
    line_no = 1;
    emit_windows: for (windows[0..window_count], 0..) |window, w_idx| {
        const window_end = @min(window.last, total_lines);
        const window_len = if (window_end >= window.first) window_end - window.first + 1 else 0;
        wanted -|= @min(per_hunk_cap, window_len);
        if (window_len == 0) continue;

        if (remaining_lines == 0) {
            clipped = true;
            trailing_omitted = true;
            break :emit_windows;
        }
        const remaining_windows = window_count - w_idx;
        const fair_share = @max(@as(usize, 1), remaining_lines / remaining_windows);
        const hunk_limit = @min(remaining_lines, @min(per_hunk_cap, @max(fair_share, remaining_lines -| wanted)));
        var hunk_shown: usize = 0;
        var hunk_clipped = false;

        while (line_no <= window_end) : (line_no += 1) {
            const end = std.mem.findScalarPos(u8, after, pos, '\n') orelse after.len;
            defer pos = if (end < after.len) end + 1 else after.len;
            if (line_no < window.first) continue;

            if (hunk_shown >= hunk_limit) {
                clipped = true;
                hunk_clipped = true;
                continue;
            }

            const raw_line = after[pos..end];
            const line = if (std.mem.endsWith(u8, raw_line, "\r")) raw_line[0 .. raw_line.len - 1] else raw_line;
            const prefix = text_utils.utf8PrefixByBytes(line, max_edit_snippet_line_bytes);
            var encoded: ?text_utils.EncodedText = if (text_utils.isModelSafeText(prefix)) null else try text_utils.encodeTerminalSafe(alloc, prefix, max_edit_snippet_line_bytes);
            defer if (encoded) |*value| value.deinit(alloc);
            const display = if (encoded) |value| value.bytes else prefix;
            const encoded_clipped = if (encoded) |value| value.truncated else false;
            const prefix_clipped = prefix.len < line.len;
            const suffix = if (prefix_clipped and !encoded_clipped) "..." else "";
            const needs_gap = last_emitted_line > 0 and line_no > last_emitted_line + 1;
            const gap_bytes: usize = if (needs_gap) "...\n".len else 0;
            const needed = gap_bytes + std.fmt.count("{d} {s}{s}\n", .{ line_no, display, suffix });
            if (out.written().len + needed > max_edit_snippet_bytes) {
                clipped = true;
                trailing_omitted = true;
                break :emit_windows;
            }
            if (needs_gap) {
                out.writer.writeAll("...\n") catch return error.OutOfMemory;
            }
            out.writer.print("{d} {s}{s}\n", .{ line_no, display, suffix }) catch return error.OutOfMemory;
            clipped = clipped or encoded_clipped or prefix_clipped;
            last_emitted_line = line_no;
            hunk_shown += 1;
            remaining_lines -= 1;
        }
        if (w_idx + 1 == window_count and hunk_clipped) {
            trailing_omitted = true;
        }
    }
    return .{
        .total_lines = total_lines,
        .snippet = try out.toOwnedSlice(),
        .context_omitted = clipped,
        .trailing_omitted = trailing_omitted,
    };
}

fn countNewlines(bytes: []const u8) usize {
    var count: usize = 0;
    for (bytes) |byte| count += @intFromBool(byte == '\n');
    return count;
}

fn writeNumberedSnippetLine(
    alloc: Allocator,
    writer: *std.Io.Writer,
    line_no: usize,
    raw_line: []const u8,
) Allocator.Error!void {
    const line = if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r')
        raw_line[0 .. raw_line.len - 1]
    else
        raw_line;
    const prefix = text_utils.utf8PrefixByBytes(line, max_write_snippet_line_bytes);
    var encoded: ?text_utils.EncodedText = if (text_utils.isModelSafeText(prefix))
        null
    else
        try text_utils.encodeTerminalSafe(alloc, prefix, max_write_snippet_line_bytes);
    defer if (encoded) |*v| v.deinit(alloc);
    const display = if (encoded) |v| v.bytes else prefix;
    const suffix = if (prefix.len < line.len and !(encoded != null and encoded.?.truncated)) "..." else "";
    writer.print("{d} {s}{s}\n", .{ line_no, display, suffix }) catch return error.OutOfMemory;
}

/// Builds a pure `{d} {line}` changed-span preview for `write_file` (12–16 lines).
/// For `create` or full-file rewrites >16 lines, emits Head 10 + `...\n` + Tail 6
/// so both top imports/headers and bottom definitions are anchored.
fn buildPostWriteSnippet(
    alloc: Allocator,
    prepared: file_mutation_contract.PreparedFileMutation,
) Allocator.Error!?[]u8 {
    const after = prepared.after_content;
    if (after.len == 0) return null;
    if (std.mem.findScalar(u8, after, 0) != null) return null;
    if (!std.unicode.utf8ValidateSlice(after)) return null;

    const total_lines = countTotalLines(after);
    if (total_lines == 0) return null;

    const before: []const u8 = switch (prepared.preimage) {
        .absent => "",
        .present => |present| present.content,
    };

    var prefix: usize = 0;
    const min_len = @min(before.len, after.len);
    while (prefix < min_len and before[prefix] == after[prefix]) : (prefix += 1) {}

    var suffix: usize = 0;
    const rem_before = before.len - prefix;
    const rem_after = after.len - prefix;
    const max_suffix = @min(rem_before, rem_after);
    while (suffix < max_suffix and before[before.len - 1 - suffix] == after[after.len - 1 - suffix]) : (suffix += 1) {}

    const diff_start = @min(prefix, after.len - 1);
    const diff_end_exclusive = @max(prefix + 1, after.len - suffix);
    const diff_end = @min(diff_end_exclusive - 1, after.len - 1);

    var first_changed_line: usize = 1;
    for (after[0..diff_start]) |byte| {
        if (byte == '\n') first_changed_line += 1;
    }
    var last_changed_line = first_changed_line;
    for (after[diff_start..diff_end]) |byte| {
        if (byte == '\n') last_changed_line += 1;
    }

    const window_start = if (first_changed_line > code_snippet_context_lines)
        first_changed_line - code_snippet_context_lines
    else
        1;
    const window_end = @min(total_lines, last_changed_line + code_snippet_context_lines);
    const span_len = window_end - window_start + 1;

    // Split into Head 10 + `...\n` + Tail 6 whenever the changed span exceeds 16 lines.
    const head_end = if (span_len > max_write_snippet_lines)
        window_start + max_write_snippet_head_lines - 1
    else
        window_end;
    const tail_start = if (span_len > max_write_snippet_lines)
        window_end - max_write_snippet_tail_lines + 1
    else
        window_end + 1;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    var line_no: usize = 1;
    var pos: usize = 0;
    var emitted_ellipsis = false;
    while (pos < after.len) {
        const nl = std.mem.findScalarPos(u8, after, pos, '\n');
        const line_end = nl orelse after.len;
        const raw_line = after[pos..line_end];
        if (line_no >= window_start and line_no <= head_end) {
            try writeNumberedSnippetLine(alloc, &out.writer, line_no, raw_line);
        } else if (line_no > head_end and line_no < tail_start) {
            if (!emitted_ellipsis) {
                out.writer.writeAll("...\n") catch return error.OutOfMemory;
                emitted_ellipsis = true;
            }
        } else if (line_no >= tail_start and line_no <= window_end) {
            try writeNumberedSnippetLine(alloc, &out.writer, line_no, raw_line);
        }
        line_no += 1;
        pos = if (nl) |index| index + 1 else after.len;
    }
    if (out.written().len == 0) return null;
    return try out.toOwnedSlice();
}

fn fileMutationDisplayTargetPath(
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
) []const u8 {
    if (policy_targets.anchor.scope == .external) {
        return policy_targets.canonical_target_path;
    }
    return policy_targets.canonical_target_path[policy_targets.anchor.path_end + 1 ..];
}

fn fileMutationFailure(
    alloc: Allocator,
    message: []const u8,
    detail: []const u8,
    kind: tool_contracts.ToolFailureKind,
) Allocator.Error!ToolExecutionResult {
    return .{
        .status = .failure,
        .status_detail = detail,
        .failure_kind = kind,
        .model_output = try mem_utils.dupe(alloc, message),
    };
}

fn allocatorsEqual(a: Allocator, b: Allocator) bool {
    return a.ptr == b.ptr and a.vtable == b.vtable;
}

fn mapFileMutationOperationalError(
    err: FileMutationPrepareError,
) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Cancelled,
        error.Unexpected => error.Unexpected,
        error.SystemResources => error.SystemResources,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
    };
}

fn mapFileMutationApplyError(
    alloc: Allocator,
    err: FileMutationApplyError,
) Error!ToolExecutionResult {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ResultContractViolation => fileMutationFailure(
            alloc,
            "file mutation result contract is invalid",
            "preflight failed",
            .preflight,
        ),
    };
}

fn fileMutationRejectionResult(
    telemetry_ctx: telemetry.Context,
    alloc: Allocator,
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
    call: ToolCall,
    rejection: file_mutation.ApplyRejection,
) Allocator.Error!ToolExecutionResult {
    telemetry.log(.err, "tool", telemetry_ctx, "typed file mutation apply rejected call_id={s} reason={s} residue_count={d}", .{ call.id, @tagName(rejection.reason), rejection.created_parent_residue.len });

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    out.writer.writeAll(switch (rejection.reason) {
        .binding_mismatch => "file mutation rejected because the approved call no longer matches",
        .stale_preimage => "file mutation rejected because the file changed after preview; make a new tool call for a fresh preview",
        .cancelled => "file mutation cancelled before commit",
        .traversal_changed => "file mutation rejected because the approved path traversal changed",
        .staged_source_changed => "file mutation rejected because the staged file changed before commit",
        .io_failure => "file mutation failed before commit",
    }) catch return error.OutOfMemory;
    if (rejection.created_parent_residue.len > 0) {
        out.writer.writeAll("; approved parent cleanup residue:") catch
            return error.OutOfMemory;
        for (rejection.created_parent_residue) |residue| {
            const raw_path =
                policy_targets.canonical_target_path[0..residue.path_end];
            var encoded = try text_utils.encodeTerminalSafe(
                alloc,
                raw_path,
                diff_mod.max_encoded_label_bytes,
            );
            defer encoded.deinit(alloc);
            out.writer.print(" {s} ({s})", .{
                encoded.bytes,
                @tagName(residue.reason),
            }) catch return error.OutOfMemory;
        }
    }
    return .{
        .status = .failure,
        .status_detail = switch (rejection.reason) {
            .stale_preimage => "stale preview",
            .cancelled => "cancelled",
            else => "rejected",
        },
        .failure_kind = switch (rejection.reason) {
            // The approved binding was invalidated or the commit was
            // cancelled before its effect landed.
            .binding_mismatch, .traversal_changed, .staged_source_changed, .cancelled => .denied,
            // Authorized work failed at the effect boundary; retry with a
            // fresh preview.
            .stale_preimage, .io_failure => .apply,
        },
        .model_output = try out.toOwnedSlice(),
    };
}

test "canonical file executor rejects aliased call and result owners before mutation" {
    const io_mod = @import("../shared/io.zig");
    const permissions = @import("../permissions/permissions.zig");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: ToolCall = .{
        .id = "aliased-write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"aliased.txt\",\"content\":\"blocked\\n\"}",
    };
    const mutation_input: file_mutation_contract.FileMutationInput = .{ .write = .{
        .path = try arena.dupe(u8, "aliased.txt"),
        .content = try arena.dupe(u8, "blocked\n"),
    } };
    const policy_targets = switch (try permissions.evaluateFileMutationTargets(
        arena,
        workspace,
        mutation_input,
        .auto,
        .{},
        &.{},
        &.{},
    )) {
        .evaluated => |value| value,
        .target_resolution_failure, .policy_denied => return error.TestExpectedAllowed,
    };

    var cancel_flag = std.atomic.Value(bool).init(false);
    const result = try execute(.{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = call,
        .authorization = .{
            .input = mutation_input,
            .policy_targets = policy_targets,
        },
        .maybe_cancel_flag = &cancel_flag,
    });

    try std.testing.expectEqual(
        tool_contracts.ToolExecutionStatus.failure,
        result.status,
    );
    try std.testing.expectEqualStrings(
        "file mutation execution requires distinct call and result owners",
        result.model_output,
    );
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io_mod.getIo(), "workspace/aliased.txt", .{}),
    );
}

test "file executor retains full review input after committing an interactive write" {
    const io_mod = @import("../shared/io.zig");
    const permissions = @import("../permissions/permissions.zig");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var call_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const call: ToolCall = .{
        .id = "full-review",
        .name = "write_file",
        .arguments_json = "{\"path\":\"full.txt\",\"content\":\"full review\\n\"}",
    };
    const mutation_input: file_mutation_contract.FileMutationInput = .{ .write = .{
        .path = try call_alloc.dupe(u8, "full.txt"),
        .content = try call_alloc.dupe(u8, "full review\n"),
    } };
    var allow_rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .allow,
    }};
    const policy_targets = switch (try permissions.evaluateFileMutationTargets(
        call_alloc,
        workspace,
        mutation_input,
        .auto,
        .{ .rules = &allow_rules },
        &.{},
        &.{},
    )) {
        .evaluated => |value| value,
        .target_resolution_failure, .policy_denied => return error.TestExpectedAllowed,
    };

    const result = try execute(.{
        .call_allocator = call_alloc,
        .result_allocator = result_alloc,
        .call = call,
        .authorization = .{
            .input = mutation_input,
            .policy_targets = policy_targets,
        },
        .lifecycle_id = .{ .turn_id = 37, .call_id = "full-review" },
    });
    const handoff = result.committed_file_handoff orelse return error.TestExpectedCommit;
    const full_view = handoff.full_view orelse return error.TestExpectedFullView;

    try std.testing.expectEqualStrings("full review\n", full_view.after_content);
    try std.testing.expectEqual(@as(u64, 37), full_view.lifecycle_id.turn_id);
    try std.testing.expectEqualStrings("full-review", full_view.lifecycle_id.call_id);

    var installed_file = try tmp.dir.openFile(io_mod.getIo(), "workspace/full.txt", .{});
    defer installed_file.close(io_mod.getIo());
    const installed = try io_mod.readFileToEnd(alloc, &installed_file, 1024);
    defer alloc.free(installed);
    try std.testing.expectEqualStrings("full review\n", installed);
}

test "post-commit full view capture failure preserves the committed file" {
    const io_mod = @import("../shared/io.zig");
    const permissions = @import("../permissions/permissions.zig");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var call_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const call: ToolCall = .{
        .id = "full-review-fallback",
        .name = "write_file",
        .arguments_json = "{\"path\":\"fallback.txt\",\"content\":\"committed\\n\"}",
    };
    const mutation_input: file_mutation_contract.FileMutationInput = .{ .write = .{
        .path = try call_alloc.dupe(u8, "fallback.txt"),
        .content = try call_alloc.dupe(u8, "committed\n"),
    } };
    const policy_targets = switch (try permissions.evaluateFileMutationTargets(
        call_alloc,
        workspace,
        mutation_input,
        .auto,
        .{},
        &.{},
        &.{},
    )) {
        .evaluated => |value| value,
        .target_resolution_failure, .policy_denied => return error.TestExpectedAllowed,
    };
    const prepared = switch (try file_mutation.prepare(
        call_alloc,
        call,
        mutation_input,
        policy_targets,
    )) {
        .prepared => |value| value,
        .semantic_failure => return error.TestExpectedPreparedMutation,
    };
    var cancel_flag = std.atomic.Value(bool).init(false);
    var handoff = switch (try file_mutation.apply(
        call_alloc,
        result_alloc,
        call,
        .{
            .input = mutation_input,
            .policy_targets = policy_targets,
            .prepared = prepared,
        },
        &cancel_flag,
    )) {
        .committed => |value| value,
        .rejected => return error.TestExpectedCommit,
    };
    defer handoff.deinit(result_alloc);

    for (0..2) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            alloc,
            .{ .fail_index = fail_index },
        );
        captureFullViewAfterCommit(
            .{},
            &handoff,
            failing.allocator(),
            prepared.after_content,
            .{ .turn_id = 38, .call_id = "full-review-fallback" },
        );
        try std.testing.expect(handoff.full_view == null);
    }

    var installed_file = try tmp.dir.openFile(io_mod.getIo(), "workspace/fallback.txt", .{});
    defer installed_file.close(io_mod.getIo());
    const installed = try io_mod.readFileToEnd(alloc, &installed_file, 1024);
    defer alloc.free(installed);
    try std.testing.expectEqualStrings("committed\n", installed);
}

test "file executor kinds semantic failures preflight and missing authority denied" {
    const io_mod = @import("../shared/io.zig");
    const permissions = @import("../permissions/permissions.zig");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "workspace/strategy.ts",
        .data = "export interface RacePlan {\n  laps: number;\n}\n",
    });

    var call_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();

    // The requested edit was already applied, so the content match fails.
    const call: ToolCall = .{
        .id = "kinds",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"strategy.ts\",\"old_string\":\"  trajectory?: Trajectory;\\n}\",\"new_string\":\"}\"}",
    };
    const mutation_input: file_mutation_contract.FileMutationInput = .{ .edit = .{
        .path = try call_alloc.dupe(u8, "strategy.ts"),
        .hunks = .{ .single = .{
            .old_string = try call_alloc.dupe(u8, "  trajectory?: Trajectory;\n}"),
            .new_string = try call_alloc.dupe(u8, "}"),
        } },
    } };
    var allow_rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .allow,
    }};
    const policy_targets = switch (try permissions.evaluateFileMutationTargets(
        call_alloc,
        workspace,
        mutation_input,
        .auto,
        .{ .rules = &allow_rules },
        &.{},
        &.{},
    )) {
        .evaluated => |value| value,
        .target_resolution_failure, .policy_denied => return error.TestExpectedAllowed,
    };
    try std.testing.expect(!policy_targets.prompt_required);

    const result = try execute(.{
        .call_allocator = call_alloc,
        .result_allocator = result_alloc,
        .call = call,
        .authorization = .{
            .input = mutation_input,
            .policy_targets = policy_targets,
        },
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try std.testing.expectEqual(tool_contracts.ToolFailureKind.preflight, result.failure_kind);
    try std.testing.expect(std.mem.find(u8, result.model_output, "old_string not found in file") != null);

    // The executed failure must not modify the file.
    var file = try tmp.dir.openFile(io_mod.getIo(), "workspace/strategy.ts", .{});
    defer file.close(io_mod.getIo());
    const unchanged = try io_mod.readFileToEnd(alloc, &file, 4096);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings("export interface RacePlan {\n  laps: number;\n}\n", unchanged);

    // A call without execution authority is denial-class.
    const no_authority = try execute(.{
        .call_allocator = call_alloc,
        .result_allocator = result_alloc,
        .call = call,
        .authorization = null,
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, no_authority.status);
    try std.testing.expectEqual(tool_contracts.ToolFailureKind.denied, no_authority.failure_kind);
}

test "legacy edit_file echoes the current surrounding lines and valid structured context" {
    const io_mod = @import("../shared/io.zig");
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const permissions = @import("../permissions/permissions.zig");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "workspace/app.py",
        .data = "line1\nline2\nline3\nline4\nline5\nold_val = 1\nline7\nline8\nline9\nline10\nline11\nline12\n",
    });

    var call_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();

    const call: ToolCall = .{
        .id = "edit-snippet",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"app.py\",\"old_string\":\"old_val = 1\",\"new_string\":\"new_val = \\\"2\\\"\"}",
    };
    const mutation_input: file_mutation_contract.FileMutationInput = .{ .edit = .{
        .path = try call_alloc.dupe(u8, "app.py"),
        .hunks = .{ .single = .{
            .old_string = try call_alloc.dupe(u8, "old_val = 1"),
            .new_string = try call_alloc.dupe(u8, "new_val = \"2\""),
        } },
    } };
    var allow_rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .allow,
    }};
    const policy_targets = switch (try permissions.evaluateFileMutationTargets(
        call_alloc,
        workspace,
        mutation_input,
        .auto,
        .{ .rules = &allow_rules },
        &.{},
        &.{},
    )) {
        .evaluated => |value| value,
        .target_resolution_failure, .policy_denied => return error.TestExpectedAllowed,
    };
    const result = try execute(.{
        .call_allocator = call_alloc,
        .result_allocator = result_alloc,
        .call = call,
        .structured_result = true,
        .authorization = .{
            .input = mutation_input,
            .policy_targets = policy_targets,
            .edit_context_allowed = true,
        },
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    const code_json = result.tool_result_memory.?.code_result.?;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, code_json, .{});
    defer parsed.deinit();
    const expected_snippet = "3 line3\n4 line4\n5 line5\n6 new_val = \"2\"\n7 line7\n8 line8\n9 line9\n";
    try std.testing.expectEqualStrings(expected_snippet, parsed.value.object.get("snippet").?.string);
    try std.testing.expectEqualStrings("app.py", parsed.value.object.get("path").?.string);
    try std.testing.expectEqual(@as(i64, 12), parsed.value.object.get("total_lines").?.integer);
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("replacements").?.integer);
    try std.testing.expect(parsed.value.object.get("freshness") == null);
    try std.testing.expect(!parsed.value.object.get("context_omitted").?.bool);
    try std.testing.expect(std.mem.endsWith(
        u8,
        result.model_output,
        " total_lines=\"12\">\n" ++ expected_snippet ++ "</edit_file>",
    ));
}

test "edit postimage keeps multi-hunk visibility with disjoint separators and fair hunk caps" {
    const alloc = std.testing.allocator;
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    var line_offsets: [120]usize = undefined;
    for (1..121) |n| {
        line_offsets[n - 1] = text.written().len;
        try text.writer.print("row_{d}\n", .{n});
    }
    const content = text.written();

    // Four disjoint single-line hunks: all fit inside 40 lines with +-3 context and `...` gaps.
    const four_hunks = [_]file_mutation_contract.EditRange{
        .{ .start = line_offsets[4], .end = line_offsets[5] },
        .{ .start = line_offsets[34], .end = line_offsets[35] },
        .{ .start = line_offsets[64], .end = line_offsets[65] },
        .{ .start = line_offsets[94], .end = line_offsets[95] },
    };
    const full_view = try buildEditView(alloc, content, &four_hunks);
    defer alloc.free(full_view.snippet);
    try std.testing.expectEqual(@as(usize, 120), full_view.total_lines);
    try std.testing.expect(!full_view.context_omitted);
    try std.testing.expect(!full_view.trailing_omitted);
    try std.testing.expect(std.mem.find(u8, full_view.snippet, "5 row_5\n") != null);
    try std.testing.expect(std.mem.find(u8, full_view.snippet, "35 row_35\n") != null);
    try std.testing.expect(std.mem.find(u8, full_view.snippet, "65 row_65\n") != null);
    try std.testing.expect(std.mem.find(u8, full_view.snippet, "95 row_95\n") != null);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, full_view.snippet, "...\n"));

    // Oversized first hunk (25 lines) cannot starve hunks 2-4.
    const skewed_hunks = [_]file_mutation_contract.EditRange{
        .{ .start = line_offsets[0], .end = line_offsets[25] },
        .{ .start = line_offsets[49], .end = line_offsets[50] },
        .{ .start = line_offsets[79], .end = line_offsets[80] },
        .{ .start = line_offsets[109], .end = line_offsets[110] },
    };
    const skewed_view = try buildEditView(alloc, content, &skewed_hunks);
    defer alloc.free(skewed_view.snippet);
    try std.testing.expect(skewed_view.context_omitted);
    try std.testing.expect(!skewed_view.trailing_omitted);
    try std.testing.expect(std.mem.find(u8, skewed_view.snippet, "16 row_16\n") != null);
    try std.testing.expect(std.mem.find(u8, skewed_view.snippet, "17 row_17\n") == null);
    try std.testing.expect(std.mem.find(u8, skewed_view.snippet, "50 row_50\n") != null);
    try std.testing.expect(std.mem.find(u8, skewed_view.snippet, "80 row_80\n") != null);
    try std.testing.expect(std.mem.find(u8, skewed_view.snippet, "110 row_110\n") != null);

    // Readable edit that empties a file produces a paired empty tag body, never self-closing.
    const empty_view = try buildEditView(alloc, "", &.{.{ .start = 0, .end = 0 }});
    defer alloc.free(empty_view.snippet);
    try std.testing.expectEqual(@as(usize, 0), empty_view.total_lines);
    try std.testing.expect(!empty_view.context_omitted);

    // More disjoint hunks than the 40-line cap sets both context_omitted and trailing_omitted.
    var many_text: std.Io.Writer.Allocating = .init(alloc);
    defer many_text.deinit();
    var many_offsets: [450]usize = undefined;
    for (1..451) |n| {
        many_offsets[n - 1] = many_text.written().len;
        try many_text.writer.print("m_{d}\n", .{n});
    }
    var many_hunks: [45]file_mutation_contract.EditRange = undefined;
    for (0..45) |i| {
        const idx = i * 10 + 4;
        many_hunks[i] = .{ .start = many_offsets[idx], .end = many_offsets[idx + 1] };
    }
    const many_view = try buildEditView(alloc, many_text.written(), &many_hunks);
    defer alloc.free(many_view.snippet);
    try std.testing.expect(many_view.context_omitted);
    try std.testing.expect(many_view.trailing_omitted);
    try std.testing.expectEqual(@as(usize, 39), std.mem.count(u8, many_view.snippet, "...\n"));
}

test "edit postimage marks lines clipped by source or encoded byte limits" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { line: []const u8, snippet: []const u8, clipped: bool }{
        .{ .line = "whole", .snippet = "1 whole\n", .clipped = false },
        .{ .line = ("x" ** 511) ++ "é", .snippet = "1 " ++ ("x" ** 511) ++ "...\n", .clipped = true },
        .{ .line = "\x00" ** 128 ++ "x", .snippet = "1 " ++ ("\\x00" ** 127) ++ "...\n", .clipped = true },
    };
    for (cases) |case| {
        const view = try buildEditView(alloc, case.line, &.{.{ .start = 0, .end = case.line.len }});
        defer alloc.free(view.snippet);
        try std.testing.expectEqual(@as(usize, 1), view.total_lines);
        try std.testing.expectEqualStrings(case.snippet, view.snippet);
        try std.testing.expectEqual(case.clipped, view.context_omitted);
    }
}
