const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const io_mod = @import("../../core/shared/io.zig");
const pathing = @import("../../core/workspace/pathing.zig");
const read_tracker = @import("../../core/workspace/read_tracker.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const image_data = @import("../../core/images/image_data.zig");
const core_types = @import("../../core/shared/types.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_result_errors = @import("../../core/tooling/tool_result_errors.zig");
const test_env = @import("../../core/shared/test_env.zig");
const code_result_schema = @import("../../core/tooling/code_result_schema.zig");

const Allocator = std.mem.Allocator;

// Allow freshness snapshots for files larger than read_file can show the model.
const max_snapshot_file_bytes: usize = 10 * 1024 * 1024;
// Keep one read_file page cleanly under result_store's 24 KiB threshold on
// line boundaries so reads never suffer mid-file byte-hole slicing.
const max_model_output_bytes: usize = 20 * 1024;
const min_page_content_budget_bytes: usize = 4 * 1024;
const read_envelope_overhead_bytes: usize = 160;
// Bound tiny-line files so one read cannot dominate a turn.
const max_line_count: usize = 2000;
const line_truncated_suffix = "... (line truncated)";

const whitespace = " \t\r\n";

/// Typed input for the built-in read_file tool.
pub const Input = struct {
    path: []u8,
    start_line: usize = 1,
    line_count: usize = tool_dispatch.default_max_read_file_lines,

    /// Frees the owned normalized path.
    pub fn deinit(self: *Input, alloc: Allocator) void {
        mem_utils.free(alloc, self.path);
    }
};

/// Decodes read_file JSON into an owned Input released by ToolInput.deinit.
pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, args_json, .{}) catch {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "read_file arguments must be valid JSON") };
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "read_file arguments must be an object") };
    }

    const path_value = parsed.value.object.get("path") orelse {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "read_file requires string field \"path\"") };
    };
    if (path_value != .string) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "read_file field \"path\" must be a string") };
    }

    var start_line: usize = 1;
    switch (try parseOptionalPositive(ctx.allocator, parsed.value.object, "start_line")) {
        .missing => {},
        .value => |value| start_line = value,
        .failure => |body| return .{ .failure = body },
    }
    var line_count: usize = tool_dispatch.default_max_read_file_lines;
    var has_line_count = false;
    switch (try parseOptionalPositive(ctx.allocator, parsed.value.object, "line_count")) {
        .missing => {},
        .value => |value| {
            line_count = @min(value, max_line_count);
            has_line_count = true;
        },
        .failure => |body| return .{ .failure = body },
    }
    switch (try parseOptionalPositive(ctx.allocator, parsed.value.object, "end_line")) {
        .missing => {},
        .value => |end_line| {
            if (has_line_count) {
                return .{ .failure = try mem_utils.dupe(ctx.allocator, "read_file cannot combine line_count with end_line") };
            }
            if (end_line < start_line) {
                return .{ .failure = try mem_utils.dupe(ctx.allocator, "read_file field \"end_line\" must be greater than or equal to \"start_line\"") };
            }
            line_count = @min(end_line - start_line + 1, max_line_count);
        },
        .failure => |body| return .{ .failure = body },
    }

    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{
        .path = try mem_utils.dupe(ctx.allocator, path_value.string),
        .start_line = start_line,
        .line_count = line_count,
    };
    errdefer input.deinit(ctx.allocator);

    return .{ .input = .{ .ptr = input, .deinit_fn = tool_dispatch.deinitInput(Input) } };
}

const PositiveParse = union(enum) {
    missing,
    value: usize,
    failure: []u8,
};

fn parseOptionalPositive(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) tool_dispatch.DispatchError!PositiveParse {
    const value = object.get(key) orelse return .missing;
    if (value != .integer or value.integer < 1) {
        return .{ .failure = try std.fmt.allocPrint(alloc, "read_file field \"{s}\" must be a positive integer", .{key}) };
    }
    return .{ .value = @intCast(value.integer) };
}

/// Normalizes and validates the owned Input before permission checks.
pub fn validate(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!?[]u8 {
    const input = erased.as(Input);
    const trimmed = std.mem.trim(u8, input.path, whitespace);
    try replacePath(ctx.allocator, input, trimmed);

    if (input.path.len == 0) {
        return try mem_utils.dupe(ctx.allocator, "read_file field \"path\" must not be empty");
    }
    return null;
}

fn replacePath(alloc: Allocator, input: *Input, next: []const u8) tool_dispatch.DispatchError!void {
    if (std.mem.eql(u8, input.path, next)) return;
    const owned = try mem_utils.dupe(alloc, next);
    mem_utils.free(alloc, input.path);
    input.path = owned;
}

/// Reads the validated file and returns an owned tool result body.
pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);

    var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();

    const target = pathing.resolveWorkspaceOrExternalPath(arena, ctx.workspace_root, input.path) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return readFileFailure(ctx.allocator, err, input.path);
    };

    const zio = io_mod.getIo();
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), target, .no_follow) catch |err| {
        return readFileFailure(
            ctx.allocator,
            if (err == error.DurablePathUnsafe) error.NotRegularFile else err,
            target,
        );
    };
    defer file.close(zio);

    const stat = file.stat(zio) catch |err| {
        return readFileFailure(ctx.allocator, err, target);
    };
    const truncated_by_size = stat.size > max_snapshot_file_bytes;
    const read_len: usize = @intCast(@min(stat.size, max_snapshot_file_bytes));
    const content = try arena.alloc(u8, read_len);
    var read_buf: [8192]u8 = undefined;
    var reader = file.reader(zio, &read_buf);
    const actual_len = readIntoBuffer(&reader.interface, content) catch |err| {
        return readFileFailure(ctx.allocator, err, target);
    };
    const text = content[0..actual_len];
    const rel = pathing.workspaceRelativePath(arena, ctx.workspace_root, target) catch target;

    if (!text_utils.isModelSafeText(text)) {
        if (try imageToolResult(ctx, rel, text, stat.size, truncated_by_size or actual_len != stat.size)) |result| return result;
        tool_dispatch.reportToolResultMemory(ctx, .{
            .model_view_covers_full_file = false,
            .code_result = try binaryCodeResult(ctx, rel, stat.size),
        });
        return .{ .success = try std.fmt.allocPrint(
            ctx.allocator,
            "<path>{s}</path>\n<content>binary or non-utf8 file omitted ({d} bytes)</content>",
            .{ rel, stat.size },
        ) };
    }

    var selected = input.*;
    selected.line_count = @min(selected.line_count, ctx.max_read_file_lines);

    var records: std.ArrayList(LineRecord) = .empty;
    defer freeLineRecords(arena, &records);
    const content_budget = @max(
        min_page_content_budget_bytes,
        max_model_output_bytes -| (xmlEscapedLen(rel) + read_envelope_overhead_bytes),
    );
    const scan = try selectLinesFromContent(arena, text, &selected, ctx.max_read_file_line_len, content_budget, &records);
    const snapshot_covers_full_file = !truncated_by_size and actual_len == stat.size;
    const model_view_covers_full_file = snapshot_covers_full_file and modelViewCoversFullFile(&selected, scan, records.items.len);
    try recordSuccessfulRead(ctx, target, stat, scan.content_hash, model_view_covers_full_file, snapshot_covers_full_file);
    const code_result = if (ctx.structured_result)
        try textCodeResult(ctx.allocator, rel, &selected, records.items, scan, snapshot_covers_full_file)
    else
        null;
    errdefer if (code_result) |value| mem_utils.free(ctx.allocator, value);
    tool_dispatch.reportToolResultMemory(ctx, .{
        .model_view_covers_full_file = model_view_covers_full_file,
        .code_result = code_result,
    });

    return .{ .success = try formatReadOutput(ctx.allocator, rel, &selected, records.items, scan, snapshot_covers_full_file) };
}

/// Query reads reuse the existing query label vocabulary; ordinary file reads
/// retain their path-based presentation and text/code snapshots.
pub fn presentation(object: std.json.ObjectMap) ?tool_dispatch.CallPresentation {
    const query = object.get("query") orelse return null;
    if (query != .string) return null;
    return .{ .activity_kind = .read, .action_label = "Reading", .completed_action_label = "Read", .label_arg_kind = .query, .label_arg_default = "file" };
}

const TextCodeResult = struct {
    path: []const u8,
    start_line: usize,
    total_lines: usize,
    text: []const u8,
    truncated: bool,
};
const BinaryCodeResult = struct { path: []const u8, binary: bool, bytes: u64 };

pub const code_result_shape = "path (text) " ++ code_result_schema.describe(TextCodeResult, .{}) ++
    " | path (binary/image) " ++ code_result_schema.describe(BinaryCodeResult, .{});

/// Code-mode result for a text read: the selected lines without line-number
/// prefixes. `truncated` is true when lines remain past the selection, a line
/// was clipped, or the file exceeded the snapshot size.
fn textCodeResult(
    alloc: Allocator,
    rel: []const u8,
    input: *const Input,
    records: []const LineRecord,
    scan: ReadScan,
    snapshot_covers_full_file: bool,
) Allocator.Error![]u8 {
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&text);
    for (records, 0..) |record, index| {
        if (index != 0) text.writer.writeByte('\n') catch return error.OutOfMemory;
        text.writer.writeAll(record.text) catch return error.OutOfMemory;
    }
    const last_line = if (records.len > 0) records[records.len - 1].number else input.start_line -| 1;
    const truncated = scan.display_truncated or !snapshot_covers_full_file or last_line < scan.total_lines;
    return std.json.Stringify.valueAlloc(alloc, TextCodeResult{
        .path = rel,
        .start_line = input.start_line,
        .total_lines = scan.total_lines,
        .text = text.written(),
        .truncated = truncated,
    }, .{});
}

fn binaryCodeResult(ctx: tool_dispatch.DispatchContext, rel: []const u8, bytes: u64) Allocator.Error!?[]u8 {
    if (!ctx.structured_result) return null;
    return try std.json.Stringify.valueAlloc(ctx.allocator, BinaryCodeResult{
        .path = rel,
        .binary = true,
        .bytes = bytes,
    }, .{});
}

fn readFileFailure(alloc: Allocator, err: anyerror, path: []const u8) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (tool_result_errors.isFilesystemAccessDenied(err)) {
        return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(alloc, "read_file", path, err) };
    }

    if (err == error.NotRegularFile) {
        const details = [_]tool_result_errors.Detail{
            .{ .name = "field", .value = .{ .string = "path" } },
            .{ .name = "path", .value = .{ .string = path } },
            .{ .name = "error", .value = .{ .string = @errorName(err) } },
        };
        return .{ .failure = try tool_result_errors.toolExecutionFailureJson(alloc, .{
            .tool_name = "read_file",
            .message = "read_file requires a regular file",
            .details = &details,
            .suggestion = "Use glob_files to inspect directory contents, then choose a regular file.",
        }) };
    }
    const details = [_]tool_result_errors.Detail{
        .{ .name = "field", .value = .{ .string = "path" } },
        .{ .name = "path", .value = .{ .string = path } },
        .{ .name = "error", .value = .{ .string = @errorName(err) } },
    };
    return .{ .failure = try tool_result_errors.toolExecutionFailureJson(alloc, .{
        .tool_name = "read_file",
        .message = "read_file failed",
        .details = &details,
        .suggestion = "Run glob_files to discover matching paths, or check the path relative to the workspace.",
    }) };
}

fn readIntoBuffer(reader: *std.Io.Reader, buffer: []u8) !usize {
    var total: usize = 0;
    while (total < buffer.len) {
        const n = try reader.readSliceShort(buffer[total..]);
        if (n == 0) break;
        total += n;
    }
    return total;
}

/// Raw image bytes that fit the encoded tool-image attach limit.
const max_attach_image_bytes: usize = image_data.max_encoded_image_bytes / 4 * 3;

/// Attaches supported image files to the tool result so models with image
/// input receive the pixels inline through the normal tool-image pipeline.
/// Returns null for non-image or incompletely read content, which falls back
/// to the binary-omitted summary.
fn imageToolResult(
    ctx: tool_dispatch.DispatchContext,
    rel: []const u8,
    bytes: []const u8,
    file_size: u64,
    incomplete_read: bool,
) tool_dispatch.DispatchError!?tool_dispatch.ToolResult {
    if (incomplete_read) return null;
    const mime_type = image_data.detectMediaTypeFromBytes(bytes) orelse return null;
    const encoded_len = std.base64.standard.Encoder.calcSize(bytes.len);
    if (encoded_len > image_data.max_encoded_image_bytes) {
        tool_dispatch.reportToolResultMemory(ctx, .{
            .model_view_covers_full_file = false,
            .code_result = try binaryCodeResult(ctx, rel, file_size),
        });
        return .{ .success = try std.fmt.allocPrint(
            ctx.allocator,
            "<path>{s}</path>\n<content>image not attached: {s} is {d} bytes, over the {d}-byte attach limit</content>",
            .{ rel, mime_type, file_size, max_attach_image_bytes },
        ) };
    }
    const encoded = try ctx.allocator.alloc(u8, encoded_len);
    errdefer mem_utils.free(ctx.allocator, encoded);
    _ = std.base64.standard.Encoder.encode(encoded, bytes);
    const owned_mime = try mem_utils.dupe(ctx.allocator, mime_type);
    errdefer mem_utils.free(ctx.allocator, owned_mime);
    const images = try ctx.allocator.alloc(core_types.ToolImage, 1);
    errdefer mem_utils.free(ctx.allocator, images);
    images[0] = .{ .data = encoded, .mime_type = owned_mime };
    tool_dispatch.reportToolResultMemory(ctx, .{
        .model_view_covers_full_file = true,
        .code_result = try binaryCodeResult(ctx, rel, file_size),
    });
    return .{ .rich = .{
        .text = try std.fmt.allocPrint(
            ctx.allocator,
            "<path>{s}</path>\n<content>image attached ({s}, {d} bytes)</content>",
            .{ rel, mime_type, file_size },
        ),
        .images = images,
        .is_error = false,
    } };
}

const LineRecord = struct {
    number: usize,
    text: []u8,
};

const ReadScan = struct {
    total_lines: usize,
    content_hash: read_tracker.ContentHash,
    display_truncated: bool,
};

const DisplayBudget = struct {
    width: usize = 1,
    bytes: usize = 0,
};

const LineSelectionState = struct {
    alloc: Allocator,
    input: *const Input,
    max_line_len: usize,
    max_output_bytes: usize = max_model_output_bytes,
    records: *std.ArrayList(LineRecord),
    display_truncated: bool = false,
    stop_display: bool = false,
    budget: DisplayBudget = .{},

    fn keepLine(self: *LineSelectionState, line_number: usize, text: []const u8) !void {
        if (self.stop_display) return;
        if (line_number < self.input.start_line) return;
        if (self.records.items.len >= self.input.line_count) {
            self.display_truncated = true;
            self.stop_display = true;
            return;
        }
        const width = digitCount(line_number);
        if (width > self.budget.width) {
            self.budget.bytes += self.records.items.len * (width - self.budget.width);
            self.budget.width = width;
        }
        const clipped_len = @min(text.len, self.max_line_len);
        const line_truncated = text.len > self.max_line_len;
        const display_len = clipped_len + if (line_truncated) line_truncated_suffix.len else 0;
        const rendered_bytes = self.budget.bytes + renderedLineBytes(self.budget.width, display_len);
        if (rendered_bytes > self.max_output_bytes) {
            self.display_truncated = true;
            self.stop_display = true;
            return;
        }
        const display_text = try self.alloc.alloc(u8, display_len);
        errdefer mem_utils.free(self.alloc, display_text);
        @memcpy(display_text[0..clipped_len], text[0..clipped_len]);
        if (line_truncated) {
            self.display_truncated = true;
            @memcpy(display_text[clipped_len..], line_truncated_suffix);
        }
        try self.records.append(self.alloc, .{
            .number = line_number,
            .text = display_text,
        });
        self.budget.bytes = rendered_bytes;
    }
};

fn selectLinesFromContent(
    alloc: Allocator,
    content: []const u8,
    input: *const Input,
    max_line_len: usize,
    max_output_bytes: usize,
    records: *std.ArrayList(LineRecord),
) !ReadScan {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(content);

    var selection = LineSelectionState{
        .alloc = alloc,
        .input = input,
        .max_line_len = max_line_len,
        .max_output_bytes = max_output_bytes,
        .records = records,
    };
    var line_number: usize = 1;
    var total_lines: usize = 0;

    var start: usize = 0;
    while (start < content.len) : (line_number += 1) {
        const end = std.mem.findScalarPos(u8, content, start, '\n') orelse content.len;
        const line = content[start..end];
        total_lines = line_number;
        try selection.keepLine(line_number, line);
        if (end == content.len) break;
        start = end + 1;
    }

    return .{
        .total_lines = total_lines,
        .content_hash = hasher.finalResult(),
        .display_truncated = selection.display_truncated,
    };
}

fn modelViewCoversFullFile(input: *const Input, scan: ReadScan, returned_lines: usize) bool {
    return !scan.display_truncated and input.start_line == 1 and returned_lines == scan.total_lines;
}

fn recordSuccessfulRead(
    ctx: tool_dispatch.DispatchContext,
    path: []const u8,
    stat: std.Io.File.Stat,
    content_hash: read_tracker.ContentHash,
    model_view_covers_full_file: bool,
    snapshot_covers_full_file: bool,
) tool_dispatch.DispatchError!void {
    const tracker = ctx.read_tracker orelse return;
    try tracker.record(path, .{
        .mtime_ns = stat.mtime.nanoseconds,
        .content_hash = content_hash,
        .model_view_covers_full_file = model_view_covers_full_file,
        .snapshot_covers_full_file = snapshot_covers_full_file,
    });
}

fn xmlEscapedLen(text: []const u8) usize {
    var len: usize = 0;
    for (text) |ch| {
        len += switch (ch) {
            '&' => "&amp;".len,
            '<', '>' => "&lt;".len,
            else => 1,
        };
    }
    return len;
}

fn writeXmlText(writer: *std.Io.Writer, text: []const u8) !void {
    for (text) |ch| {
        switch (ch) {
            '&' => try writer.writeAll("&amp;"),
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            else => try writer.writeByte(ch),
        }
    }
}

fn formatReadOutput(
    alloc: Allocator,
    rel: []const u8,
    input: *const Input,
    records: []const LineRecord,
    scan: ReadScan,
    snapshot_covers_full_file: bool,
) tool_dispatch.DispatchError![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    out.writer.writeAll("<path>") catch return error.OutOfMemory;
    writeXmlText(&out.writer, rel) catch return error.OutOfMemory;
    out.writer.writeAll("</path>\n<content>\n") catch return error.OutOfMemory;
    if (records.len > 0) {
        writeRecords(&out.writer, records) catch return error.OutOfMemory;
    } else if (scan.total_lines > 0 and input.start_line > scan.total_lines) {
        if (snapshot_covers_full_file) {
            out.writer.print("<out_of_range start_line=\"{d}\" total_lines=\"{d}\"/>\n", .{ input.start_line, scan.total_lines }) catch return error.OutOfMemory;
        } else {
            out.writer.print("<out_of_range start_line=\"{d}\" total_lines=\"{d}+\" snapshot_capped=\"true\"/>\n", .{ input.start_line, scan.total_lines }) catch return error.OutOfMemory;
        }
    }

    const reached_eof = snapshot_covers_full_file and !scan.display_truncated and
        (records.len == 0 or records[records.len - 1].number >= scan.total_lines);
    const include_sentinel = !reached_eof;
    if (include_sentinel and (records.len > 0 or scan.display_truncated)) {
        writeTruncationSentinel(&out.writer, records, scan.total_lines, snapshot_covers_full_file) catch return error.OutOfMemory;
    }
    out.writer.writeAll("</content>") catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

fn writeRecords(writer: *std.Io.Writer, records: []const LineRecord) !void {
    const width = digitCount(records[records.len - 1].number);
    try writeRecordsWithWidth(writer, records, width);
}

fn writeRecordsWithWidth(writer: *std.Io.Writer, records: []const LineRecord, width: usize) !void {
    _ = width;
    for (records) |record| {
        try writer.print("{d} {s}\n", .{ record.number, record.text });
    }
}

fn writeTruncationSentinel(writer: *std.Io.Writer, records: []const LineRecord, total_lines: usize, snapshot_covers_full_file: bool) !void {
    if (records.len > 0) {
        const first = records[0].number;
        const last = records[records.len - 1].number;
        if (snapshot_covers_full_file) {
            try writer.print("<truncated shown_lines=\"{d}-{d}\" total_lines=\"{d}\"/>\n", .{ first, last, total_lines });
        } else {
            try writer.print("<truncated shown_lines=\"{d}-{d}\" total_lines=\"{d}+\" snapshot_capped=\"true\"/>\n", .{ first, last, total_lines });
        }
    } else if (snapshot_covers_full_file) {
        try writer.print("<truncated shown_lines=\"0\" total_lines=\"{d}\"/>\n", .{total_lines});
    } else {
        try writer.print("<truncated shown_lines=\"0\" total_lines=\"{d}+\" snapshot_capped=\"true\"/>\n", .{total_lines});
    }
}

fn renderedLineBytes(width: usize, text_len: usize) usize {
    return width + 1 + text_len + 1;
}

fn freeLineRecords(alloc: Allocator, records: *std.ArrayList(LineRecord)) void {
    for (records.items) |record| mem_utils.free(alloc, record.text);
    records.deinit(alloc);
}

fn digitCount(value: usize) usize {
    var n = value;
    var count: usize = 1;
    while (n >= 10) : (n /= 10) count += 1;
    return count;
}

/// Reports that read_file only observes filesystem state.
pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

/// Reports that read_file has no irreversible side effects.
pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

const read_file_dispatch_tool = tool_dispatch.Tool{
    .name = "read_file",
    .description = "Read file dispatch test fixture.",
    .model_schema = .{
        .name = "read_file",
        .description = "Read file dispatch test fixture.",
    },
    .executor_kind = .read_file,
    .activity_kind = .read,
    .permission_target_kind = .path_existing,
    .decode = decode,
    .validate = validate,
    .call = call,
    .reads_only_fn = readsOnly,
    .irreversible_fn = isIrreversible,
};

fn dispatchReadFileInWorkspace(alloc: Allocator, workspace_root: []const u8, args_json: []const u8) !tool_dispatch.DispatchResult {
    const registry = tool_dispatch.Registry{ .tools = &.{read_file_dispatch_tool} };
    return tool_dispatch.dispatchToolCall(.{ .allocator = alloc, .permission_mode = .auto, .workspace_root = workspace_root }, registry, .{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = args_json,
    });
}

fn dispatchReadPath(alloc: Allocator, path: []const u8) !tool_dispatch.DispatchResult {
    const args = try std.fmt.allocPrint(alloc, "{{\"path\":\"{s}\"}}", .{path});
    defer alloc.free(args);
    return dispatchReadFileInWorkspace(alloc, "", args);
}

fn dispatchReadFileWithTracker(alloc: Allocator, args_json: []const u8, tracker: *read_tracker.ReadTracker) !tool_dispatch.DispatchResult {
    const registry = tool_dispatch.Registry{ .tools = &.{read_file_dispatch_tool} };
    return tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = "",
        .read_tracker = tracker,
    }, registry, .{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = args_json,
    });
}

fn workspaceRoot(alloc: Allocator, tmp: std.testing.TmpDir) ![]u8 {
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
}

fn longLineText(alloc: Allocator, line_count: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var i: usize = 0;
    while (i < line_count) : (i += 1) {
        try out.appendSlice(alloc, "x\n");
    }
    return try out.toOwnedSlice(alloc);
}

test "read_file displays workspace paths relative and trims external absolute paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const inside = try test_env.writeTempFileRealpath(alloc, &tmp, "workspace/notes/today.txt", "hello\n");
    defer alloc.free(inside);
    const external = try test_env.writeTempFileRealpath(alloc, &tmp, "external.txt", "outside\n");
    defer alloc.free(external);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const padded = try std.fmt.allocPrint(alloc, "  {s}  ", .{external});
    defer alloc.free(padded);

    const cases = [_]struct { path: []const u8, shown: []const u8, line: []const u8 }{
        .{ .path = "notes/today.txt", .shown = "notes/today.txt", .line = "hello" },
        .{ .path = external, .shown = external, .line = "outside" },
        .{ .path = padded, .shown = external, .line = "outside" },
    };
    for (cases) |case| {
        const args = try std.fmt.allocPrint(alloc, "{{\"path\":\"{s}\"}}", .{case.path});
        defer alloc.free(args);
        const result = try dispatchReadFileInWorkspace(alloc, workspace, args);
        defer result.deinit(alloc);
        const expected = try std.fmt.allocPrint(alloc, "<path>{s}</path>\n<content>\n1 {s}\n</content>", .{ case.shown, case.line });
        defer alloc.free(expected);
        try std.testing.expectEqual(.success, result.status);
        try std.testing.expectEqualStrings(expected, result.body);
        try std.testing.expect(result.tool_result_memory.?.model_view_covers_full_file.?);
    }
}

test "read_file failures return structured recovery results" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { err: anyerror, path: []const u8, expected: []const []const u8 }{
        .{ .err = error.AccessDenied, .path = "/tmp/blocked/read.txt", .expected = &.{ "<tool_error type=\"tool_execution_failed\" tool=\"read_file\">", "path: /tmp/blocked/read.txt", "error: AccessDenied", "symlink", "</tool_error>" } },
        .{ .err = error.NotRegularFile, .path = "/tmp/search-pipe", .expected = &.{ "<tool_error type=\"tool_execution_failed\" tool=\"read_file\">", "read_file requires a regular file", "field: path", "path: /tmp/search-pipe", "error: NotRegularFile", "glob_files", "</tool_error>" } },
    };
    for (cases) |case| {
        const result = try readFileFailure(alloc, case.err, case.path);
        defer result.deinit(alloc);
        const body = switch (result) {
            .failure => |body| body,
            else => return error.TestExpectedFailure,
        };
        try std.testing.expect(try tool_result_errors.isToolExecutionFailedOutput(body));
        for (case.expected) |needle| try std.testing.expect(std.mem.find(u8, body, needle) != null);
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const missing = try dispatchReadFileInWorkspace(alloc, workspace, "{\"path\":\"missing.txt\"}");
    defer missing.deinit(alloc);
    try std.testing.expectEqual(.failure, missing.status);
    try std.testing.expect(try tool_result_errors.isToolExecutionFailedOutput(missing.body));
    try std.testing.expect(std.mem.find(u8, missing.body, "<tool_error type=\"tool_execution_failed\" tool=\"read_file\">") != null);
    try std.testing.expect(std.mem.find(u8, missing.body, "field: path") != null);
    try std.testing.expect(std.mem.find(u8, missing.body, "error: FileNotFound") != null);
    try std.testing.expect(std.mem.endsWith(u8, missing.body, "</tool_error>"));
}

test "read_file reports code_result only for structured callers" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "file.txt", .data = "one\ntwo\nthree\n" });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "blob.bin", .data = "\x00\x01\x02\xff" });
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const registry = tool_dispatch.Registry{ .tools = &.{read_file_dispatch_tool} };

    for ([_]bool{ false, true }) |structured| {
        const result = try tool_dispatch.dispatchToolCall(.{
            .allocator = alloc,
            .permission_mode = .auto,
            .workspace_root = workspace,
            .structured_result = structured,
        }, registry, .{ .id = "c", .name = "read_file", .arguments_json = "{\"path\":\"file.txt\",\"start_line\":2,\"line_count\":1}" });
        defer result.deinit(alloc);
        const code_result = result.tool_result_memory.?.code_result;
        if (!structured) {
            try std.testing.expect(code_result == null);
            continue;
        }
        try std.testing.expectEqualStrings(
            "{\"path\":\"file.txt\",\"start_line\":2,\"total_lines\":3,\"text\":\"two\",\"truncated\":true}",
            code_result.?,
        );
    }

    const binary = try tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace,
        .structured_result = true,
    }, registry, .{ .id = "c", .name = "read_file", .arguments_json = "{\"path\":\"blob.bin\"}" });
    defer binary.deinit(alloc);
    try std.testing.expectEqualStrings(
        "{\"path\":\"blob.bin\",\"binary\":true,\"bytes\":4}",
        binary.tool_result_memory.?.code_result.?,
    );
}

test "read_file omits binary content using active success output" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_env.writeTempFileRealpath(alloc, &tmp, "binary.txt", "hello\x00world\n");
    defer alloc.free(path);

    const result = try dispatchReadPath(alloc, path);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "binary or non-utf8 file omitted") != null);
    try std.testing.expect(!result.tool_result_memory.?.model_view_covers_full_file.?);
}

const test_png_base64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

fn writeTestImage(alloc: Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    const size = try decoder.calcSizeForSlice(test_png_base64);
    const bytes = try alloc.alloc(u8, size);
    defer alloc.free(bytes);
    try decoder.decode(bytes, test_png_base64);
    return test_env.writeTempFileRealpath(alloc, tmp, name, bytes);
}

test "read_file attaches images detected by magic bytes across extensions" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "pixel.png", "pixel.bin" }) |name| {
        const path = try writeTestImage(alloc, &tmp, name);
        defer alloc.free(path);
        const result = try dispatchReadPath(alloc, path);
        defer result.deinit(alloc);
        try std.testing.expectEqual(.success, result.status);
        try std.testing.expect(std.mem.find(u8, result.body, "image attached (image/png") != null);
        try std.testing.expectEqual(@as(usize, 1), result.images.len);
        try std.testing.expectEqualStrings("image/png", result.images[0].mime_type);
        try std.testing.expectEqualStrings(test_png_base64, result.images[0].data);
        try std.testing.expect(result.tool_result_memory.?.model_view_covers_full_file.?);
    }
}

test "read_file reports images over the attach limit without pixels" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const header = "\x89PNG\r\n\x1a\n";
    const bytes = try alloc.alloc(u8, max_attach_image_bytes + 1);
    defer alloc.free(bytes);
    @memset(bytes, 0xAB);
    @memcpy(bytes[0..header.len], header);
    const path = try test_env.writeTempFileRealpath(alloc, &tmp, "big.png", bytes);
    defer alloc.free(path);

    const result = try dispatchReadPath(alloc, path);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "image not attached") != null);
    try std.testing.expectEqual(@as(usize, 0), result.images.len);
    try std.testing.expect(!result.tool_result_memory.?.model_view_covers_full_file.?);
}

test "read_file reports capped snapshots for oversized text files" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try alloc.alloc(u8, max_snapshot_file_bytes + 1);
    defer alloc.free(bytes);
    @memset(bytes, 'x');
    const path = try test_env.writeTempFileRealpath(alloc, &tmp, "large.txt", bytes);
    defer alloc.free(path);

    const result = try dispatchReadPath(alloc, path);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "snapshot_capped=\"true\"") != null);
}

test "read_file caps inline page at 20 KiB on clean line boundaries" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file_buf: std.Io.Writer.Allocating = .init(alloc);
    defer file_buf.deinit();
    for (1..361) |n| {
        try file_buf.writer.print("line {d:0>3}: {s}\n", .{ n, "abcdefghij" ** 7 });
    }
    // ~29 KiB file (> 24 KiB result_store threshold) must paginate cleanly <= 20 KiB.
    try std.testing.expect(file_buf.written().len > 24 * 1024);
    const path = try test_env.writeTempFileRealpath(alloc, &tmp, "shapes.owl", file_buf.written());
    defer alloc.free(path);

    const result = try dispatchReadPath(alloc, path);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(result.body.len <= max_model_output_bytes);
    try std.testing.expect(std.mem.find(u8, result.body, "<truncated shown_lines=\"1-") != null);
    try std.testing.expect(std.mem.find(u8, result.body, "total_lines=\"360\"/>") != null);
    try std.testing.expect(std.mem.find(u8, result.body, "[showing ") == null);
    try std.testing.expect(!result.tool_result_memory.?.model_view_covers_full_file.?);

    // XML-escaped path expansion must not push the formatted envelope over 20 KiB.
    const escaped_path = try test_env.writeTempFileRealpath(alloc, &tmp, "a&b&c&d&e&f&g&h&i&j&k&l.owl", file_buf.written());
    defer alloc.free(escaped_path);
    const escaped_result = try dispatchReadPath(alloc, escaped_path);
    defer escaped_result.deinit(alloc);
    try std.testing.expectEqual(.success, escaped_result.status);
    try std.testing.expect(escaped_result.body.len <= max_model_output_bytes);
}

test "read_file records model coverage separately from the complete snapshot" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const long_line = try alloc.alloc(u8, tool_dispatch.default_max_read_file_line_len + 1);
    defer alloc.free(long_line);
    @memset(long_line, 'a');
    const line_cap_text = try longLineText(alloc, tool_dispatch.default_max_read_file_lines);
    defer alloc.free(line_cap_text);
    const over_cap_text = try longLineText(alloc, tool_dispatch.default_max_read_file_lines + 1);
    defer alloc.free(over_cap_text);
    const three_lines = "one\ntwo\nthree\n";

    const cases = [_]struct {
        content: []const u8,
        window: []const u8 = "",
        rendered: ?[]const u8 = null,
        truncation_note: ?[]const u8 = null,
        model_full: bool,
    }{
        .{ .content = "one\ntwo\n", .model_full = true },
        .{ .content = "", .rendered = "\n", .model_full = true },
        .{ .content = "one\ntwo\n", .window = ",\"start_line\":5", .rendered = "\n<out_of_range start_line=\"5\" total_lines=\"2\"/>\n", .model_full = false },
        .{ .content = three_lines, .window = ",\"start_line\":2,\"line_count\":1", .rendered = "\n2 two\n<truncated shown_lines=\"2-2\" total_lines=\"3\"/>\n", .model_full = false },
        .{ .content = three_lines, .window = ",\"start_line\":2,\"line_count\":2", .rendered = "\n2 two\n3 three\n", .model_full = false },
        .{ .content = long_line, .truncation_note = line_truncated_suffix, .model_full = false },
        .{ .content = line_cap_text[0 .. line_cap_text.len - 1], .model_full = true },
        .{ .content = over_cap_text, .model_full = false },
    };
    for (cases) |case| {
        const path = try test_env.writeTempFileRealpath(alloc, &tmp, "file.txt", case.content);
        defer alloc.free(path);
        const args = try std.fmt.allocPrint(alloc, "{{\"path\":\"{s}\"{s}}}", .{ path, case.window });
        defer alloc.free(args);
        var tracker = read_tracker.ReadTracker.init(alloc);
        defer tracker.deinit();
        const result = try dispatchReadFileWithTracker(alloc, args, &tracker);
        defer result.deinit(alloc);
        try std.testing.expectEqual(.success, result.status);
        if (case.rendered) |rendered| {
            const expected = try std.fmt.allocPrint(alloc, "<path>{s}</path>\n<content>{s}</content>", .{ path, rendered });
            defer alloc.free(expected);
            try std.testing.expectEqualStrings(expected, result.body);
        }
        if (case.truncation_note) |note| try std.testing.expect(std.mem.find(u8, result.body, note) != null);
        const record = tracker.lookup(path).?;
        try std.testing.expectEqual(case.model_full, record.model_view_covers_full_file);
        try std.testing.expect(record.snapshot_covers_full_file);
        try std.testing.expectEqualSlices(u8, &read_tracker.contentHash(case.content), &record.content_hash);
    }
}

test "read_file formats out_of_range XML tag for full and capped snapshots" {
    const alloc = std.testing.allocator;
    const input = Input{ .path = @constCast("file.txt"), .start_line = 50, .line_count = 10 };
    const scan = ReadScan{ .total_lines = 12, .content_hash = undefined, .display_truncated = false };

    const full_body = try formatReadOutput(alloc, "file.txt", &input, &.{}, scan, true);
    defer alloc.free(full_body);
    try std.testing.expectEqualStrings(
        "<path>file.txt</path>\n<content>\n<out_of_range start_line=\"50\" total_lines=\"12\"/>\n</content>",
        full_body,
    );

    const capped_body = try formatReadOutput(alloc, "file.txt", &input, &.{}, scan, false);
    defer alloc.free(capped_body);
    try std.testing.expectEqualStrings(
        "<path>file.txt</path>\n<content>\n<out_of_range start_line=\"50\" total_lines=\"12+\" snapshot_capped=\"true\"/>\n</content>",
        capped_body,
    );
}

test "read_file display budget tracks line number width growth" {
    const alloc = std.testing.allocator;
    var records: std.ArrayList(LineRecord) = .empty;
    defer freeLineRecords(alloc, &records);
    const input = Input{ .path = &.{}, .start_line = 1, .line_count = max_line_count };
    var selection = LineSelectionState{
        .alloc = alloc,
        .input = &input,
        .max_line_len = max_model_output_bytes,
        .records = &records,
    };

    try selection.keepLine(9, "aa");
    try std.testing.expect(!selection.display_truncated);
    try std.testing.expectEqual(@as(usize, 1), selection.budget.width);
    try std.testing.expectEqual(renderedLineBytes(1, "aa".len), selection.budget.bytes);

    try selection.keepLine(10, "bbb");
    try std.testing.expect(!selection.display_truncated);
    try std.testing.expectEqual(@as(usize, 2), selection.budget.width);
    try std.testing.expectEqual(renderedLineBytes(2, "aa".len) + renderedLineBytes(2, "bbb".len), selection.budget.bytes);
}

test "read_file supports inclusive end_line and rejects conflicting or inverted bounds" {
    const alloc = std.testing.allocator;
    const valid = try decode(.{ .allocator = alloc }, "{\"path\":\"file.txt\",\"start_line\":3,\"end_line\":5}");
    const input = switch (valid) {
        .input => |value| value,
        .failure => |reason| {
            defer alloc.free(reason);
            return error.TestUnexpectedDecodeFailure;
        },
    };
    defer input.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), input.as(Input).start_line);
    try std.testing.expectEqual(@as(usize, 3), input.as(Input).line_count);

    try tool_dispatch.expectDecodeFailure(decode, "{\"path\":\"file.txt\",\"start_line\":5,\"end_line\":3}", "read_file field \"end_line\" must be greater than or equal to \"start_line\"");
    try tool_dispatch.expectDecodeFailure(decode, "{\"path\":\"file.txt\",\"start_line\":1,\"line_count\":10,\"end_line\":5}", "read_file cannot combine line_count with end_line");
}
