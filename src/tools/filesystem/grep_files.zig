const std = @import("std");
const test_tier = @import("test_tier");
const glob_pattern = @import("../../core/workspace/glob_pattern.zig");
const grep_search = @import("../../core/workspace/grep_search.zig");
const io_mod = @import("../../core/shared/io.zig");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const pathing = @import("../../core/workspace/pathing.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const fs_test_support = @import("fs_test_support.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_result_errors = @import("../../core/tooling/tool_result_errors.zig");
const test_env = @import("../../core/shared/test_env.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");
const workspace_files = @import("../../core/workspace/workspace_files.zig");
const code_result_schema = @import("../../core/tooling/code_result_schema.zig");

const Allocator = std.mem.Allocator;

const output_cap = grep_search.output_cap;
const context_lines_cap: usize = 5;
const context_file_byte_cap: usize = 200 * 1024;

const OutputMode = enum {
    matches,
    files_with_matches,
    count,
};

/// Typed input for the built-in grep_files tool.
pub const Input = struct {
    pattern: []u8,
    path: []u8,
    include: ?[]u8,
    case_insensitive: bool,
    mode: OutputMode = .matches,
    head_limit: usize,
    offset: usize,
    context_lines: usize = 0,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        mem_utils.free(alloc, self.pattern);
        mem_utils.free(alloc, self.path);
        if (self.include) |include| mem_utils.free(alloc, include);
    }
};

/// Decodes grep_files JSON into an owned Input released by ToolInput.deinit.
pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, args_json, .{}) catch {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "grep_files arguments must be valid JSON") };
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "grep_files arguments must be an object") };
    }

    const pattern_value = parsed.value.object.get("pattern") orelse {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "grep_files requires string field \"pattern\"") };
    };
    if (pattern_value != .string) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "grep_files field \"pattern\" must be a string") };
    }

    const path_string = tool_args.optionalStringArg(parsed.value.object, "path");
    const include_string = tool_args.optionalStringArg(parsed.value.object, "include");
    const case_insensitive = if (parsed.value.object.get("case_insensitive")) |value| switch (value) {
        .bool => |enabled| enabled,
        else => false,
    } else false;
    const mode = parseOutputMode(parsed.value.object);

    const head_limit = switch (try parseOptionalInteger(ctx.allocator, parsed.value.object, "head_limit", 1, "positive")) {
        .missing => output_cap,
        .value => |value| @min(value, output_cap),
        .failure => |body| return .{ .failure = body },
    };
    const offset = switch (try parseOptionalInteger(ctx.allocator, parsed.value.object, "offset", 0, "non-negative")) {
        .missing => 0,
        .value => |value| value,
        .failure => |body| return .{ .failure = body },
    };
    const context_lines = switch (try parseOptionalInteger(ctx.allocator, parsed.value.object, "context_lines", 0, "non-negative")) {
        .missing => 0,
        .value => |value| @min(value, context_lines_cap),
        .failure => |body| return .{ .failure = body },
    };

    const owned_pattern = try mem_utils.dupe(ctx.allocator, pattern_value.string);
    errdefer mem_utils.free(ctx.allocator, owned_pattern);
    const effective_path = if (path_string) |path|
        if (path.len == 0) "." else path
    else
        ".";
    const owned_path = try mem_utils.dupe(ctx.allocator, effective_path);
    errdefer mem_utils.free(ctx.allocator, owned_path);
    const owned_include = if (include_string) |value| try mem_utils.dupe(ctx.allocator, value) else null;
    errdefer if (owned_include) |include| mem_utils.free(ctx.allocator, include);

    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{
        .pattern = owned_pattern,
        .path = owned_path,
        .include = owned_include,
        .case_insensitive = case_insensitive,
        .mode = mode,
        .head_limit = head_limit,
        .offset = offset,
        .context_lines = context_lines,
    };

    return .{ .input = .{ .ptr = input, .deinit_fn = tool_dispatch.deinitInput(Input) } };
}

fn parseOutputMode(object: std.json.ObjectMap) OutputMode {
    const raw = tool_args.optionalStringArg(object, "mode") orelse return .matches;
    if (std.mem.eql(u8, raw, "count")) return .count;
    if (std.mem.eql(u8, raw, "files_with_matches")) return .files_with_matches;
    return .matches;
}

const OptionalIntegerParse = union(enum) {
    missing,
    value: usize,
    failure: []u8,
};

fn parseOptionalInteger(
    alloc: Allocator,
    object: std.json.ObjectMap,
    key: []const u8,
    min_value: i64,
    description: []const u8,
) tool_dispatch.DispatchError!OptionalIntegerParse {
    const value = object.get(key) orelse return .missing;
    if (value != .integer or value.integer < min_value) {
        return .{ .failure = try std.fmt.allocPrint(alloc, "grep_files field \"{s}\" must be a {s} integer", .{ key, description }) };
    }
    return .{ .value = @intCast(value.integer) };
}

/// Searches the resolved root and returns an owned tool result body.
pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return callWithOps(ctx, erased, .{});
}

const StatRootFn = *const fn ([]const u8) anyerror!std.Io.File.Stat;
const CollectDirectoryFn = *const fn (
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    bool,
    []const []const u8,
    ?glob_pattern.Pattern,
    ?*workspace_files.DiscoveryMemo,
) anyerror!grep_search.Result;
const CollectFileFn = *const fn (
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    bool,
    ?glob_pattern.Pattern,
) anyerror!grep_search.Result;
const CountDirectoryFn = *const fn (
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    bool,
    []const []const u8,
    ?glob_pattern.Pattern,
    ?*workspace_files.DiscoveryMemo,
) anyerror!grep_search.CountResult;
const CountFileFn = *const fn (
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    bool,
    ?glob_pattern.Pattern,
) anyerror!grep_search.CountResult;

const CallOps = struct {
    stat_root: StatRootFn = statRoot,
    collect_directory: CollectDirectoryFn = grep_search.collectDirectoryMatchesWithDiscovery,
    collect_file: CollectFileFn = grep_search.collectRegularFileRoot,
    count_directory: CountDirectoryFn = grep_search.countDirectoryMatchesWithDiscovery,
    count_file: CountFileFn = grep_search.countRegularFileRoot,
};

const SearchOutcome = union(enum) {
    matches: grep_search.Result,
    count: grep_search.CountResult,
    failure: []u8,
};

fn callWithOps(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput, ops: CallOps) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);

    var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();

    const absolute_root = pathing.resolveWorkspaceOrExternalPath(arena, ctx.workspace_root, input.path) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (tool_result_errors.isFilesystemAccessDenied(err)) {
            return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(ctx.allocator, "grep_files", input.path, err) };
        }
        return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "Unable to resolve grep search root: {s} ({s})", .{ input.path, @errorName(err) }) };
    };

    var include_pattern: ?glob_pattern.Pattern = null;
    if (input.include) |include| {
        include_pattern = glob_pattern.Pattern.compile(arena, include) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PatternTooLong => return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "grep_files field \"include\" must be at most {d} bytes", .{glob_pattern.max_pattern_bytes}) },
        };
    }

    const root_stat = ops.stat_root(absolute_root) catch |err| {
        if (tool_result_errors.isFilesystemAccessDenied(err)) {
            return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(ctx.allocator, "grep_files", absolute_root, err) };
        }
        return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "Unable to stat grep search root: {s} ({s})", .{ absolute_root, @errorName(err) }) };
    };

    const outcome = try searchGrepRoot(ctx, arena, input, absolute_root, root_stat, include_pattern, ops);
    if (ctx.structured_result) try reportCodeResult(ctx, arena, input, outcome);
    return switch (outcome) {
        .failure => |body| .{ .failure = body },
        .count => |count_result| .{ .success = try formatCount(ctx.allocator, input.pattern, count_result) },
        .matches => |search_result| switch (input.mode) {
            .matches => .{ .success = try formatMatches(ctx.allocator, arena, ctx.workspace_root, input.pattern, search_result, input.head_limit, input.offset, input.context_lines, ctx.max_list_entries, ctx.max_read_file_line_len) },
            .files_with_matches => .{ .success = try formatFilesWithMatches(ctx.allocator, arena, ctx.workspace_root, input.pattern, search_result, input.head_limit, input.offset, ctx.max_list_entries) },
            .count => unreachable,
        },
    };
}

const CodeMatch = struct {
    path: []const u8,
    line: usize,
    text: []const u8,
};

const MatchesCodeResult = struct { matches: []const CodeMatch, truncated: bool };
const PathsCodeResult = struct { paths: []const []const u8, truncated: bool };
const CountCodeResult = struct { count_lines: usize, count_files: usize };

pub const code_result_shape = "mode=matches " ++ code_result_schema.describe(MatchesCodeResult, .{}) ++
    " | mode=files_with_matches " ++ code_result_schema.describe(PathsCodeResult, .{}) ++
    " | mode=count " ++ code_result_schema.describe(CountCodeResult, .{});

/// Code-mode result built from the typed search outcome. Pagination matches
/// the model view (offset, head_limit, list cap); `truncated` is true when
/// more entries exist past the page or collection/discovery stopped early.
/// Context lines are omitted.
fn reportCodeResult(
    ctx: tool_dispatch.DispatchContext,
    arena: Allocator,
    input: *const Input,
    outcome: SearchOutcome,
) tool_dispatch.DispatchError!void {
    const json = switch (outcome) {
        .failure => return,
        .count => |result| try std.json.Stringify.valueAlloc(ctx.allocator, CountCodeResult{
            .count_lines = result.matching_lines,
            .count_files = result.matching_files,
        }, .{}),
        .matches => |result| blk: {
            const effective_limit = @min(input.head_limit, ctx.max_list_entries);
            const incomplete = result.truncated_reason != null or result.candidate_incomplete;
            switch (input.mode) {
                .matches => {
                    const start = @min(input.offset, result.matches.len);
                    const end = @min(start + effective_limit, result.matches.len);
                    const page = try arena.alloc(CodeMatch, end - start);
                    for (result.matches[start..end], page) |match, *entry| {
                        entry.* = .{
                            .path = try displayPathOrAbsolute(arena, ctx.workspace_root, match.absolute_path),
                            .line = match.line_number,
                            .text = text_utils.utf8PrefixByBytes(match.line, ctx.max_read_file_line_len),
                        };
                    }
                    break :blk try std.json.Stringify.valueAlloc(ctx.allocator, MatchesCodeResult{
                        .matches = page,
                        .truncated = incomplete or end < result.matches.len,
                    }, .{});
                },
                .files_with_matches => {
                    var seen = std.StringHashMap(void).init(arena);
                    var files: std.ArrayList([]const u8) = .empty;
                    for (result.matches) |match| {
                        if (seen.contains(match.absolute_path)) continue;
                        try seen.put(match.absolute_path, {});
                        try files.append(arena, try displayPathOrAbsolute(arena, ctx.workspace_root, match.absolute_path));
                    }
                    const start = @min(input.offset, files.items.len);
                    const end = @min(start + effective_limit, files.items.len);
                    break :blk try std.json.Stringify.valueAlloc(ctx.allocator, PathsCodeResult{
                        .paths = files.items[start..end],
                        .truncated = incomplete or end < files.items.len,
                    }, .{});
                },
                .count => unreachable,
            }
        },
    };
    tool_dispatch.reportToolResultMemory(ctx, .{ .code_result = json });
}

fn displayPathOrAbsolute(arena: Allocator, workspace_root: []const u8, absolute_path: []const u8) Allocator.Error![]const u8 {
    return displayPath(arena, workspace_root, absolute_path) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return absolute_path;
    };
}

fn searchGrepRoot(
    ctx: tool_dispatch.DispatchContext,
    arena: Allocator,
    input: *const Input,
    absolute_root: []const u8,
    root_stat: std.Io.File.Stat,
    include_pattern: ?glob_pattern.Pattern,
    ops: CallOps,
) tool_dispatch.DispatchError!SearchOutcome {
    return switch (root_stat.kind) {
        .directory => switch (input.mode) {
            .count => .{ .count = ops.count_directory(arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, ctx.ignored_list_entries, include_pattern, ctx.workspace_discovery_memo) catch |err| {
                return searchFailure(ctx.allocator, absolute_root, "walk grep search root", err);
            } },
            .matches, .files_with_matches => .{ .matches = ops.collect_directory(arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, ctx.ignored_list_entries, include_pattern, ctx.workspace_discovery_memo) catch |err| {
                return searchFailure(ctx.allocator, absolute_root, "walk grep search root", err);
            } },
        },
        .file => switch (input.mode) {
            .count => .{ .count = ops.count_file(arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, include_pattern) catch |err| {
                return searchFailure(ctx.allocator, absolute_root, "scan grep file root", err);
            } },
            .matches, .files_with_matches => .{ .matches = ops.collect_file(arena, ctx.workspace_root, absolute_root, input.pattern, input.case_insensitive, include_pattern) catch |err| {
                return searchFailure(ctx.allocator, absolute_root, "scan grep file root", err);
            } },
        },
        else => .{ .failure = try std.fmt.allocPrint(ctx.allocator, "Not a regular file or directory: {s}", .{absolute_root}) },
    };
}

fn searchFailure(
    alloc: Allocator,
    absolute_root: []const u8,
    action: []const u8,
    err: anyerror,
) tool_dispatch.DispatchError!SearchOutcome {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (tool_result_errors.isFilesystemAccessDenied(err)) {
        return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(alloc, "grep_files", absolute_root, err) };
    }
    return .{ .failure = try std.fmt.allocPrint(alloc, "Unable to {s}: {s} ({s})", .{ action, absolute_root, @errorName(err) }) };
}

fn statRoot(absolute_root: []const u8) anyerror!std.Io.File.Stat {
    return std.Io.Dir.cwd().statFile(io_mod.getIo(), absolute_root, .{});
}

fn formatMatches(
    alloc: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    pattern: []const u8,
    result: grep_search.Result,
    head_limit: usize,
    offset: usize,
    context_lines: usize,
    max_list_entries: usize,
    max_read_file_line_len: usize,
) tool_dispatch.DispatchError![]u8 {
    const matches = result.matches;
    const effective_limit = @min(head_limit, max_list_entries);
    const start = @min(offset, matches.len);
    const end = @min(start + effective_limit, matches.len);
    const emitted = end - start;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    const has_notes = result.truncated_reason != null or result.candidate_incomplete or result.skipped_overlong > 0;
    out.writer.print("<grep pattern=\"{s}\" matches=\"{d}\"", .{ pattern, emitted }) catch return error.OutOfMemory;
    if (matches.len > 0 and (start > 0 or end < matches.len)) {
        out.writer.print(" total=\"{d}\" offset=\"{d}\"", .{ matches.len, start }) catch return error.OutOfMemory;
    }
    if (end < matches.len) {
        out.writer.print(" next_offset=\"{d}\"", .{end}) catch return error.OutOfMemory;
    }
    if (emitted == 0 and !has_notes) {
        out.writer.writeAll(">\n(no matches)\n</grep>") catch return error.OutOfMemory;
        return try out.toOwnedSlice();
    }
    out.writer.writeAll(">\n") catch return error.OutOfMemory;
    if (emitted > 0) {
        var context_cache = std.StringHashMap(?[]const u8).init(arena);
        var last_path: ?[]const u8 = null;
        var last_emitted_line: usize = 0;
        const page = matches[start..end];
        for (page, 0..) |match, page_index| {
            const display_path = displayPath(arena, workspace_root, match.absolute_path) catch |err| fallback: {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                break :fallback match.absolute_path;
            };
            const same_file = if (last_path) |prev| std.mem.eql(u8, prev, match.absolute_path) else false;
            if (!same_file) {
                if (last_path != null) {
                    out.writer.writeAll("</file>\n") catch return error.OutOfMemory;
                }
                out.writer.writeAll("<file path=\"") catch return error.OutOfMemory;
                writeXmlAttrEscaped(&out.writer, display_path) catch return error.OutOfMemory;
                out.writer.writeAll("\">\n") catch return error.OutOfMemory;
                last_path = match.absolute_path;
                last_emitted_line = 0;
            }
            const next_same_file_line: ?usize = if (page_index + 1 < page.len and
                std.mem.eql(u8, page[page_index + 1].absolute_path, match.absolute_path))
                page[page_index + 1].line_number
            else
                null;
            writeMatchWithContext(
                arena,
                &context_cache,
                &out.writer,
                match,
                context_lines,
                max_read_file_line_len,
                &last_emitted_line,
                next_same_file_line,
            ) catch return error.OutOfMemory;
        }
        if (last_path != null) {
            out.writer.writeAll("</file>\n") catch return error.OutOfMemory;
        }
    }
    try writeGrepResultNotes(&out.writer, result);
    out.writer.writeAll("</grep>") catch return error.OutOfMemory;

    return try out.toOwnedSlice();
}

fn writeXmlAttrEscaped(writer: *std.Io.Writer, text: []const u8) !void {
    for (text) |ch| {
        switch (ch) {
            '&' => try writer.writeAll("&amp;"),
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            '"' => try writer.writeAll("&quot;"),
            else => try writer.writeByte(ch),
        }
    }
}

fn writeMatchWithContext(
    arena: Allocator,
    context_cache: *std.StringHashMap(?[]const u8),
    writer: *std.Io.Writer,
    match: grep_search.Match,
    context_lines: usize,
    max_read_file_line_len: usize,
    last_emitted_line: *usize,
    next_same_file_line: ?usize,
) !void {
    const content = if (context_lines > 0) try cachedContextContent(arena, context_cache, match.absolute_path) else null;
    if (content) |text| {
        const raw_first = if (match.line_number > context_lines) match.line_number - context_lines else 1;
        const first_line = @max(raw_first, last_emitted_line.* + 1);
        if (first_line < match.line_number) {
            _ = try writeContextRange(writer, text, first_line, match.line_number, max_read_file_line_len);
        }
    }
    try writeMatchLine(writer, match, max_read_file_line_len);
    last_emitted_line.* = @max(last_emitted_line.*, match.line_number);
    if (content) |text| {
        const raw_end = match.line_number + context_lines + 1;
        const end_exclusive = if (next_same_file_line) |next_line| @min(raw_end, next_line) else raw_end;
        const after_start = @max(match.line_number + 1, last_emitted_line.* + 1);
        if (after_start < end_exclusive) {
            const emitted_to = try writeContextRange(writer, text, after_start, end_exclusive, max_read_file_line_len);
            if (emitted_to > last_emitted_line.*) last_emitted_line.* = emitted_to;
        }
    }
}

fn cachedContextContent(
    arena: Allocator,
    cache: *std.StringHashMap(?[]const u8),
    absolute_path: []const u8,
) !?[]const u8 {
    if (cache.get(absolute_path)) |cached| return cached;
    const loaded = try readContextContent(arena, absolute_path);
    try cache.put(absolute_path, loaded);
    return loaded;
}

fn readContextContent(arena: Allocator, absolute_path: []const u8) !?[]const u8 {
    var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), absolute_path, .{}) catch return null;
    defer file.close(io_mod.getIo());
    const content = io_mod.readFileToEnd(arena, &file, context_file_byte_cap + 1) catch return null;
    if (content.len > context_file_byte_cap) return null;
    if (!text_utils.isModelSafeText(content)) return null;
    return content;
}

fn writeContextRange(
    writer: *std.Io.Writer,
    content: []const u8,
    start_line: usize,
    end_line_exclusive: usize,
    max_read_file_line_len: usize,
) !usize {
    var line_number: usize = 1;
    var cursor: usize = 0;
    var last_written: usize = 0;
    while (nextRealLine(content, &cursor)) |line| : (line_number += 1) {
        if (line_number < start_line) continue;
        if (line_number >= end_line_exclusive) break;
        try writer.print("{d} ", .{line_number});
        try writeClippedLine(writer, line, max_read_file_line_len);
        last_written = line_number;
    }
    return last_written;
}

fn nextRealLine(content: []const u8, cursor: *usize) ?[]const u8 {
    if (cursor.* >= content.len) return null;

    const start = cursor.*;
    if (std.mem.findScalar(u8, content[start..], '\n')) |newline_offset| {
        const end = start + newline_offset;
        cursor.* = end + 1;
        return content[start..end];
    }

    cursor.* = content.len;
    return content[start..];
}

fn writeMatchLine(
    writer: *std.Io.Writer,
    match: grep_search.Match,
    max_read_file_line_len: usize,
) !void {
    try writer.print("{d} ", .{match.line_number});
    try writeClippedLine(writer, match.line, max_read_file_line_len);
}

fn writeClippedLine(writer: *std.Io.Writer, line: []const u8, max_read_file_line_len: usize) !void {
    const clipped_len = @min(line.len, max_read_file_line_len);
    try writer.writeAll(line[0..clipped_len]);
    if (line.len > max_read_file_line_len) {
        try writer.writeAll("...");
    }
    try writer.writeByte('\n');
}

fn formatFilesWithMatches(
    alloc: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    pattern: []const u8,
    result: grep_search.Result,
    head_limit: usize,
    offset: usize,
    max_list_entries: usize,
) tool_dispatch.DispatchError![]u8 {
    var seen = std.StringHashMap(void).init(arena);
    defer seen.deinit();
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(arena);

    for (result.matches) |match| {
        if (seen.contains(match.absolute_path)) continue;
        try seen.put(match.absolute_path, {});
        const display_path = displayPath(arena, workspace_root, match.absolute_path) catch |err| fallback: {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            break :fallback match.absolute_path;
        };
        try files.append(arena, display_path);
    }

    const effective_limit = @min(head_limit, max_list_entries);
    const start = @min(offset, files.items.len);
    const end = @min(start + effective_limit, files.items.len);
    const emitted = end - start;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    const has_notes = result.truncated_reason != null or result.candidate_incomplete or result.skipped_overlong > 0;
    out.writer.print("<grep pattern=\"{s}\" files=\"{d}\"", .{ pattern, emitted }) catch return error.OutOfMemory;
    if (files.items.len > 0 and (start > 0 or end < files.items.len)) {
        out.writer.print(" total=\"{d}\" offset=\"{d}\"", .{ files.items.len, start }) catch return error.OutOfMemory;
    }
    if (end < files.items.len) {
        out.writer.print(" next_offset=\"{d}\"", .{end}) catch return error.OutOfMemory;
    }
    if (emitted == 0 and !has_notes) {
        out.writer.writeAll(">\n(no matches)\n</grep>") catch return error.OutOfMemory;
        return try out.toOwnedSlice();
    }
    out.writer.writeAll(">\n") catch return error.OutOfMemory;
    for (files.items[start..end]) |path| {
        out.writer.print("{s}\n", .{path}) catch return error.OutOfMemory;
    }
    try writeGrepResultNotes(&out.writer, result);
    out.writer.writeAll("</grep>") catch return error.OutOfMemory;

    return try out.toOwnedSlice();
}

fn writeGrepResultNotes(
    writer: *std.Io.Writer,
    result: grep_search.Result,
) error{OutOfMemory}!void {
    if (result.truncated_reason) |reason| {
        switch (reason) {
            .collection_cap => writer.print("... match collection cap reached at {d} matches before all candidate files were scanned\n", .{grep_search.collection_cap}) catch return error.OutOfMemory,
        }
    }
    try writeCandidateNotes(
        writer,
        result.candidate_incomplete,
        result.candidate_cap,
        result.skipped_overlong,
    );
}

fn writeCandidateNotes(
    writer: *std.Io.Writer,
    candidate_incomplete: bool,
    candidate_cap: usize,
    skipped_overlong: usize,
) error{OutOfMemory}!void {
    if (candidate_incomplete) {
        writer.print("... candidate list may be incomplete; candidate cap {d} reached before all files were discovered\n", .{candidate_cap}) catch return error.OutOfMemory;
    }
    if (skipped_overlong > 0) {
        writer.print("... skipped {d} overlong candidate path{s}\n", .{ skipped_overlong, if (skipped_overlong == 1) "" else "s" }) catch return error.OutOfMemory;
    }
}

fn formatCount(
    alloc: Allocator,
    pattern: []const u8,
    result: grep_search.CountResult,
) tool_dispatch.DispatchError![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    out.writer.print("<grep pattern=\"{s}\" count=\"{d}\" files=\"{d}\"", .{ pattern, result.matching_lines, result.matching_files }) catch return error.OutOfMemory;
    if (result.candidate_incomplete or result.skipped_overlong > 0) {
        out.writer.writeAll(">\n") catch return error.OutOfMemory;
        try writeCandidateNotes(
            &out.writer,
            result.candidate_incomplete,
            result.candidate_cap,
            result.skipped_overlong,
        );
        out.writer.writeAll("</grep>") catch return error.OutOfMemory;
    } else {
        out.writer.writeAll("/>") catch return error.OutOfMemory;
    }
    return try out.toOwnedSlice();
}

fn displayPath(arena: Allocator, workspace_root: []const u8, absolute_path: []const u8) ![]const u8 {
    if (workspace_root.len == 0) return absolute_path;
    return pathing.workspaceRelativePath(arena, workspace_root, absolute_path);
}

/// Reports that grep_files only observes filesystem content.
pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

/// Reports that grep_files has no irreversible side effects.
pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

const grep_files_dispatch_tool = tool_dispatch.Tool{
    .name = "grep_files",
    .description = "Grep files dispatch test fixture.",
    .model_schema = .{
        .name = "grep_files",
        .description = "Grep files dispatch test fixture.",
    },
    .executor_kind = .grep_files,
    .activity_kind = .read,
    .permission_target_kind = .path_optional_existing,
    .decode = decode,
    .call = call,
    .reads_only_fn = readsOnly,
    .irreversible_fn = isIrreversible,
};

fn expectDecodeInput(
    args_json: []const u8,
    pattern: []const u8,
    input_path: []const u8,
    include: ?[]const u8,
    case_insensitive: bool,
    head_limit: usize,
    offset: usize,
) !void {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, args_json);
    switch (decoded) {
        .failure => |body| {
            defer mem_utils.free(alloc, body);
            try std.testing.expect(false);
        },
        .input => |erased| {
            defer erased.deinit(alloc);
            const input = erased.as(Input);
            try std.testing.expectEqualStrings(pattern, input.pattern);
            try std.testing.expectEqualStrings(input_path, input.path);
            if (include) |expected| {
                try std.testing.expect(input.include != null);
                try std.testing.expectEqualStrings(expected, input.include.?);
            } else {
                try std.testing.expect(input.include == null);
            }
            try std.testing.expectEqual(case_insensitive, input.case_insensitive);
            try std.testing.expectEqual(head_limit, input.head_limit);
            try std.testing.expectEqual(offset, input.offset);
        },
    }
}

fn grepArgsJson(
    alloc: Allocator,
    pattern: []const u8,
    maybe_path: ?[]const u8,
    maybe_include: ?[]const u8,
    case_insensitive: ?bool,
    head_limit: ?usize,
    offset: ?usize,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    try out.writer.writeAll("{\"pattern\":");
    try std.json.Stringify.value(pattern, .{}, &out.writer);
    if (maybe_path) |path| {
        try out.writer.writeAll(",\"path\":");
        try std.json.Stringify.value(path, .{}, &out.writer);
    }
    if (maybe_include) |include| {
        try out.writer.writeAll(",\"include\":");
        try std.json.Stringify.value(include, .{}, &out.writer);
    }
    if (case_insensitive) |value| {
        try out.writer.print(",\"case_insensitive\":{}", .{value});
    }
    if (head_limit) |value| {
        try out.writer.print(",\"head_limit\":{d}", .{value});
    }
    if (offset) |value| {
        try out.writer.print(",\"offset\":{d}", .{value});
    }
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

fn dispatchGrepFiles(
    alloc: Allocator,
    workspace_root: []const u8,
    pattern: []const u8,
    maybe_path: ?[]const u8,
    maybe_include: ?[]const u8,
    case_insensitive: ?bool,
    head_limit: ?usize,
    offset: ?usize,
) !tool_dispatch.DispatchResult {
    const args = try grepArgsJson(alloc, pattern, maybe_path, maybe_include, case_insensitive, head_limit, offset);
    defer mem_utils.free(alloc, args);

    return dispatchGrepFilesRaw(alloc, workspace_root, args);
}

fn dispatchGrepFilesRaw(alloc: Allocator, workspace_root: []const u8, args_json: []const u8) !tool_dispatch.DispatchResult {
    const registry = tool_dispatch.Registry{ .tools = &.{grep_files_dispatch_tool} };
    return tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace_root,
    }, registry, .{
        .id = "call_1",
        .name = "grep_files",
        .arguments_json = args_json,
    });
}

fn workspaceRoot(alloc: Allocator, tmp: std.testing.TmpDir) ![]u8 {
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
}

fn matchingLines(alloc: Allocator, count: usize) ![]grep_search.Match {
    const matches = try alloc.alloc(grep_search.Match, count);
    for (matches, 0..) |*match, i| {
        match.* = .{
            .absolute_path = "many.txt",
            .line_number = i + 1,
            .line = "needle",
        };
    }
    return matches;
}

fn grepFilesFailureWithOps(
    alloc: Allocator,
    workspace_root: []const u8,
    path: []const u8,
    include: ?[]const u8,
    ops: CallOps,
) ![]u8 {
    var input = Input{
        .pattern = try mem_utils.dupe(alloc, "needle"),
        .path = try mem_utils.dupe(alloc, path),
        .include = if (include) |value| try mem_utils.dupe(alloc, value) else null,
        .case_insensitive = false,
        .head_limit = output_cap,
        .offset = 0,
    };
    defer input.deinit(alloc);

    const result = try callWithOps(.{ .allocator = alloc, .workspace_root = workspace_root }, .{ .ptr = &input, .deinit_fn = tool_dispatch.noopInputDeinit }, ops);
    switch (result) {
        .rich => return error.TestUnexpectedRichResult,
        .failure => |body| return body,
        .success => |body| {
            defer mem_utils.free(alloc, body);
            return error.ExpectedFailure;
        },
    }
}

fn fakeStat(kind: std.Io.File.Kind) std.Io.File.Stat {
    return .{
        .inode = 0,
        .nlink = 1,
        .size = 0,
        .permissions = .default_file,
        .kind = kind,
        .atime = null,
        .mtime = .{ .nanoseconds = 0 },
        .ctime = .{ .nanoseconds = 0 },
        .block_size = 1,
    };
}

fn failingStatRoot(_: []const u8) anyerror!std.Io.File.Stat {
    return error.InjectedStatFailure;
}

fn accessDeniedStatRoot(_: []const u8) anyerror!std.Io.File.Stat {
    return error.AccessDenied;
}

fn directoryStatRoot(_: []const u8) anyerror!std.Io.File.Stat {
    return fakeStat(.directory);
}

fn fileStatRoot(_: []const u8) anyerror!std.Io.File.Stat {
    return fakeStat(.file);
}

fn namedPipeStatRoot(_: []const u8) anyerror!std.Io.File.Stat {
    return fakeStat(.named_pipe);
}

fn failingCollectDirectory(
    _: Allocator,
    _: []const u8,
    _: []const u8,
    _: []const u8,
    _: bool,
    _: []const []const u8,
    _: ?glob_pattern.Pattern,
    _: ?*workspace_files.DiscoveryMemo,
) anyerror!grep_search.Result {
    return error.InjectedWalkFailure;
}

fn failingCollectFile(
    _: Allocator,
    _: []const u8,
    _: []const u8,
    _: []const u8,
    _: bool,
    _: ?glob_pattern.Pattern,
) anyerror!grep_search.Result {
    return error.InjectedScanFailure;
}

test "grep_files reports code_result only for structured callers" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "a.txt", .data = "needle one\nother\nneedle two\n" });
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const registry = tool_dispatch.Registry{ .tools = &.{grep_files_dispatch_tool} };
    const Case = struct { structured: bool, args: []const u8, expected: ?[]const u8 };
    const cases = [_]Case{
        .{ .structured = false, .args = "{\"pattern\":\"needle\"}", .expected = null },
        .{
            .structured = true,
            .args = "{\"pattern\":\"needle\",\"head_limit\":1}",
            .expected = "{\"matches\":[{\"path\":\"a.txt\",\"line\":1,\"text\":\"needle one\"}],\"truncated\":true}",
        },
        .{
            .structured = true,
            .args = "{\"pattern\":\"needle\",\"mode\":\"files_with_matches\"}",
            .expected = "{\"paths\":[\"a.txt\"],\"truncated\":false}",
        },
        .{
            .structured = true,
            .args = "{\"pattern\":\"needle\",\"mode\":\"count\"}",
            .expected = "{\"count_lines\":2,\"count_files\":1}",
        },
    };
    for (cases) |case| {
        const result = try tool_dispatch.dispatchToolCall(.{
            .allocator = alloc,
            .permission_mode = .auto,
            .workspace_root = workspace,
            .structured_result = case.structured,
        }, registry, .{ .id = "c", .name = "grep_files", .arguments_json = case.args });
        defer result.deinit(alloc);
        const code_result = if (result.tool_result_memory) |memory| memory.code_result else null;
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, code_result.?);
        } else {
            try std.testing.expect(code_result == null);
        }
    }
}

test "grep_files decodes fields with defaults and rejects invalid argument shapes" {
    try tool_dispatch.expectDecodeFailure(decode, "{", "grep_files arguments must be valid JSON");
    try tool_dispatch.expectDecodeFailure(decode, "[]", "grep_files arguments must be an object");
    try tool_dispatch.expectDecodeFailure(decode, "{\"path\":\".\"}", "grep_files requires string field \"pattern\"");
    try tool_dispatch.expectDecodeFailure(decode, "{\"pattern\":1}", "grep_files field \"pattern\" must be a string");

    try expectDecodeInput("{\"pattern\":\"needle\"}", "needle", ".", null, false, output_cap, 0);
    try expectDecodeInput("{\"pattern\":\"needle\",\"path\":\"\"}", "needle", ".", null, false, output_cap, 0);
    try expectDecodeInput(
        "{\"pattern\":\"needle\",\"path\":\"src\",\"include\":\"*.zig\",\"case_insensitive\":true,\"head_limit\":5,\"offset\":2}",
        "needle",
        "src",
        "*.zig",
        true,
        5,
        2,
    );
    try expectDecodeInput("{\"pattern\":\"needle\",\"path\":1,\"include\":1,\"case_insensitive\":\"yes\"}", "needle", ".", null, false, output_cap, 0);

    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, "{\"pattern\":\"needle\",\"context_lines\":99}");
    switch (decoded) {
        .failure => |body| {
            defer alloc.free(body);
            try std.testing.expect(false);
        },
        .input => |erased| {
            defer erased.deinit(alloc);
            try std.testing.expectEqual(context_lines_cap, erased.as(Input).context_lines);
        },
    }
}

test "grep_files reports unresolved roots and overlong include patterns as model-visible failures" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    var missing = try dispatchGrepFiles(alloc, workspace, "needle", "missing.txt", null, null, null, null);
    defer missing.deinit(alloc);
    try std.testing.expectEqual(.failure, missing.status);
    try std.testing.expect(std.mem.startsWith(u8, missing.body, "Unable to resolve grep search root: missing.txt ("));

    const path = try test_env.writeTempFileRealpath(alloc, &tmp, "file.txt", "needle\n");
    defer alloc.free(path);
    const include = try alloc.alloc(u8, glob_pattern.max_pattern_bytes + 1);
    defer alloc.free(include);
    @memset(include, 'a');

    var overlong = try dispatchGrepFiles(alloc, workspace, "needle", path, include, null, null, null);
    defer overlong.deinit(alloc);
    const expected = try std.fmt.allocPrint(alloc, "grep_files field \"include\" must be at most {d} bytes", .{glob_pattern.max_pattern_bytes});
    defer alloc.free(expected);
    try std.testing.expectEqual(.failure, overlong.status);
    try std.testing.expectEqualStrings(expected, overlong.body);
}

test "grep_files reports stat, walk, scan, and non-regular root failures" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try test_env.writeTempFileRealpath(alloc, &tmp, "file.txt", "needle\n");
    defer alloc.free(path);

    const cases = [_]struct { root: []const u8, ops: CallOps, prefix: []const u8, suffix: []const u8 }{
        .{ .root = path, .ops = .{ .stat_root = failingStatRoot }, .prefix = "Unable to stat grep search root: ", .suffix = "(InjectedStatFailure)" },
        .{ .root = ".", .ops = .{ .stat_root = directoryStatRoot, .collect_directory = failingCollectDirectory }, .prefix = "Unable to walk grep search root: ", .suffix = "(InjectedWalkFailure)" },
        .{ .root = path, .ops = .{ .stat_root = fileStatRoot, .collect_file = failingCollectFile }, .prefix = "Unable to scan grep file root: ", .suffix = "(InjectedScanFailure)" },
        .{ .root = path, .ops = .{ .stat_root = namedPipeStatRoot }, .prefix = "Not a regular file or directory: ", .suffix = "" },
    };
    for (cases) |case| {
        const body = try grepFilesFailureWithOps(alloc, workspace, case.root, null, case.ops);
        defer alloc.free(body);
        try std.testing.expect(std.mem.startsWith(u8, body, case.prefix));
        try std.testing.expect(std.mem.endsWith(u8, body, case.suffix));
    }
}

test "grep_files access denial returns structured recovery" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const path = try test_env.writeTempFileRealpath(alloc, &tmp, "file.txt", "needle\n");
    defer alloc.free(path);

    const body = try grepFilesFailureWithOps(alloc, workspace, path, null, .{ .stat_root = accessDeniedStatRoot });
    defer alloc.free(body);

    try std.testing.expect(try tool_result_errors.isToolExecutionFailedOutput(body));
    try std.testing.expect(std.mem.find(u8, body, "<tool_error type=\"tool_execution_failed\" tool=\"grep_files\">") != null);
    try std.testing.expect(std.mem.find(u8, body, path) != null);
    try std.testing.expect(std.mem.find(u8, body, "error: AccessDenied") != null);
    try std.testing.expect(std.mem.find(u8, body, "symlink") != null);
    try std.testing.expect(std.mem.endsWith(u8, body, "</tool_error>"));
}

test "grep_files single-file roots apply include to the basename and skip binary content" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    const cases = [_]struct { file: []const u8, content: []const u8, include: ?[]const u8, body: []const u8 }{
        .{ .file = "single.txt", .content = "one\nneedle here\n", .include = null, .body = "<grep pattern=\"needle\" matches=\"1\">\n<file path=\"single.txt\">\n2 needle here\n</file>\n</grep>" },
        .{ .file = "src/single.zig", .content = "needle\n", .include = "*.zig", .body = "<grep pattern=\"needle\" matches=\"1\">\n<file path=\"src/single.zig\">\n1 needle\n</file>\n</grep>" },
        .{ .file = "src/single.zig", .content = "needle\n", .include = "src/*.zig", .body = "<grep pattern=\"needle\" matches=\"0\">\n(no matches)\n</grep>" },
        .{ .file = "binary.txt", .content = "needle\x00binary\n", .include = null, .body = "<grep pattern=\"needle\" matches=\"0\">\n(no matches)\n</grep>" },
    };
    for (cases) |case| {
        const path = try test_env.writeTempFileRealpath(alloc, &tmp, case.file, case.content);
        defer alloc.free(path);
        var result = try dispatchGrepFiles(alloc, workspace, "needle", path, case.include, null, null, null);
        defer result.deinit(alloc);
        try std.testing.expectEqual(.success, result.status);
        try std.testing.expectEqualStrings(case.body, result.body);
    }
}

test "grep_files single-file size limit includes exact cap and excludes overflow" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const file_byte_cap = 200 * 1024;
    const content = try alloc.alloc(u8, file_byte_cap + 1);
    defer alloc.free(content);
    @memset(content, 'x');
    @memcpy(content[0.."needle\n".len], "needle\n");
    for ([_]usize{ file_byte_cap, file_byte_cap + 1 }) |size| {
        const path = try test_env.writeTempFileRealpath(alloc, &tmp, "large.txt", content[0..size]);
        defer alloc.free(path);
        var result = try dispatchGrepFiles(alloc, workspace, "needle", path, null, null, null, null);
        defer result.deinit(alloc);
        try std.testing.expectEqual(.success, result.status);
        try std.testing.expectEqualStrings(if (size == file_byte_cap)
            "<grep pattern=\"needle\" matches=\"1\">\n<file path=\"large.txt\">\n1 needle\n</file>\n</grep>"
        else
            "<grep pattern=\"needle\" matches=\"0\">\n(no matches)\n</grep>", result.body);
    }
}

test "grep_files walks directories applying include, case-insensitivity, and unique file listing" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const fixtures = [_]struct { name: []const u8, content: []const u8 }{
        .{ .name = "src/a.txt", .content = "needle a\nneedle again\n" },
        .{ .name = "src/nested/b.txt", .content = "needle b\n" },
        .{ .name = "src/main.zig", .content = "needle in zig\n" },
        .{ .name = "src/upper.txt", .content = "NEEDLE upper\n" },
        .{ .name = "src/c.txt", .content = "other\n" },
    };
    for (fixtures) |fixture| {
        const path = try test_env.writeTempFileRealpath(alloc, &tmp, fixture.name, fixture.content);
        alloc.free(path);
    }

    var plain = try dispatchGrepFiles(alloc, workspace, "needle", null, null, null, null, null);
    defer plain.deinit(alloc);
    try std.testing.expectEqual(.success, plain.status);
    try std.testing.expectEqual(@as(usize, 4), fs_test_support.countEmittedResultLines(plain.body));
    try std.testing.expect(std.mem.find(u8, plain.body, "<file path=\"src/a.txt\">\n1 needle a\n2 needle again\n</file>") != null);
    try std.testing.expect(std.mem.find(u8, plain.body, "<file path=\"src/nested/b.txt\">\n1 needle b\n</file>") != null);
    try std.testing.expect(std.mem.find(u8, plain.body, "<file path=\"src/main.zig\">\n1 needle in zig\n</file>") != null);
    try std.testing.expect(std.mem.find(u8, plain.body, "src/c.txt") == null);
    try std.testing.expect(std.mem.find(u8, plain.body, "src/upper.txt") == null);

    var included = try dispatchGrepFiles(alloc, workspace, "needle", null, "*.zig", null, null, null);
    defer included.deinit(alloc);
    try std.testing.expectEqual(.success, included.status);
    try std.testing.expect(std.mem.find(u8, included.body, "<file path=\"src/main.zig\">\n1 needle in zig\n</file>") != null);
    try std.testing.expect(std.mem.find(u8, included.body, "a.txt") == null);

    var insensitive = try dispatchGrepFiles(alloc, workspace, "needle", null, null, true, null, null);
    defer insensitive.deinit(alloc);
    try std.testing.expectEqual(.success, insensitive.status);
    try std.testing.expectEqual(@as(usize, 5), fs_test_support.countEmittedResultLines(insensitive.body));
    try std.testing.expect(std.mem.find(u8, insensitive.body, "<file path=\"src/upper.txt\">\n1 NEEDLE upper\n</file>") != null);

    var files = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"mode\":\"files_with_matches\",\"head_limit\":10}");
    defer files.deinit(alloc);
    try std.testing.expectEqual(.success, files.status);
    const files_header = "<grep pattern=\"needle\" files=\"3\">\n";
    try std.testing.expect(std.mem.startsWith(u8, files.body, files_header));
    try std.testing.expect(std.mem.endsWith(u8, files.body, "\n</grep>"));
    const files_inner = files.body[files_header.len .. files.body.len - "</grep>".len];
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, files_inner, "\n"));
    try std.testing.expect(std.mem.find(u8, files_inner, "src/a.txt\n") != null);
    try std.testing.expect(std.mem.find(u8, files_inner, "src/nested/b.txt\n") != null);
    try std.testing.expect(std.mem.find(u8, files_inner, "src/main.zig\n") != null);
}

test "grep_files renders pagination and context lines across file edges and output modes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    const cases = [_]struct { content: []const u8, options: []const u8, body: []const u8 }{
        .{
            .content = "needle one\nneedle two\nneedle three\n",
            .options = ",\"head_limit\":1,\"offset\":1",
            .body = "<grep pattern=\"needle\" matches=\"1\" total=\"3\" offset=\"1\" next_offset=\"2\">\n" ++
                "<file path=\"ctx.txt\">\n" ++
                "2 needle two\n" ++
                "</file>\n" ++
                "</grep>",
        },
        .{
            .content = "one\ntwo\nneedle here\nfour\nfive\n",
            .options = ",\"context_lines\":1",
            .body = "<grep pattern=\"needle\" matches=\"1\">\n" ++
                "<file path=\"ctx.txt\">\n" ++
                "2 two\n" ++
                "3 needle here\n" ++
                "4 four\n" ++
                "</file>\n" ++
                "</grep>",
        },
        .{
            .content = "before\nneedle\n",
            .options = ",\"context_lines\":1",
            .body = "<grep pattern=\"needle\" matches=\"1\">\n" ++
                "<file path=\"ctx.txt\">\n" ++
                "1 before\n" ++
                "2 needle\n" ++
                "</file>\n" ++
                "</grep>",
        },
        .{
            .content = "before\nneedle",
            .options = ",\"context_lines\":1",
            .body = "<grep pattern=\"needle\" matches=\"1\">\n" ++
                "<file path=\"ctx.txt\">\n" ++
                "1 before\n" ++
                "2 needle\n" ++
                "</file>\n" ++
                "</grep>",
        },
        .{
            .content = "before\nneedle\n\nafter\n",
            .options = ",\"context_lines\":1",
            .body = "<grep pattern=\"needle\" matches=\"1\">\n" ++
                "<file path=\"ctx.txt\">\n" ++
                "1 before\n" ++
                "2 needle\n" ++
                "3 \n" ++
                "</file>\n" ++
                "</grep>",
        },
        .{
            .content = "before one\nneedle one\nafter one\nbefore two\nneedle two\nafter two\n",
            .options = ",\"head_limit\":1,\"offset\":1,\"context_lines\":1",
            .body = "<grep pattern=\"needle\" matches=\"1\" total=\"2\" offset=\"1\">\n" ++
                "<file path=\"ctx.txt\">\n" ++
                "4 before two\n" ++
                "5 needle two\n" ++
                "6 after two\n" ++
                "</file>\n" ++
                "</grep>",
        },
        .{
            .content = "before\nneedle\nafter\n",
            .options = ",\"mode\":\"files_with_matches\",\"context_lines\":1",
            .body = "<grep pattern=\"needle\" files=\"1\">\nctx.txt\n</grep>",
        },
        .{
            .content = "before\nneedle\nafter\n",
            .options = ",\"mode\":\"count\",\"context_lines\":1",
            .body = "<grep pattern=\"needle\" count=\"1\" files=\"1\"/>",
        },
        .{
            .content = "one\nneedle one\nneedle two\nfour\nneedle three\nsix\n",
            .options = ",\"context_lines\":1",
            .body = "<grep pattern=\"needle\" matches=\"3\">\n" ++
                "<file path=\"ctx.txt\">\n" ++
                "1 one\n" ++
                "2 needle one\n" ++
                "3 needle two\n" ++
                "4 four\n" ++
                "5 needle three\n" ++
                "6 six\n" ++
                "</file>\n" ++
                "</grep>",
        },
    };
    for (cases) |case| {
        const path = try test_env.writeTempFileRealpath(alloc, &tmp, "ctx.txt", case.content);
        defer alloc.free(path);
        const args = try std.fmt.allocPrint(alloc, "{{\"pattern\":\"needle\",\"path\":\"ctx.txt\"{s}}}", .{case.options});
        defer alloc.free(args);
        var result = try dispatchGrepFilesRaw(alloc, workspace, args);
        defer result.deinit(alloc);
        try std.testing.expectEqual(.success, result.status);
        try std.testing.expectEqualStrings(case.body, result.body);
    }
}

test "grep_files formatter reports truncation only beyond the active cap" {
    const alloc = std.testing.allocator;
    const cap = tool_dispatch.default_max_list_entries;
    const cases = [_]struct { count: usize, truncated: bool }{
        .{ .count = cap, .truncated = false },
        .{ .count = cap + 1, .truncated = true },
    };
    for (cases) |case| {
        const matches = try matchingLines(alloc, case.count);
        defer alloc.free(matches);
        const body = try formatMatches(alloc, alloc, "", "needle", .{ .matches = matches }, output_cap, 0, 0, cap, 2000);
        defer alloc.free(body);
        try std.testing.expectEqual(cap, fs_test_support.countEmittedResultLines(body));
        // Opening <grep ...>, <file ...>, one line per returned match, and </file>; closing </grep> has no trailing newline.
        try std.testing.expectEqual(3 + cap, std.mem.count(u8, body, "\n"));
        try std.testing.expect(std.mem.endsWith(u8, body, "\n</file>\n</grep>"));
        if (case.truncated) {
            const expected_header = std.fmt.comptimePrint(
                "<grep pattern=\"needle\" matches=\"{d}\" total=\"{d}\" offset=\"0\" next_offset=\"{d}\">\n",
                .{ cap, cap + 1, cap },
            );
            try std.testing.expect(std.mem.startsWith(u8, body, expected_header));
        } else {
            const expected_header = std.fmt.comptimePrint("<grep pattern=\"needle\" matches=\"{d}\">\n", .{cap});
            try std.testing.expect(std.mem.startsWith(u8, body, expected_header));
            try std.testing.expect(std.mem.find(u8, body, "next_offset=") == null);
        }
    }
}

test "grep_files count mode reports exact matching lines beyond collection cap" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    var content: std.Io.Writer.Allocating = .init(alloc);
    defer content.deinit();
    var i: usize = 0;
    while (i < grep_search.collection_cap + 1) : (i += 1) {
        try content.writer.writeAll("needle\n");
    }
    const path = try test_env.writeTempFileRealpath(alloc, &tmp, "many.txt", content.written());
    defer alloc.free(path);

    var result = try dispatchGrepFilesRaw(alloc, workspace, "{\"pattern\":\"needle\",\"mode\":\"count\"}");
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings("<grep pattern=\"needle\" count=\"2001\" files=\"1\"/>", result.body);
}

test "grep_files skips protected regular file and directory roots while matching sibling files" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const sibling_file = try test_env.writeTempFileRealpath(alloc, &tmp, "logs/urgent/app.log", "reirin-marker public\n");
    defer alloc.free(sibling_file);
    const logs_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "logs");
    defer alloc.free(logs_dir);

    const args = try std.fmt.allocPrint(alloc, "{{\"pattern\":\"reirin-marker\",\"path\":\"{s}\",\"include\":\"urgent/**\"}}", .{logs_dir});
    defer alloc.free(args);
    var result = try dispatchGrepFilesRaw(alloc, workspace, args);
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "reirin-marker public") != null);
}
