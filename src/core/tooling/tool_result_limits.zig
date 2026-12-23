const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const Allocator = std.mem.Allocator;

pub const default_max_tool_result_bytes: usize = 64 * 1024;
pub const min_configured_tool_result_bytes: usize = 1024;

pub fn resolveMaxToolResultBytes(setting: ?usize, default_value: usize) usize {
    return setting orelse default_value;
}

pub const PreparedModelOutput = struct {
    model_output: []u8,
    truncated: bool,
};

/// Returns an owned sanitized copy before any model cap.
pub fn prepareSanitizedOutput(
    alloc: Allocator,
    raw: []const u8,
) error{OutOfMemory}![]u8 {
    var scratch_impl = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_impl);
    const sanitized = try text_utils.sanitizeModelText(scratch_impl.allocator(), raw);
    return mem_utils.dupe(alloc, sanitized);
}

pub fn prepareModelOutput(
    alloc: Allocator,
    tool_name: []const u8,
    raw: []const u8,
    max_bytes: usize,
) error{OutOfMemory}![]const u8 {
    return (try prepareModelOutputWithTruncation(
        alloc,
        tool_name,
        raw,
        max_bytes,
    )).model_output;
}

pub fn prepareModelOutputWithTruncation(
    alloc: Allocator,
    tool_name: []const u8,
    raw: []const u8,
    max_bytes: usize,
) error{OutOfMemory}!PreparedModelOutput {
    var scratch_impl = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_impl);
    const scratch = scratch_impl.allocator();

    const sanitized = try text_utils.sanitizeModelText(scratch, raw);
    const capped = try truncateText(scratch, .{
        .text = sanitized,
        .max_bytes = max_bytes,
        .marker = try std.fmt.allocPrint(
            scratch,
            "\n... [tool result truncated for {s}: original {d} bytes; cap is {d} bytes]\n",
            .{ tool_name, sanitized.len, max_bytes },
        ),
        .trace_scope = "tool",
        .trace_label = tool_name,
    });
    return .{
        .model_output = try mem_utils.dupe(alloc, capped),
        .truncated = sanitized.len > max_bytes,
    };
}

pub fn modelProjectionPreservesText(
    request_scratch: Allocator,
    raw: []const u8,
) error{OutOfMemory}!bool {
    const sanitized = try text_utils.sanitizeModelText(request_scratch, raw);
    return std.mem.eql(u8, raw, sanitized);
}

test "model projection stability rejects non-utf8 identities" {
    var scratch_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const invalid_utf8 = [_]u8{0xff};

    try std.testing.expect(try modelProjectionPreservesText(scratch, "mcp_datadog_list_incidents"));
    try std.testing.expect(!try modelProjectionPreservesText(scratch, &invalid_utf8));
}

pub const PreparedInlineResult = struct {
    model_output: []u8,
    memory: types.ToolResultMemory,
};

pub fn prepareInlineResult(
    alloc: Allocator,
    tool_name: []const u8,
    raw_output: []const u8,
    max_bytes: usize,
) error{OutOfMemory}!PreparedInlineResult {
    const prepared = try prepareModelOutputWithTruncation(
        alloc,
        tool_name,
        raw_output,
        max_bytes,
    );
    return .{
        .model_output = prepared.model_output,
        .memory = .{
            .output_handle = null,
            .preview = null,
            .output_bytes = raw_output.len,
            .stored_output_bytes = prepared.model_output.len,
            .truncated = prepared.truncated,
        },
    };
}

pub const TruncateOptions = struct {
    text: []const u8,
    max_bytes: usize,
    marker: []const u8,
    trace_scope: []const u8 = "tool",
    trace_label: []const u8 = "result",
};

pub fn truncateText(arena: std.mem.Allocator, opts: TruncateOptions) ![]const u8 {
    if (opts.text.len <= opts.max_bytes) return opts.text;

    telemetry.log(.warn, opts.trace_scope, .{}, "model-facing tool result truncated label={s} original_bytes={d} cap_bytes={d}", .{ opts.trace_label, opts.text.len, opts.max_bytes });

    if (opts.max_bytes <= opts.marker.len) return try mem_utils.dupe(arena, opts.marker);

    // Preserve both head and tail (biased toward the tail where compiler errors,
    // test failures, and stack traces usually land) on valid UTF-8 boundaries.
    const retained_bytes = opts.max_bytes - opts.marker.len;
    const head_budget = if (retained_bytes >= 64) retained_bytes * 35 / 100 else retained_bytes / 2;
    const tail_budget = retained_bytes - head_budget;
    const head_end = text_utils.utf8BackwardBoundary(opts.text, head_budget);
    const tail_start = text_utils.utf8ForwardBoundary(opts.text, opts.text.len - tail_budget);

    if (head_end == 0 and tail_start >= opts.text.len) return try mem_utils.dupe(arena, opts.marker);
    if (tail_start >= opts.text.len) return try std.mem.concat(arena, u8, &.{ opts.text[0..head_end], opts.marker });
    if (head_end == 0) return try std.mem.concat(arena, u8, &.{ opts.marker, opts.text[tail_start..] });
    return try std.mem.concat(arena, u8, &.{ opts.text[0..head_end], opts.marker, opts.text[tail_start..] });
}

test "prepareModelOutput preserves quoted sensitive assignments verbatim" {
    const alloc = std.testing.allocator;
    const raw = "API_KEY=\"secret-value-123456\"";
    const output = try prepareModelOutput(alloc, "run_command", raw, default_max_tool_result_bytes);
    defer alloc.free(@constCast(output));

    try std.testing.expectEqualStrings(raw, output);
}

test "prepareModelOutput keeps complete codepoints at the cap" {
    const alloc = std.testing.allocator;
    const text = "x" ++ ("\xc3\xa9" ** 300);
    for ([_]usize{ 128, 129 }) |cap| {
        const output = try prepareModelOutput(alloc, "grep_files", text, cap);
        defer alloc.free(@constCast(output));
        try std.testing.expect(output.len <= cap);
        const marker_start = std.mem.find(u8, output, "\n... [tool result truncated").?;
        const marker_end = std.mem.indexOfPos(u8, output, marker_start + 1, "]\n").? + 2;
        const prefix = output[0..marker_start];
        const suffix = output[marker_end..];
        try std.testing.expect(std.unicode.utf8ValidateSlice(prefix));
        try std.testing.expect(std.unicode.utf8ValidateSlice(suffix));
        try std.testing.expect(std.mem.endsWith(u8, prefix, "\xc3\xa9"));
        try std.testing.expect(std.mem.endsWith(u8, suffix, "\xc3\xa9"));
    }
}

test "prepareModelOutput preserves both head and tail errors on truncation" {
    const alloc = std.testing.allocator;
    const raw = "HEAD_INFO\n" ++ ("middle noise line\n" ** 60) ++ "FINAL_ERROR: assertion failed at line 42\n";
    const output = try prepareModelOutput(alloc, "mcp_build", raw, 320);
    defer alloc.free(@constCast(output));
    try std.testing.expect(output.len <= 320);
    try std.testing.expect(std.mem.find(u8, output, "HEAD_INFO") != null);
    try std.testing.expect(std.mem.find(u8, output, "FINAL_ERROR: assertion failed at line 42") != null);
    try std.testing.expect(std.mem.find(u8, output, "[tool result truncated for mcp_build:") != null);
}
