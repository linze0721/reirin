const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const glob_pattern = @import("../../core/workspace/glob_pattern.zig");
const io_mod = @import("../../core/shared/io.zig");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const pathing = @import("../../core/workspace/pathing.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_result_errors = @import("../../core/tooling/tool_result_errors.zig");
const workspace_files = @import("../../core/workspace/workspace_files.zig");
const test_env = @import("../../core/shared/test_env.zig");
const code_result_schema = @import("../../core/tooling/code_result_schema.zig");

const Allocator = std.mem.Allocator;

const OutputMode = enum {
    matches,
    count,
};

/// Typed input for the built-in glob_files tool.
pub const Input = struct {
    pattern: []u8,
    path: []u8,
    mode: OutputMode = .matches,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        mem_utils.free(alloc, self.pattern);
        mem_utils.free(alloc, self.path);
    }
};

/// Decodes glob_files JSON into an owned Input released by ToolInput.deinit.
pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, args_json, .{}) catch {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "glob_files arguments must be valid JSON") };
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "glob_files arguments must be an object") };
    }

    const pattern_value = parsed.value.object.get("pattern") orelse {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "glob_files requires string field \"pattern\"") };
    };
    if (pattern_value != .string) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "glob_files field \"pattern\" must be a string") };
    }

    const path_value = parsed.value.object.get("path");
    const path_string: ?[]const u8 = if (path_value) |value| switch (value) {
        .string => |path| path,
        else => null,
    } else null;

    const mode_value = parsed.value.object.get("mode");
    const mode: OutputMode = if (mode_value) |value| switch (value) {
        .string => |raw| if (std.mem.eql(u8, raw, "count")) .count else .matches,
        else => .matches,
    } else .matches;

    const owned_pattern = try mem_utils.dupe(ctx.allocator, pattern_value.string);
    errdefer mem_utils.free(ctx.allocator, owned_pattern);
    const effective_path = if (path_string) |path|
        if (path.len == 0) "." else path
    else
        ".";
    const owned_path = try mem_utils.dupe(ctx.allocator, effective_path);
    errdefer mem_utils.free(ctx.allocator, owned_path);

    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{
        .pattern = owned_pattern,
        .path = owned_path,
        .mode = mode,
    };

    return .{ .input = .{ .ptr = input, .deinit_fn = tool_dispatch.deinitInput(Input) } };
}

/// Searches the resolved root and returns an owned tool result body.
pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return callWithWorkspaceOptions(ctx, erased, .{});
}

fn callWithWorkspaceOptions(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput, workspace_options: workspace_files.Options) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);

    var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();

    const requested_root = resolveSearchRoot(arena, ctx.workspace_root, input.path) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (tool_result_errors.isFilesystemAccessDenied(err)) {
            return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(ctx.allocator, "glob_files", input.path, err) };
        }
        return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "Unable to resolve glob search root: {s} ({s})", .{ input.path, @errorName(err) }) };
    };
    const static_base = if (requested_root.is_directory)
        extractStaticGlobBase(input.pattern)
    else
        StaticGlobBase{ .base = "", .pattern = input.pattern };
    const maybe_root = if (requested_root.is_directory)
        resolveStaticBaseRoot(arena, requested_root.absolute, static_base.base) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (tool_result_errors.isFilesystemAccessDenied(err)) {
                return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(ctx.allocator, "glob_files", requested_root.absolute, err) };
            }
            return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "Unable to resolve glob search root: {s} ({s})", .{ input.path, @errorName(err) }) };
        }
    else
        requested_root;
    const root = maybe_root orelse {
        if (input.mode == .count) {
            try reportCountCodeResult(ctx, 0, false);
            return .{ .success = try formatCount(ctx.allocator, input.pattern, 0, false, workspace_files.default_candidate_cap, 0) };
        }
        try reportMatchesCodeResult(ctx, &.{}, false);
        return .{ .success = try formatMatches(ctx.allocator, input.pattern, &.{}, false, false, workspace_files.default_candidate_cap, 0, ctx.max_list_entries) };
    };
    const root_relative = try pathing.workspaceRelativePath(arena, ctx.workspace_root, root.absolute);
    const protected_roots = try pathing.protectedHarnessRoots(arena, ctx.workspace_root);
    var excluded_roots_list: std.ArrayList([]const u8) = .empty;
    defer excluded_roots_list.deinit(arena);
    try excluded_roots_list.appendSlice(arena, protected_roots);
    try excluded_roots_list.appendSlice(arena, workspace_options.excluded_absolute_roots);
    const excluded_roots = excluded_roots_list.items;
    if (pathing.isWithinAnyDir(root.absolute, excluded_roots)) {
        if (input.mode == .count) {
            try reportCountCodeResult(ctx, 0, false);
            return .{ .success = try formatCount(ctx.allocator, input.pattern, 0, false, workspace_files.default_candidate_cap, 0) };
        }
        try reportMatchesCodeResult(ctx, &.{}, false);
        return .{ .success = try formatMatches(ctx.allocator, input.pattern, &.{}, false, false, workspace_files.default_candidate_cap, 0, ctx.max_list_entries) };
    }
    var compiled_pattern = glob_pattern.Pattern.compile(arena, static_base.pattern) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PatternTooLong => return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "glob_files field \"pattern\" must be at most {d} bytes", .{glob_pattern.max_pattern_bytes}) },
    };
    defer compiled_pattern.deinit(arena);

    var matches: std.ArrayList([]u8) = .empty;
    defer matches.deinit(arena);
    var match_count: usize = 0;
    var output_truncated = false;
    var candidate_incomplete = false;
    var candidate_cap: usize = workspace_files.default_candidate_cap;
    var skipped_overlong: usize = 0;
    const is_scoped_search_root = root_relative.len > 0 and !std.mem.eql(u8, root_relative, ".");
    var discovery_options = workspace_options;
    discovery_options.excluded_absolute_roots = excluded_roots;
    discovery_options.include_untracked = is_scoped_search_root;
    discovery_options.force_fallback = discovery_options.force_fallback or is_scoped_search_root;
    discovery_options.include_hidden = discovery_options.include_hidden or shouldIncludeHidden(root_relative, input.pattern);
    discovery_options.sort_paths = true;

    if (root.is_directory) {
        const discovered = discoverWorkspaceFiles(arena, root.absolute, ctx.ignored_list_entries, discovery_options, ctx.workspace_discovery_memo) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (tool_result_errors.isFilesystemAccessDenied(err)) {
                return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(ctx.allocator, "glob_files", root.absolute, err) };
            }
            return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "Unable to discover glob candidates: {s} ({s})", .{ root.absolute, @errorName(err) }) };
        };
        var candidate_files = discovered.files;
        candidate_incomplete = discovered.incomplete;
        candidate_cap = discovered.candidate_cap;
        skipped_overlong = discovered.skipped_overlong;
        if (shouldMergeRootUntracked(root_relative, discovered, discovery_options)) {
            const merged = mergeRootUntrackedCandidates(arena, root.absolute, ctx.ignored_list_entries, excluded_roots, discovered) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                if (tool_result_errors.isFilesystemAccessDenied(err)) {
                    return .{ .failure = try tool_result_errors.filesystemAccessDeniedJson(ctx.allocator, "glob_files", root.absolute, err) };
                }
                return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "Unable to discover glob candidates: {s} ({s})", .{ root.absolute, @errorName(err) }) };
            };
            candidate_files = merged.files;
            candidate_incomplete = candidate_incomplete or merged.incomplete;
            skipped_overlong += merged.skipped_overlong;
        }

        for (candidate_files) |candidate| {
            if (!compiled_pattern.matchesPath(candidate)) continue;

            match_count += 1;
            if (input.mode == .count) continue;

            if (matches.items.len >= ctx.max_list_entries) {
                output_truncated = true;
                break;
            }

            try matches.append(arena, try joinRelativeSearchPath(arena, root_relative, candidate));
        }
    } else {
        const basename = std.fs.path.basename(root_relative);
        if (compiled_pattern.matchesPath(basename)) {
            match_count += 1;
            if (input.mode == .matches) {
                try matches.append(arena, try mem_utils.dupe(arena, root_relative));
            }
        }
    }

    if (input.mode == .count) {
        try reportCountCodeResult(ctx, match_count, candidate_incomplete);
        return .{ .success = try formatCount(ctx.allocator, input.pattern, match_count, candidate_incomplete, candidate_cap, skipped_overlong) };
    }
    try reportMatchesCodeResult(ctx, matches.items, output_truncated or candidate_incomplete);
    return .{ .success = try formatMatches(ctx.allocator, input.pattern, matches.items, output_truncated, candidate_incomplete, candidate_cap, skipped_overlong, ctx.max_list_entries) };
}

const MatchesCodeResult = struct { paths: []const []const u8, truncated: bool };
const CountCodeResult = struct { count: usize, truncated: bool };

pub const code_result_shape = "mode=matches " ++ code_result_schema.describe(MatchesCodeResult, .{}) ++
    " | mode=count " ++ code_result_schema.describe(CountCodeResult, .{});

/// Code-mode result: matched paths; `truncated` covers the list cap and an
/// incomplete candidate discovery.
fn reportMatchesCodeResult(ctx: tool_dispatch.DispatchContext, paths: []const []const u8, truncated: bool) tool_dispatch.DispatchError!void {
    if (!ctx.structured_result) return;
    tool_dispatch.reportToolResultMemory(ctx, .{ .code_result = try std.json.Stringify.valueAlloc(ctx.allocator, MatchesCodeResult{
        .paths = paths,
        .truncated = truncated,
    }, .{}) });
}

fn reportCountCodeResult(ctx: tool_dispatch.DispatchContext, count: usize, truncated: bool) tool_dispatch.DispatchError!void {
    if (!ctx.structured_result) return;
    tool_dispatch.reportToolResultMemory(ctx, .{ .code_result = try std.json.Stringify.valueAlloc(ctx.allocator, CountCodeResult{
        .count = count,
        .truncated = truncated,
    }, .{}) });
}

fn formatCount(
    alloc: Allocator,
    pattern: []const u8,
    match_count: usize,
    candidate_incomplete: bool,
    candidate_cap: usize,
    skipped_overlong: usize,
) tool_dispatch.DispatchError![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    out.writer.print("<glob pattern=\"{s}\" count=\"{d}\"", .{ pattern, match_count }) catch return error.OutOfMemory;
    if (candidate_incomplete or skipped_overlong > 0) {
        out.writer.writeAll(">\n") catch return error.OutOfMemory;
        try writeCandidateNotes(&out.writer, candidate_incomplete, candidate_cap, skipped_overlong);
        out.writer.writeAll("</glob>") catch return error.OutOfMemory;
    } else {
        out.writer.writeAll("/>") catch return error.OutOfMemory;
    }
    return try out.toOwnedSlice();
}

fn formatMatches(
    alloc: Allocator,
    pattern: []const u8,
    matches: []const []const u8,
    output_truncated: bool,
    candidate_incomplete: bool,
    candidate_cap: usize,
    skipped_overlong: usize,
    max_list_entries: usize,
) tool_dispatch.DispatchError![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    out.writer.print("<glob pattern=\"{s}\" matches=\"{d}\"", .{ pattern, matches.len }) catch return error.OutOfMemory;
    if (output_truncated) {
        out.writer.print(" truncated=\"true\" limit=\"{d}\"", .{max_list_entries}) catch return error.OutOfMemory;
    }
    if (matches.len == 0 and !candidate_incomplete and skipped_overlong == 0) {
        out.writer.writeAll(">\n(no matches)\n</glob>") catch return error.OutOfMemory;
        return try out.toOwnedSlice();
    }
    out.writer.writeAll(">\n") catch return error.OutOfMemory;
    for (matches) |match| {
        out.writer.print("{s}\n", .{match}) catch return error.OutOfMemory;
    }
    try writeCandidateNotes(&out.writer, candidate_incomplete, candidate_cap, skipped_overlong);
    out.writer.writeAll("</glob>") catch return error.OutOfMemory;

    return try out.toOwnedSlice();
}

fn writeCandidateNotes(writer: anytype, candidate_incomplete: bool, candidate_cap: usize, skipped_overlong: usize) tool_dispatch.DispatchError!void {
    if (candidate_incomplete) {
        writer.print("... candidate list may be incomplete; candidate cap {d} reached before all files were discovered\n", .{candidate_cap}) catch return error.OutOfMemory;
    }
    if (skipped_overlong > 0) {
        writer.print("... skipped {d} overlong candidate path{s}\n", .{ skipped_overlong, if (skipped_overlong == 1) "" else "s" }) catch return error.OutOfMemory;
    }
}

const SearchRoot = struct {
    absolute: []const u8,
    is_directory: bool,
};

fn resolveSearchRoot(arena: Allocator, workspace_root: []const u8, requested: []const u8) !SearchRoot {
    const absolute = try pathing.resolveWorkspaceOrExternalPath(arena, workspace_root, requested);
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), absolute, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => return .{ .absolute = absolute, .is_directory = false },
        else => return err,
    };
    dir.close(io_mod.getIo());
    return .{ .absolute = absolute, .is_directory = true };
}

fn resolveStaticBaseRoot(arena: Allocator, requested_root: []const u8, static_base: []const u8) !?SearchRoot {
    if (static_base.len == 0 or std.mem.eql(u8, static_base, ".")) {
        return .{ .absolute = requested_root, .is_directory = true };
    }
    const absolute = pathing.resolveWorkspacePath(arena, requested_root, static_base, .existing) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), absolute, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => return null,
        else => return err,
    };
    dir.close(io_mod.getIo());
    return .{ .absolute = absolute, .is_directory = true };
}

const StaticGlobBase = struct {
    base: []const u8,
    pattern: []const u8,
};

fn extractStaticGlobBase(pattern: []const u8) StaticGlobBase {
    const first_glob = firstGlobChar(pattern) orelse {
        const dirname = std.fs.path.dirname(pattern) orelse return .{ .base = "", .pattern = pattern };
        return .{ .base = dirname, .pattern = std.fs.path.basename(pattern) };
    };
    const static_prefix = pattern[0..first_glob];
    const last_sep = lastPathSeparator(static_prefix) orelse return .{ .base = "", .pattern = pattern };
    if (last_sep == 0 and isPathSeparator(static_prefix[0])) {
        return .{ .base = static_prefix[0..1], .pattern = pattern[1..] };
    }
    return .{ .base = static_prefix[0..last_sep], .pattern = pattern[last_sep + 1 ..] };
}

fn firstGlobChar(pattern: []const u8) ?usize {
    for (pattern, 0..) |ch, index| {
        switch (ch) {
            '*', '?', '[', '{' => return index,
            else => {},
        }
    }
    return null;
}

fn lastPathSeparator(path: []const u8) ?usize {
    var index = path.len;
    while (index > 0) {
        index -= 1;
        if (isPathSeparator(path[index])) return index;
    }
    return null;
}

fn isPathSeparator(ch: u8) bool {
    return ch == '/' or ch == '\\';
}

fn joinRelativeSearchPath(arena: Allocator, root_relative: []const u8, child_relative: []const u8) ![]u8 {
    if (std.mem.eql(u8, root_relative, ".") or root_relative.len == 0) {
        return mem_utils.dupe(arena, child_relative);
    }
    return std.fs.path.join(arena, &.{ root_relative, child_relative });
}

fn shouldIncludeHidden(root_relative: []const u8, pattern: []const u8) bool {
    return workspace_files.pathContainsHiddenDirectoryComponent(root_relative) or workspace_files.pathContainsHiddenDirectoryComponent(pattern);
}

const MergedRootCandidates = struct {
    files: []const []const u8,
    incomplete: bool = false,
    skipped_overlong: usize = 0,
};

fn discoverWorkspaceFiles(
    arena: Allocator,
    absolute_root: []const u8,
    ignored: []const []const u8,
    options: workspace_files.Options,
    discovery_memo: ?*workspace_files.DiscoveryMemo,
) !workspace_files.Result {
    var discover_options = options;
    discover_options.ignored_names = ignored;
    if (discovery_memo) |memo| return memo.discover(absolute_root, discover_options);
    return workspace_files.discover(arena, absolute_root, discover_options);
}

fn shouldMergeRootUntracked(root_relative: []const u8, result: workspace_files.Result, options: workspace_files.Options) bool {
    return result.source == .git and !options.include_untracked and !options.force_fallback and (root_relative.len == 0 or std.mem.eql(u8, root_relative, "."));
}

fn mergeRootUntrackedCandidates(
    arena: Allocator,
    absolute_root: []const u8,
    ignored: []const []const u8,
    excluded_roots: []const []const u8,
    discovered: workspace_files.Result,
) !MergedRootCandidates {
    var files: std.ArrayList([]const u8) = .empty;
    errdefer files.deinit(arena);
    try files.appendSlice(arena, discovered.files);

    var seen = std.StringHashMap(void).init(arena);
    defer seen.deinit();
    for (discovered.files) |path| {
        try seen.put(path, {});
    }

    var dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), absolute_root, .{ .iterate = true });
    defer dir.close(io_mod.getIo());

    var incomplete = false;
    var skipped_overlong: usize = 0;
    var iter = dir.iterate();
    while (try iter.next(io_mod.getIo())) |entry| {
        switch (entry.kind) {
            .file, .sym_link => {},
            else => continue,
        }
        if (workspace_files.isIgnoredName(ignored, entry.name)) continue;
        if (try workspace_files.isExcludedAbsolutePath(arena, absolute_root, entry.name, excluded_roots) or
            (entry.kind == .sym_link and try workspace_files.isExcludedSymlinkTarget(arena, absolute_root, entry.name, excluded_roots)))
        {
            continue;
        }
        if (seen.contains(entry.name)) continue;
        if (entry.name.len > workspace_files.max_relative_path_bytes) {
            skipped_overlong += 1;
            continue;
        }
        if (files.items.len >= discovered.candidate_cap) {
            incomplete = true;
            break;
        }
        const owned = try mem_utils.dupe(arena, entry.name);
        try seen.put(owned, {});
        try files.append(arena, owned);
    }

    workspace_files.sortPathList(files.items);
    return .{
        .files = try files.toOwnedSlice(arena),
        .incomplete = incomplete,
        .skipped_overlong = skipped_overlong,
    };
}

/// Reports that glob_files only observes filesystem names and metadata.
pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

/// Reports that glob_files has no irreversible side effects.
pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

const glob_files_dispatch_tool = tool_dispatch.Tool{
    .name = "glob_files",
    .description = "Glob files dispatch test fixture.",
    .model_schema = .{
        .name = "glob_files",
        .description = "Glob files dispatch test fixture.",
    },
    .executor_kind = .glob_files,
    .activity_kind = .list,
    .permission_target_kind = .path_optional_existing,
    .decode = decode,
    .call = call,
    .reads_only_fn = readsOnly,
    .irreversible_fn = isIrreversible,
};

fn expectDecodeInput(args_json: []const u8, pattern: []const u8, input_path: []const u8) !void {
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
        },
    }
}

fn globArgsJson(alloc: Allocator, pattern: []const u8, maybe_path: ?[]const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    try out.writer.writeAll("{\"pattern\":");
    try std.json.Stringify.value(pattern, .{}, &out.writer);
    if (maybe_path) |path| {
        try out.writer.writeAll(",\"path\":");
        try std.json.Stringify.value(path, .{}, &out.writer);
    }
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

fn dispatchGlobFiles(alloc: Allocator, workspace_root: []const u8, pattern: []const u8, maybe_path: ?[]const u8) !tool_dispatch.DispatchResult {
    const args = try globArgsJson(alloc, pattern, maybe_path);
    defer mem_utils.free(alloc, args);

    return dispatchGlobFilesRaw(alloc, workspace_root, args);
}

fn dispatchGlobFilesRaw(alloc: Allocator, workspace_root: []const u8, args_json: []const u8) !tool_dispatch.DispatchResult {
    const registry = tool_dispatch.Registry{ .tools = &.{glob_files_dispatch_tool} };
    return tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .permission_mode = .auto,
        .workspace_root = workspace_root,
    }, registry, .{
        .id = "call_1",
        .name = "glob_files",
        .arguments_json = args_json,
    });
}

fn createNumberedFiles(tmp: *std.testing.TmpDir, count: usize) !void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "many/file-{d:0>4}.txt", .{i});
        if (std.fs.path.dirname(name)) |parent| {
            try tmp.dir.createDirPath(io_mod.getIo(), parent);
        }
        {
            var file = try tmp.dir.createFile(std.testing.io, name, .{});
            defer file.close(io_mod.getIo());
            try file.writeStreamingAll(io_mod.getIo(), "x\n");
        }
    }
}

test "glob_files decodes pattern and path and reports invalid argument shapes as failures" {
    try tool_dispatch.expectDecodeFailure(decode, "{", "glob_files arguments must be valid JSON");
    try tool_dispatch.expectDecodeFailure(decode, "[]", "glob_files arguments must be an object");
    try tool_dispatch.expectDecodeFailure(decode, "{\"path\":\".\"}", "glob_files requires string field \"pattern\"");
    try tool_dispatch.expectDecodeFailure(decode, "{\"pattern\":1}", "glob_files field \"pattern\" must be a string");
    try expectDecodeInput("{\"pattern\":\"*.zig\"}", "*.zig", ".");
    try expectDecodeInput("{\"pattern\":\"*.zig\",\"path\":\"\"}", "*.zig", ".");
    try expectDecodeInput("{\"pattern\":\"*.zig\",\"path\":\"src\"}", "*.zig", "src");
    try expectDecodeInput("{\"pattern\":\"*.zig\",\"path\":1}", "*.zig", ".");
}

test "glob_files reports overlong patterns during matching" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const pattern = try alloc.alloc(u8, glob_pattern.max_pattern_bytes + 1);
    defer alloc.free(pattern);
    @memset(pattern, '*');

    var input = Input{
        .pattern = try alloc.dupe(u8, pattern),
        .path = try alloc.dupe(u8, "."),
    };
    defer input.deinit(alloc);

    const result = try call(.{ .allocator = alloc, .workspace_root = workspace }, .{ .ptr = &input, .deinit_fn = tool_dispatch.noopInputDeinit });
    defer result.deinit(alloc);
    const expected = try std.fmt.allocPrint(alloc, "glob_files field \"pattern\" must be at most {d} bytes", .{glob_pattern.max_pattern_bytes});
    defer alloc.free(expected);
    switch (result) {
        .rich => return error.TestUnexpectedRichResult,
        .failure => |body| try std.testing.expectEqualStrings(expected, body),
        .success => try std.testing.expect(false),
    }
}

test "glob_files search roots follow explicit file and ignored directory behavior" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const single = try test_env.writeTempFileRealpath(alloc, &tmp, "single.txt", "one\n");
    defer alloc.free(single);
    const ignored_file = try test_env.writeTempFileRealpath(alloc, &tmp, "node_modules/pkg/file.zig", "ignored\n");
    defer alloc.free(ignored_file);

    const cases = [_]struct {
        pattern: []const u8,
        path: []const u8,
        status: tool_dispatch.DispatchResult.Status,
        body: []const u8,
    }{
        .{ .pattern = "*.txt", .path = single, .status = .success, .body = "<glob pattern=\"*.txt\" matches=\"1\">\nsingle.txt\n</glob>" },
        .{ .pattern = "dir/*.txt", .path = single, .status = .success, .body = "<glob pattern=\"dir/*.txt\" matches=\"0\">\n(no matches)\n</glob>" },
        .{ .pattern = "*.zig", .path = ignored_file, .status = .success, .body = "<glob pattern=\"*.zig\" matches=\"1\">\nnode_modules/pkg/file.zig\n</glob>" },
        .{ .pattern = "**/*.zig", .path = "node_modules", .status = .success, .body = "<glob pattern=\"**/*.zig\" matches=\"1\">\nnode_modules/pkg/file.zig\n</glob>" },
        .{ .pattern = "*.zig", .path = "missing", .status = .failure, .body = "Unable to resolve glob search root: missing (FileNotFound)" },
    };
    for (cases) |case| {
        var result = try dispatchGlobFiles(alloc, workspace, case.pattern, case.path);
        defer result.deinit(alloc);
        try std.testing.expectEqual(case.status, result.status);
        try std.testing.expectEqualStrings(case.body, result.body);
    }
}

test "glob_files permission denied directory returns structured recovery" {
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX directory permissions are unavailable");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const blocked = try std.fs.path.join(alloc, &.{ workspace, "blocked" });
    defer alloc.free(blocked);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), blocked);

    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), blocked, std.Io.File.Permissions.fromMode(0), .{});
    defer std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), blocked, std.Io.File.Permissions.fromMode(0o700), .{}) catch {};

    var result = try dispatchGlobFiles(alloc, workspace, "**/*.zig", blocked);
    defer result.deinit(alloc);
    if (result.status == .success) return test_tier.skip(.platform_unsupported, "effective privileges bypass directory permissions");

    try std.testing.expect(try tool_result_errors.isToolExecutionFailedOutput(result.body));
    try std.testing.expect(std.mem.find(u8, result.body, "<tool_error type=\"tool_execution_failed\" tool=\"glob_files\">") != null);
    try std.testing.expect(std.mem.find(u8, result.body, blocked) != null);
    try std.testing.expect(std.mem.find(u8, result.body, "error: AccessDenied") != null);
    try std.testing.expect(std.mem.endsWith(u8, result.body, "</tool_error>"));
}

test "glob_files truncates listings at the entry cap and counts every match" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    try createNumberedFiles(&tmp, tool_dispatch.default_max_list_entries + 1);

    const listing = try dispatchGlobFiles(alloc, workspace, "**/*.txt", null);
    defer listing.deinit(alloc);
    try std.testing.expectEqual(.success, listing.status);
    const expected_header = try std.fmt.allocPrint(
        alloc,
        "<glob pattern=\"**/*.txt\" matches=\"{d}\" truncated=\"true\" limit=\"{d}\">\n",
        .{ tool_dispatch.default_max_list_entries, tool_dispatch.default_max_list_entries },
    );
    defer alloc.free(expected_header);
    try std.testing.expect(std.mem.startsWith(u8, listing.body, expected_header));
    try std.testing.expect(std.mem.endsWith(u8, listing.body, "\n</glob>"));
    const inner = listing.body[expected_header.len .. listing.body.len - "</glob>".len];
    try std.testing.expectEqual(tool_dispatch.default_max_list_entries, std.mem.count(u8, inner, "\n"));

    const counted = try dispatchGlobFilesRaw(alloc, workspace, "{\"pattern\":\"**/*.txt\",\"mode\":\"count\"}");
    defer counted.deinit(alloc);
    const expected_count = try std.fmt.allocPrint(alloc, "<glob pattern=\"**/*.txt\" count=\"{d}\"/>", .{tool_dispatch.default_max_list_entries + 1});
    defer alloc.free(expected_count);
    try std.testing.expectEqual(.success, counted.status);
    try std.testing.expectEqualStrings(expected_count, counted.body);
}

test "glob_files reports code_result only for structured callers" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "a.txt", .data = "a" });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "b.txt", .data = "b" });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "c.md", .data = "c" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const registry = tool_dispatch.Registry{ .tools = &.{glob_files_dispatch_tool} };
    const Case = struct { structured: bool, args: []const u8, expected: ?[]const u8 };
    const cases = [_]Case{
        .{ .structured = false, .args = "{\"pattern\":\"*.txt\"}", .expected = null },
        .{ .structured = true, .args = "{\"pattern\":\"*.txt\"}", .expected = "{\"paths\":[\"a.txt\",\"b.txt\"],\"truncated\":false}" },
        .{ .structured = true, .args = "{\"pattern\":\"*.txt\",\"mode\":\"count\"}", .expected = "{\"count\":2,\"truncated\":false}" },
    };
    for (cases) |case| {
        const result = try tool_dispatch.dispatchToolCall(.{
            .allocator = alloc,
            .permission_mode = .auto,
            .workspace_root = workspace,
            .structured_result = case.structured,
        }, registry, .{ .id = "c", .name = "glob_files", .arguments_json = case.args });
        defer result.deinit(alloc);
        const code_result = if (result.tool_result_memory) |memory| memory.code_result else null;
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, code_result.?);
        } else {
            try std.testing.expect(code_result == null);
        }
    }
}

test "glob_files and grep_files shared discovery preserves standalone results" {
    try test_tier.requireSlow();
    const grep_files = @import("grep_files.zig");
    const core_types = @import("../../core/shared/types.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const fixtures = .{
        .{ "root.txt", "before root\nneedle root\nafter root\nNEEDLE upper\n" },
        .{ "src/a.txt", "before a\nneedle a\nafter a\nbefore again\nNeedle again\nafter again\n" },
        .{ "src/b.zig", "needle zig\n" },
        .{ "other/b.txt", "needle other\n" },
        .{ ".hidden/secret.txt", "needle hidden\n" },
        .{ "ignored/skip.txt", "needle ignored\n" },
        .{ "untracked.txt", "needle untracked\n" },
        .{ "src/untracked.txt", "needle nested untracked\n" },
    };
    inline for (fixtures) |fixture| {
        if (std.fs.path.dirname(fixture[0])) |parent| try tmp.dir.createDirPath(io_mod.getIo(), parent);
        try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = fixture[0], .data = fixture[1] });
    }
    try test_env.runGitForTest(alloc, workspace, &.{"init"});
    try test_env.runGitForTest(alloc, workspace, &.{ "add", "root.txt", "src/a.txt", "src/b.zig", "other/b.txt", ".hidden/secret.txt", "ignored/skip.txt" });

    const Case = struct {
        tool: enum { glob, grep },
        args: []const u8,
        options: workspace_files.Options = .{},
        ignored: []const []const u8 = &.{ ".git", "ignored" },
        max_list_entries: usize = 2,

        fn run(self: @This(), ctx: tool_dispatch.DispatchContext) !tool_dispatch.ToolResult {
            const decoded = if (self.tool == .glob) try decode(ctx, self.args) else try grep_files.decode(ctx, self.args);
            const input = switch (decoded) {
                .input => |input| input,
                .failure => |body| {
                    defer ctx.allocator.free(body);
                    return error.TestUnexpectedDecodeFailure;
                },
            };
            defer input.deinit(ctx.allocator);
            return if (self.tool == .glob)
                callWithWorkspaceOptions(ctx, input, self.options)
            else
                grep_files.call(ctx, input);
        }
    };
    const cases = [_]Case{
        .{ .tool = .grep, .args = "{\"pattern\":\"needle\"}" },
        .{ .tool = .glob, .args = "{\"pattern\":\"**/*.txt\"}" },
        .{ .tool = .grep, .args = "{\"pattern\":\"needle\",\"case_insensitive\":true,\"include\":\"*.txt\",\"head_limit\":2,\"offset\":1,\"context_lines\":1}" },
        .{ .tool = .glob, .args = "{\"pattern\":\"**/*.txt\",\"path\":\"src\"}" },
        .{ .tool = .grep, .args = "{\"pattern\":\"needle\",\"case_insensitive\":true,\"include\":\"*.txt\",\"mode\":\"count\",\"offset\":1,\"context_lines\":1}" },
        .{ .tool = .glob, .args = "{\"pattern\":\"src/**/*.txt\"}" },
        .{ .tool = .grep, .args = "{\"pattern\":\"needle\",\"case_insensitive\":true,\"include\":\"*.txt\",\"mode\":\"files_with_matches\",\"head_limit\":1,\"offset\":1,\"context_lines\":1}" },
        .{ .tool = .glob, .args = "{\"pattern\":\"**/*.txt\",\"mode\":\"count\"}" },
        .{ .tool = .grep, .args = "{\"pattern\":\"needle\",\"path\":\"src\",\"include\":\"*.zig\"}" },
        .{ .tool = .glob, .args = "{\"pattern\":\"**/*.txt\"}", .options = .{ .force_fallback = true, .candidate_cap = 2 } },
        .{ .tool = .grep, .args = "{\"pattern\":\"needle\",\"path\":\"src\",\"case_insensitive\":true,\"include\":\"*.txt\",\"mode\":\"count\"}" },
        .{ .tool = .glob, .args = "{\"pattern\":\".hidden/*.txt\"}" },
        .{ .tool = .glob, .args = "{\"pattern\":\"**/*.txt\"}", .options = .{ .force_fallback = true, .include_hidden = true } },
        .{ .tool = .grep, .args = "{\"pattern\":\"needle\",\"path\":\"other\",\"include\":\"*.txt\"}" },
        .{ .tool = .glob, .args = "{\"pattern\":\"**/*.txt\"}", .options = .{ .force_fallback = true, .include_hidden = true }, .ignored = &.{".git"} },
        .{ .tool = .glob, .args = "{\"pattern\":\"untracked*.txt\"}" },
        .{ .tool = .grep, .args = "{\"pattern\":\"needle\",\"path\":\"src/a.txt\",\"case_insensitive\":true,\"head_limit\":1,\"offset\":1,\"context_lines\":1}" },
        .{ .tool = .glob, .args = "{\"pattern\":\"*.txt\",\"path\":\"src/a.txt\",\"mode\":\"count\"}" },
    };

    var memo = workspace_files.DiscoveryMemo.init(alloc);
    defer memo.deinit();
    for ([_]bool{ false, true }) |structured| {
        for (0..2) |_| {
            for (cases) |case| {
                var standalone_memory: ?core_types.ToolResultMemory = null;
                defer if (standalone_memory) |memory| {
                    if (memory.code_result) |json| alloc.free(json);
                };
                var shared_memory: ?core_types.ToolResultMemory = null;
                defer if (shared_memory) |memory| {
                    if (memory.code_result) |json| alloc.free(json);
                };
                var ctx = tool_dispatch.DispatchContext{
                    .allocator = alloc,
                    .permission_mode = .auto,
                    .workspace_root = workspace,
                    .ignored_list_entries = case.ignored,
                    .max_list_entries = case.max_list_entries,
                    .structured_result = structured,
                    .tool_result_memory_sink = &standalone_memory,
                };
                const standalone = try case.run(ctx);
                defer standalone.deinit(alloc);
                ctx.workspace_discovery_memo = &memo;
                ctx.tool_result_memory_sink = &shared_memory;
                const shared = try case.run(ctx);
                defer shared.deinit(alloc);

                try std.testing.expectEqual(std.meta.activeTag(standalone), std.meta.activeTag(shared));
                try std.testing.expectEqual(.success, std.meta.activeTag(standalone));
                try std.testing.expectEqualStrings(standalone.success, shared.success);
                if (structured) {
                    try std.testing.expect(standalone_memory != null and shared_memory != null);
                    try std.testing.expect(standalone_memory.?.code_result != null and shared_memory.?.code_result != null);
                    try std.testing.expectEqualStrings(standalone_memory.?.code_result.?, shared_memory.?.code_result.?);
                } else {
                    try std.testing.expect(standalone_memory == null and shared_memory == null);
                }
            }
        }
    }
}

test "glob_files narrows path and static pattern base before candidate cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const fixtures = [_][]const u8{ "aaa/outside.zig", "src/core/workspace/target.zig", "src/tools/target.zig" };
    for (fixtures) |name| {
        const path = try test_env.writeTempFileRealpath(alloc, &tmp, name, "target\n");
        alloc.free(path);
    }
    const cases = [_]struct { pattern: []const u8, path: []const u8, expected: []const u8 }{
        .{ .pattern = "target.zig", .path = "src/core/workspace", .expected = "<glob pattern=\"target.zig\" matches=\"1\">\nsrc/core/workspace/target.zig\n</glob>" },
        .{ .pattern = "src/tools/**/*.zig", .path = ".", .expected = "<glob pattern=\"src/tools/**/*.zig\" matches=\"1\">\nsrc/tools/target.zig\n</glob>" },
    };
    for (cases) |case| {
        var input = Input{
            .pattern = try alloc.dupe(u8, case.pattern),
            .path = try alloc.dupe(u8, case.path),
        };
        defer input.deinit(alloc);
        const erased = tool_dispatch.ToolInput{ .ptr = &input, .deinit_fn = tool_dispatch.noopInputDeinit };
        const result = try callWithWorkspaceOptions(.{
            .allocator = alloc,
            .permission_mode = .auto,
            .workspace_root = workspace,
            .max_list_entries = 10,
        }, erased, .{ .candidate_cap = 1, .force_fallback = true });
        defer result.deinit(alloc);
        switch (result) {
            .rich => return error.TestUnexpectedRichResult,
            .success => |body| try std.testing.expectEqualStrings(case.expected, body),
            .failure => try std.testing.expect(false),
        }
    }
}

test "glob_files root git discovery includes untracked files" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    try test_env.runGitForTest(alloc, workspace, &.{"init"});
    const tracked = try test_env.writeTempFileRealpath(alloc, &tmp, "tracked.txt", "tracked\n");
    defer alloc.free(tracked);
    try test_env.runGitForTest(alloc, workspace, &.{ "add", "tracked.txt" });
    const untracked = try test_env.writeTempFileRealpath(alloc, &tmp, "untracked-target.txt", "untracked\n");
    defer alloc.free(untracked);

    var result = try dispatchGlobFiles(alloc, workspace, "untracked-*.txt", ".");
    defer result.deinit(alloc);

    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings("<glob pattern=\"untracked-*.txt\" matches=\"1\">\nuntracked-target.txt\n</glob>", result.body);
}

test "glob_files static base extraction handles literal and wildcard patterns" {
    var base = extractStaticGlobBase("src/core/**/*.zig");
    try std.testing.expectEqualStrings("src/core", base.base);
    try std.testing.expectEqualStrings("**/*.zig", base.pattern);

    base = extractStaticGlobBase("src/main.zig");
    try std.testing.expectEqualStrings("src", base.base);
    try std.testing.expectEqualStrings("main.zig", base.pattern);

    base = extractStaticGlobBase("*.zig");
    try std.testing.expectEqualStrings("", base.base);
    try std.testing.expectEqualStrings("*.zig", base.pattern);
}

test "glob_files accepts explicit external roots and rejects pattern escapes from the search root" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const outside = try test_env.writeTempFileRealpath(alloc, &tmp, "external/outside.txt", "outside\n");
    defer alloc.free(outside);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    const allowed = try dispatchGlobFiles(alloc, workspace, "*.txt", external);
    defer allowed.deinit(alloc);
    const expected = try std.fmt.allocPrint(alloc, "<glob pattern=\"*.txt\" matches=\"1\">\n{s}\n</glob>", .{outside});
    defer alloc.free(expected);
    try std.testing.expectEqual(.success, allowed.status);
    try std.testing.expectEqualStrings(expected, allowed.body);

    const absolute_pattern = try std.fs.path.join(alloc, &.{ external, "*.txt" });
    defer alloc.free(absolute_pattern);
    const patterns = [_][]const u8{
        "../external/*.txt",
        absolute_pattern,
    };
    for (patterns) |pattern| {
        var result = try dispatchGlobFiles(alloc, workspace, pattern, ".");
        defer result.deinit(alloc);

        try std.testing.expectEqual(.failure, result.status);
        try std.testing.expect(std.mem.find(u8, result.body, "PathOutsideWorkspace") != null);
    }
}

test "glob_files static base rejects symlink escape from approved root" {
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "symlink fixture requires POSIX permissions");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const outside = try test_env.writeTempFileRealpath(alloc, &tmp, "external/outside.txt", "outside\n");
    defer alloc.free(outside);
    try tmp.dir.symLink(io_mod.getIo(), "../external", "workspace/linked", .{ .is_directory = true });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var result = try dispatchGlobFiles(alloc, workspace, "linked/*.txt", ".");
    defer result.deinit(alloc);
    try std.testing.expectEqual(.failure, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "PathOutsideWorkspace") != null);
    try std.testing.expect(std.mem.find(u8, result.body, "outside.txt") == null);
}

test "glob_files wildcard traversal prunes excluded protected subtrees while keeping siblings" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const canary_reirin = try test_env.writeTempFileRealpath(alloc, &tmp, "fake_home/.reirin/canary_profile.txt", "REIRIN_HARNESS_CANARY_MARKER\n");
    defer alloc.free(canary_reirin);
    const sibling_reirin = try test_env.writeTempFileRealpath(alloc, &tmp, "fake_home/.reirin-notes/public.txt", "ok\n");
    defer alloc.free(sibling_reirin);
    const canary_agent = try test_env.writeTempFileRealpath(alloc, &tmp, "fake_logs/agent/stderr.log", "secret\n");
    defer alloc.free(canary_agent);
    const sibling_logs = try test_env.writeTempFileRealpath(alloc, &tmp, "fake_logs/urgent/app.log", "ok\n");
    defer alloc.free(sibling_logs);

    const fake_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "fake_home");
    defer alloc.free(fake_home);
    const fake_logs = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "fake_logs");
    defer alloc.free(fake_logs);
    const protected_reirin = try std.fs.path.join(alloc, &.{ fake_home, ".reirin" });
    defer alloc.free(protected_reirin);
    const protected_agent = try std.fs.path.join(alloc, &.{ fake_logs, "agent" });
    defer alloc.free(protected_agent);
    const excluded_roots = [_][]const u8{ protected_reirin, protected_agent };

    // Bypass 1: wildcard over parent directory matching .reir*/**/* skips .reirin but keeps sibling .reirin-notes.
    {
        var input = Input{
            .pattern = try alloc.dupe(u8, ".reir*/**/*"),
            .path = try alloc.dupe(u8, fake_home),
        };
        defer input.deinit(alloc);
        const erased = tool_dispatch.ToolInput{ .ptr = &input, .deinit_fn = tool_dispatch.noopInputDeinit };
        const result = try callWithWorkspaceOptions(.{
            .allocator = alloc,
            .permission_mode = .auto,
            .workspace_root = workspace,
            .max_list_entries = 10,
        }, erased, .{ .excluded_absolute_roots = &excluded_roots });
        defer result.deinit(alloc);
        switch (result) {
            .success => |body| {
                try std.testing.expect(std.mem.find(u8, body, "canary_profile.txt") == null);
                try std.testing.expect(std.mem.find(u8, body, "public.txt") != null);
            },
            else => try std.testing.expect(false),
        }
    }

    // Bypass 2: wildcard over /logs matching *gent/**/* skips agent/ but keeps urgent/.
    {
        var input = Input{
            .pattern = try alloc.dupe(u8, "*gent/**/*"),
            .path = try alloc.dupe(u8, fake_logs),
        };
        defer input.deinit(alloc);
        const erased = tool_dispatch.ToolInput{ .ptr = &input, .deinit_fn = tool_dispatch.noopInputDeinit };
        const result = try callWithWorkspaceOptions(.{
            .allocator = alloc,
            .permission_mode = .auto,
            .workspace_root = workspace,
            .max_list_entries = 10,
        }, erased, .{ .excluded_absolute_roots = &excluded_roots });
        defer result.deinit(alloc);
        switch (result) {
            .success => |body| {
                try std.testing.expect(std.mem.find(u8, body, "stderr.log") == null);
                try std.testing.expect(std.mem.find(u8, body, "app.log") != null);
            },
            else => try std.testing.expect(false),
        }
    }
}
