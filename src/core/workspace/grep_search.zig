const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../shared/mem_utils.zig");
const builtin = @import("builtin");
const telemetry = @import("../telemetry/telemetry.zig");
const glob_pattern = @import("glob_pattern.zig");
const ignored_dirs = @import("ignored_dirs.zig");
const io_mod = @import("../shared/io.zig");
const pathing = @import("pathing.zig");
const text_utils = @import("../shared/text_utils.zig");
const workspace_files = @import("workspace_files.zig");
const test_env = @import("../shared/test_env.zig");

const Allocator = std.mem.Allocator;

/// Maximum number of matches rendered to model-visible output.
pub const output_cap: usize = 200;

/// Maximum number of matching lines collected before grep stops scanning.
pub const collection_cap: usize = 2000;

const file_byte_cap: usize = 50 * 1024 * 4;
const git_grep_stdout_limit: usize = 8 * 1024 * 1024;

/// Filesystem match collected by grep search.
pub const Match = struct {
    absolute_path: []const u8,
    line_number: usize,
    line: []const u8,
};

/// Reason a grep collection stopped before exhausting the search root.
const TruncatedReason = enum {
    collection_cap,
};

/// Owned-in-arena result of a grep search collection pass.
pub const Result = struct {
    matches: []const Match,
    truncated_reason: ?TruncatedReason = null,
    candidate_count: usize = 0,
    candidate_cap: usize = workspace_files.default_candidate_cap,
    candidate_incomplete: bool = false,
    skipped_overlong: usize = 0,
};

/// Owned-in-arena summary of a grep search count pass.
pub const CountResult = struct {
    matching_lines: usize = 0,
    matching_files: usize = 0,
    candidate_count: usize = 0,
    candidate_cap: usize = workspace_files.default_candidate_cap,
    candidate_incomplete: bool = false,
    skipped_overlong: usize = 0,
};

pub fn collectDirectoryMatchesWithDiscovery(
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    ignored_names: []const []const u8,
    include: ?glob_pattern.Pattern,
    discovery_memo: ?*workspace_files.DiscoveryMemo,
) !Result {
    return collectDirectoryMatchesWithOptions(arena, workspace_root, absolute_root, pattern, case_insensitive, ignored_names, include, .{}, discovery_memo);
}

pub fn countDirectoryMatchesWithDiscovery(
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    ignored_names: []const []const u8,
    include: ?glob_pattern.Pattern,
    discovery_memo: ?*workspace_files.DiscoveryMemo,
) !CountResult {
    return countDirectoryMatchesWithOptions(arena, workspace_root, absolute_root, pattern, case_insensitive, ignored_names, include, .{}, discovery_memo);
}

fn mergeExcludedRoots(
    arena: Allocator,
    workspace_root: []const u8,
    extra_roots: []const []const u8,
) ![]const []const u8 {
    const protected_roots = try pathing.protectedHarnessRoots(arena, workspace_root);
    if (extra_roots.len == 0) return protected_roots;
    var combined: std.ArrayList([]const u8) = .empty;
    errdefer combined.deinit(arena);
    try combined.appendSlice(arena, protected_roots);
    try combined.appendSlice(arena, extra_roots);
    return try combined.toOwnedSlice(arena);
}

fn collectDirectoryMatchesWithOptions(
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    ignored_names: []const []const u8,
    include: ?glob_pattern.Pattern,
    workspace_options: workspace_files.Options,
    discovery_memo: ?*workspace_files.DiscoveryMemo,
) !Result {
    var matches: std.ArrayList(Match) = .empty;
    errdefer matches.deinit(arena);

    var truncated_reason: ?TruncatedReason = null;
    var stats: CandidateStats = .{ .cap = workspace_options.candidate_cap };
    const excluded_roots = try mergeExcludedRoots(arena, workspace_root, workspace_options.excluded_absolute_roots);
    if (pathing.isWithinAnyDir(absolute_root, excluded_roots)) {
        return finishMatches(arena, &matches, null, stats);
    }

    if (!workspace_options.force_fallback and !gitIgnoresRoot(arena, absolute_root)) git: {
        const tracked = gitGrepTrackedMatches(arena, workspace_root, absolute_root, pattern, case_insensitive, include, excluded_roots, &matches) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            telemetry.log(.warn, "core", .{}, "grep_files git grep fallback root_bytes={d} err={s}", .{ absolute_root.len, @errorName(err) });
            break :git;
        };
        stats.count += tracked.candidate_count;
        truncated_reason = tracked.truncated_reason;

        if (truncated_reason == null) {
            const untracked = try workspaceFileCandidates(arena, absolute_root, ignored_names, .{
                .candidate_cap = workspace_options.candidate_cap,
                .git_stdout_limit = workspace_options.git_stdout_limit,
                .excluded_absolute_roots = excluded_roots,
                .only_untracked = true,
            }, discovery_memo);
            stats.add(untracked.result);
            truncated_reason = try scanCandidateList(arena, workspace_root, untracked.provider_root, untracked.result.files, pattern, case_insensitive, include, excluded_roots, &matches);
        }

        return finishMatches(arena, &matches, truncated_reason, stats);
    }

    var discovery_options = workspace_options;
    discovery_options.excluded_absolute_roots = excluded_roots;
    discovery_options.include_untracked = true;
    const candidates = try workspaceFileCandidates(arena, absolute_root, ignored_names, discovery_options, discovery_memo);
    stats.add(candidates.result);
    truncated_reason = try scanCandidateList(arena, workspace_root, candidates.provider_root, candidates.result.files, pattern, case_insensitive, include, excluded_roots, &matches);

    return finishMatches(arena, &matches, truncated_reason, stats);
}

fn countDirectoryMatchesWithOptions(
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    ignored_names: []const []const u8,
    include: ?glob_pattern.Pattern,
    workspace_options: workspace_files.Options,
    discovery_memo: ?*workspace_files.DiscoveryMemo,
) !CountResult {
    var count_result: CountResult = .{ .candidate_cap = workspace_options.candidate_cap };
    var stats: CandidateStats = .{ .cap = workspace_options.candidate_cap };
    const excluded_roots = try mergeExcludedRoots(arena, workspace_root, workspace_options.excluded_absolute_roots);
    if (pathing.isWithinAnyDir(absolute_root, excluded_roots)) {
        return finishCount(count_result, stats);
    }

    if (!workspace_options.force_fallback and !gitIgnoresRoot(arena, absolute_root)) git: {
        const tracked = gitGrepTrackedCounts(arena, workspace_root, absolute_root, pattern, case_insensitive, include, excluded_roots) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            telemetry.log(.warn, "core", .{}, "grep_files git grep count fallback root_bytes={d} err={s}", .{ absolute_root.len, @errorName(err) });
            break :git;
        };
        count_result.matching_lines += tracked.matching_lines;
        count_result.matching_files += tracked.matching_files;
        stats.count += tracked.candidate_count;

        const untracked = try workspaceFileCandidates(arena, absolute_root, ignored_names, .{
            .candidate_cap = workspace_options.candidate_cap,
            .git_stdout_limit = workspace_options.git_stdout_limit,
            .excluded_absolute_roots = excluded_roots,
            .only_untracked = true,
        }, discovery_memo);
        stats.add(untracked.result);
        try countCandidateList(arena, workspace_root, untracked.provider_root, untracked.result.files, pattern, case_insensitive, include, excluded_roots, &count_result);

        return finishCount(count_result, stats);
    }

    var discovery_options = workspace_options;
    discovery_options.excluded_absolute_roots = excluded_roots;
    discovery_options.include_untracked = true;
    const candidates = try workspaceFileCandidates(arena, absolute_root, ignored_names, discovery_options, discovery_memo);
    stats.add(candidates.result);
    try countCandidateList(arena, workspace_root, candidates.provider_root, candidates.result.files, pattern, case_insensitive, include, excluded_roots, &count_result);

    return finishCount(count_result, stats);
}

fn gitIgnoresRoot(arena: Allocator, absolute_root: []const u8) bool {
    const argv = [_][]const u8{ "git", "--no-optional-locks", "check-ignore", "-q", "--", "." };
    const result = std.process.run(arena, io_mod.getIo(), .{
        .argv = &argv,
        .cwd = .{ .path = absolute_root },
        .stdout_limit = std.Io.Limit.limited(1024),
        .stderr_limit = std.Io.Limit.limited(1024),
    }) catch |err| {
        telemetry.log(.warn, "core", .{}, "grep_files git ignore check failed err={s}", .{@errorName(err)});
        return false;
    };
    defer mem_utils.free(arena, result.stdout);
    defer mem_utils.free(arena, result.stderr);

    return switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
}

/// Collects literal line matches from a single regular-file root.
pub fn collectRegularFileRoot(
    arena: Allocator,
    workspace_root: []const u8,
    absolute_path: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
) !Result {
    var matches: std.ArrayList(Match) = .empty;
    errdefer matches.deinit(arena);

    const excluded_roots = try pathing.protectedHarnessRoots(arena, workspace_root);
    if (isProtectedRegularFileRoot(arena, absolute_path, excluded_roots)) {
        return finishMatches(arena, &matches, null, .{
            .cap = workspace_files.default_candidate_cap,
        });
    }

    if (include) |include_pattern| {
        if (!include_pattern.matchesBasename(std.fs.path.basename(absolute_path))) {
            return finishMatches(arena, &matches, null, .{
                .cap = workspace_files.default_candidate_cap,
            });
        }
    }

    const truncated_reason = try scanFileAt(arena, absolute_path, absolute_path, pattern, case_insensitive, &matches);

    return finishMatches(arena, &matches, truncated_reason, .{
        .count = 1,
        .cap = workspace_files.default_candidate_cap,
    });
}

/// Counts literal line matches from a single regular-file root.
pub fn countRegularFileRoot(
    arena: Allocator,
    workspace_root: []const u8,
    absolute_path: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
) !CountResult {
    const excluded_roots = try pathing.protectedHarnessRoots(arena, workspace_root);
    if (isProtectedRegularFileRoot(arena, absolute_path, excluded_roots)) {
        return finishCount(.{}, .{ .cap = workspace_files.default_candidate_cap });
    }

    if (include) |include_pattern| {
        if (!include_pattern.matchesBasename(std.fs.path.basename(absolute_path))) {
            return finishCount(.{}, .{ .cap = workspace_files.default_candidate_cap });
        }
    }

    const file_count = try countFileAt(absolute_path, absolute_path, pattern, case_insensitive);
    return finishCount(.{
        .matching_lines = file_count.matching_lines,
        .matching_files = if (file_count.matching_lines > 0) 1 else 0,
    }, .{
        .count = 1,
        .cap = workspace_files.default_candidate_cap,
    });
}

fn isProtectedRegularFileRoot(arena: Allocator, absolute_path: []const u8, excluded_roots: []const []const u8) bool {
    if (excluded_roots.len == 0) return false;
    if (pathing.isWithinAnyDir(absolute_path, excluded_roots)) return true;
    const resolved = io_mod.realpathAlloc(arena, absolute_path) catch return false;
    return pathing.isWithinAnyDir(resolved, excluded_roots);
}

const CandidateStats = struct {
    count: usize = 0,
    cap: usize = workspace_files.default_candidate_cap,
    incomplete: bool = false,
    skipped_overlong: usize = 0,

    fn add(self: *CandidateStats, result: workspace_files.Result) void {
        self.count += result.files.len;
        self.cap = result.candidate_cap;
        self.incomplete = self.incomplete or result.incomplete;
        self.skipped_overlong += result.skipped_overlong;
    }
};

fn finishMatches(arena: Allocator, matches: *std.ArrayList(Match), truncated_reason: ?TruncatedReason, stats: CandidateStats) !Result {
    return .{
        .matches = try matches.toOwnedSlice(arena),
        .truncated_reason = truncated_reason,
        .candidate_count = stats.count,
        .candidate_cap = stats.cap,
        .candidate_incomplete = stats.incomplete,
        .skipped_overlong = stats.skipped_overlong,
    };
}

fn finishCount(result: CountResult, stats: CandidateStats) CountResult {
    var out = result;
    out.candidate_count = stats.count;
    out.candidate_cap = stats.cap;
    out.candidate_incomplete = stats.incomplete;
    out.skipped_overlong += stats.skipped_overlong;
    return out;
}

const WorkspaceCandidates = struct {
    result: workspace_files.Result,
    provider_root: []const u8,
};

const CandidateFile = struct {
    display_path: []const u8,
    read_path: []const u8,
};

fn workspaceFileCandidates(arena: Allocator, absolute_root: []const u8, ignored_names: []const []const u8, options: workspace_files.Options, discovery_memo: ?*workspace_files.DiscoveryMemo) !WorkspaceCandidates {
    var discover_options = options;
    discover_options.ignored_names = ignored_names;

    return .{
        .result = if (discovery_memo) |memo|
            try memo.discover(absolute_root, discover_options)
        else
            try workspace_files.discover(arena, absolute_root, discover_options),
        .provider_root = absolute_root,
    };
}

fn candidateKind(absolute_path: []const u8) !std.Io.File.Kind {
    const stat = try std.Io.Dir.cwd().statFile(io_mod.getIo(), absolute_path, .{ .follow_symlinks = false });
    return stat.kind;
}

fn resolveCandidateFile(
    arena: Allocator,
    workspace_root: []const u8,
    provider_root: []const u8,
    candidate: []const u8,
    excluded_roots: []const []const u8,
    absolute_match_buf: []u8,
) !?CandidateFile {
    const absolute_match = joinAbsolutePathScratch(absolute_match_buf, provider_root, candidate) catch |err| {
        telemetry.log(.warn, "core", .{}, "grep_files scan skipped root_bytes={d} path_bytes={d} err={s}", .{ provider_root.len, candidate.len, @errorName(err) });
        return null;
    };
    if (pathing.isWithinAnyDir(absolute_match, excluded_roots)) return null;
    const entry_kind = candidateKind(absolute_match) catch |err| {
        telemetry.log(.warn, "core", .{}, "grep_files scan skipped path_bytes={d} err={s}", .{ absolute_match.len, @errorName(err) });
        return null;
    };
    if (entry_kind != .file and entry_kind != .sym_link) return null;

    const read_path = resolveDirectoryEntryTarget(arena, workspace_root, absolute_match, entry_kind) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        telemetry.log(.warn, "core", .{}, "grep_files scan skipped path_bytes={d} err={s}", .{ absolute_match.len, @errorName(err) });
        return null;
    } orelse return null;
    if (pathing.isWithinAnyDir(read_path, excluded_roots)) return null;

    return .{
        .display_path = absolute_match,
        .read_path = read_path,
    };
}

fn scanCandidateList(
    arena: Allocator,
    workspace_root: []const u8,
    provider_root: []const u8,
    candidates: []const []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
    excluded_roots: []const []const u8,
    matches: *std.ArrayList(Match),
) !?TruncatedReason {
    for (candidates) |candidate| {
        if (include) |include_pattern| {
            if (!include_pattern.matchesPath(candidate)) continue;
        }

        var absolute_match_buf: [std.fs.max_path_bytes]u8 = undefined;
        const candidate_file = try resolveCandidateFile(arena, workspace_root, provider_root, candidate, excluded_roots, absolute_match_buf[0..]) orelse continue;
        const scan_result = scanFileAt(arena, candidate_file.display_path, candidate_file.read_path, pattern, case_insensitive, matches) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            telemetry.log(.warn, "core", .{}, "grep_files scan skipped path_bytes={d} err={s}", .{ candidate_file.display_path.len, @errorName(err) });
            continue;
        };
        if (scan_result) |reason| return reason;
    }
    return null;
}

fn countCandidateList(
    arena: Allocator,
    workspace_root: []const u8,
    provider_root: []const u8,
    candidates: []const []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
    excluded_roots: []const []const u8,
    count_result: *CountResult,
) !void {
    for (candidates) |candidate| {
        if (include) |include_pattern| {
            if (!include_pattern.matchesPath(candidate)) continue;
        }

        var absolute_match_buf: [std.fs.max_path_bytes]u8 = undefined;
        const candidate_file = try resolveCandidateFile(arena, workspace_root, provider_root, candidate, excluded_roots, absolute_match_buf[0..]) orelse continue;
        const file_count = countFileAt(candidate_file.display_path, candidate_file.read_path, pattern, case_insensitive) catch |err| {
            telemetry.log(.warn, "core", .{}, "grep_files scan skipped path_bytes={d} err={s}", .{ candidate_file.display_path.len, @errorName(err) });
            continue;
        };
        if (file_count.matching_lines == 0) continue;
        count_result.matching_files += 1;
        count_result.matching_lines += file_count.matching_lines;
    }
}

const GitGrepMatchesResult = struct {
    candidate_count: usize = 0,
    truncated_reason: ?TruncatedReason = null,
};

const FileCount = struct {
    matching_lines: usize = 0,
};

fn gitGrepTrackedMatches(
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
    excluded_roots: []const []const u8,
    matches: *std.ArrayList(Match),
) !GitGrepMatchesResult {
    if (pattern.len == 0) return error.GitGrepUnsupported;

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(arena);
    try argv.appendSlice(arena, &.{ "git", "--no-optional-locks", "grep", "-n", "-I", "-F", "-z" });
    if (case_insensitive) try argv.append(arena, "-i");
    try argv.appendSlice(arena, &.{ "-e", pattern, "--" });
    if (safeGitIncludePathspec(include)) |pathspec| {
        try argv.append(arena, pathspec);
    } else {
        try argv.append(arena, ".");
    }

    const result = try std.process.run(arena, io_mod.getIo(), .{
        .argv = argv.items,
        .cwd = .{ .path = absolute_root },
        .stdout_limit = std.Io.Limit.limited(git_grep_stdout_limit),
        .stderr_limit = std.Io.Limit.limited(1024),
    });
    defer mem_utils.free(arena, result.stderr);

    switch (result.term) {
        .exited => |code| {
            if (code == 0) return parseGitGrepMatches(arena, workspace_root, absolute_root, result.stdout, include, excluded_roots, matches);
            mem_utils.free(arena, result.stdout);
            if (code == 1) return .{};
            return error.GitGrepFailed;
        },
        else => {
            mem_utils.free(arena, result.stdout);
            return error.GitGrepFailed;
        },
    }
}

fn gitGrepTrackedCounts(
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
    excluded_roots: []const []const u8,
) !CountResult {
    if (pattern.len == 0) return error.GitGrepUnsupported;

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(arena);
    try argv.appendSlice(arena, &.{ "git", "--no-optional-locks", "grep", "--count", "-I", "-F", "-z" });
    if (case_insensitive) try argv.append(arena, "-i");
    try argv.appendSlice(arena, &.{ "-e", pattern, "--" });
    if (safeGitIncludePathspec(include)) |pathspec| {
        try argv.append(arena, pathspec);
    } else {
        try argv.append(arena, ".");
    }

    const result = try std.process.run(arena, io_mod.getIo(), .{
        .argv = argv.items,
        .cwd = .{ .path = absolute_root },
        .stdout_limit = std.Io.Limit.limited(git_grep_stdout_limit),
        .stderr_limit = std.Io.Limit.limited(1024),
    });
    defer mem_utils.free(arena, result.stderr);

    switch (result.term) {
        .exited => |code| {
            if (code == 0) return parseGitGrepCounts(arena, workspace_root, absolute_root, result.stdout, include, excluded_roots);
            mem_utils.free(arena, result.stdout);
            if (code == 1) return .{};
            return error.GitGrepFailed;
        },
        else => {
            mem_utils.free(arena, result.stdout);
            return error.GitGrepFailed;
        },
    }
}

fn parseGitGrepMatches(
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    raw: []const u8,
    include: ?glob_pattern.Pattern,
    excluded_roots: []const []const u8,
    matches: *std.ArrayList(Match),
) !GitGrepMatchesResult {
    var result: GitGrepMatchesResult = .{};
    var display_paths = std.StringHashMap([]const u8).init(arena);
    defer display_paths.deinit();
    var skipped_paths = std.StringHashMap(void).init(arena);
    defer skipped_paths.deinit();

    var index: usize = 0;
    while (index < raw.len) {
        const path_end = std.mem.findScalarPos(u8, raw, index, 0) orelse break;
        const path = raw[index..path_end];
        const line_start = path_end + 1;
        const line_end = std.mem.findScalarPos(u8, raw, line_start, 0) orelse break;
        const content_start = line_end + 1;
        const content_end = std.mem.findScalarPos(u8, raw, content_start, '\n') orelse raw.len;
        index = if (content_end < raw.len) content_end + 1 else raw.len;

        if (path.len == 0 or path.len > workspace_files.max_relative_path_bytes) continue;
        if (include) |include_pattern| {
            if (!include_pattern.matchesPath(path)) continue;
        }
        if (skipped_paths.contains(path)) continue;

        const line_number = std.fmt.parseInt(usize, raw[line_start..line_end], 10) catch |err| {
            telemetry.log(.warn, "core", .{}, "grep_files git grep line number invalid err={s}", .{@errorName(err)});
            continue;
        };
        const line = raw[content_start..content_end];
        if (!text_utils.isModelSafeText(line)) {
            telemetry.log(.debug, "core", .{}, "grep_files skipped non-text git grep line root_bytes={d} path_bytes={d}", .{ absolute_root.len, path.len });
            try skipped_paths.put(path, {});
            continue;
        }

        const display_path = display_paths.get(path) orelse blk: {
            const absolute_match = try validateMatchedGitFile(arena, workspace_root, absolute_root, path, excluded_roots) orelse {
                try skipped_paths.put(path, {});
                continue;
            };
            result.candidate_count += 1;
            try display_paths.put(path, absolute_match);
            break :blk absolute_match;
        };

        if (matches.items.len >= collection_cap) {
            result.truncated_reason = .collection_cap;
            break;
        }
        var retained_path: ?[]const u8 = null;
        try appendMatch(arena, matches, &retained_path, display_path, line_number, line);
        if (matches.items.len >= collection_cap) {
            result.truncated_reason = .collection_cap;
            break;
        }
    }

    return result;
}

fn parseGitGrepCounts(
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    raw: []const u8,
    include: ?glob_pattern.Pattern,
    excluded_roots: []const []const u8,
) !CountResult {
    var result: CountResult = .{};
    var skipped_paths = std.StringHashMap(void).init(arena);
    defer skipped_paths.deinit();

    var index: usize = 0;
    while (index < raw.len) {
        const path_end = std.mem.findScalarPos(u8, raw, index, 0) orelse break;
        const path = raw[index..path_end];
        const count_start = path_end + 1;
        const count_end = std.mem.findScalarPos(u8, raw, count_start, '\n') orelse raw.len;
        index = if (count_end < raw.len) count_end + 1 else raw.len;

        if (path.len == 0 or path.len > workspace_files.max_relative_path_bytes) continue;
        if (include) |include_pattern| {
            if (!include_pattern.matchesPath(path)) continue;
        }
        if (skipped_paths.contains(path)) continue;

        const raw_count = std.mem.trimEnd(u8, raw[count_start..count_end], "\r");
        const line_count = std.fmt.parseInt(usize, raw_count, 10) catch |err| {
            telemetry.log(.warn, "core", .{}, "grep_files git grep line count invalid err={s}", .{@errorName(err)});
            continue;
        };
        if (line_count == 0) continue;
        if ((try validateMatchedGitFile(arena, workspace_root, absolute_root, path, excluded_roots)) == null) {
            try skipped_paths.put(path, {});
            continue;
        }
        result.candidate_count += 1;
        result.matching_files += 1;
        result.matching_lines += line_count;
    }

    return result;
}

fn validateMatchedGitFile(
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    path: []const u8,
    excluded_roots: []const []const u8,
) !?[]const u8 {
    const absolute_match = std.fs.path.join(arena, &.{ absolute_root, path }) catch return error.OutOfMemory;
    if (pathing.isWithinAnyDir(absolute_match, excluded_roots)) return null;
    const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), absolute_match, .{ .follow_symlinks = false }) catch |err| {
        telemetry.log(.warn, "core", .{}, "grep_files scan skipped path_bytes={d} err={s}", .{ absolute_match.len, @errorName(err) });
        return null;
    };
    if (stat.kind != .file and stat.kind != .sym_link) return null;
    if (stat.size > file_byte_cap) {
        logOversizedFile(absolute_match);
        return null;
    }
    const resolved_match = if (stat.kind == .sym_link)
        resolveDirectoryEntryTarget(arena, workspace_root, absolute_match, stat.kind) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            telemetry.log(.warn, "core", .{}, "grep_files scan skipped path_bytes={d} err={s}", .{ absolute_match.len, @errorName(err) });
            return null;
        } orelse return null
    else
        absolute_match;
    if (pathing.isWithinAnyDir(resolved_match, excluded_roots)) return null;
    var content_buf: [file_byte_cap + 1]u8 = undefined;
    if ((try readModelSafeContent(absolute_match, resolved_match, &content_buf, null, false)) == null) return null;
    return absolute_match;
}

fn safeGitIncludePathspec(include: ?glob_pattern.Pattern) ?[]const u8 {
    const raw = if (include) |pattern| pattern.raw else return null;
    if (raw.len == 0 or std.mem.findScalar(u8, raw, '/') != null) return null;
    for (raw) |ch| {
        switch (ch) {
            '\\', '{', '}' => return null,
            else => {},
        }
    }
    return raw;
}

fn joinAbsolutePathScratch(buffer: []u8, absolute_root: []const u8, entry_path: []const u8) ![]const u8 {
    var fba = std.heap.FixedBufferAllocator.init(buffer);
    return std.fs.path.join(fba.allocator(), &.{ absolute_root, entry_path }) catch |err| switch (err) {
        error.OutOfMemory => error.NameTooLong,
    };
}

fn resolveDirectoryEntryTarget(arena: Allocator, workspace_root: []const u8, absolute_path: []const u8, entry_kind: std.Io.File.Kind) !?[]const u8 {
    const resolved = try io_mod.realpathAlloc(arena, absolute_path);
    if (entry_kind == .sym_link and !pathing.pathInside(workspace_root, resolved)) {
        telemetry.log(.debug, "core", .{}, "grep_files skipped external symlink target path_bytes={d} target_bytes={d}", .{ absolute_path.len, resolved.len });
        return null;
    }
    return resolved;
}

fn countFileAt(
    display_path: []const u8,
    read_path: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
) !FileCount {
    var content_buf: [file_byte_cap + 1]u8 = undefined;
    const content = (try readModelSafeContent(display_path, read_path, &content_buf, pattern, case_insensitive)) orelse return .{};

    var result: FileCount = .{};
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        if (!lineMatchesPattern(line, pattern, case_insensitive)) continue;
        result.matching_lines += 1;
    }
    return result;
}

fn scanFileAt(
    arena: Allocator,
    display_path: []const u8,
    read_path: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    matches: *std.ArrayList(Match),
) !?TruncatedReason {
    var content_buf: [file_byte_cap + 1]u8 = undefined;
    const content = (try readModelSafeContent(display_path, read_path, &content_buf, pattern, case_insensitive)) orelse return null;

    var line_number: usize = 1;
    var lines = std.mem.splitScalar(u8, content, '\n');
    var retained_path: ?[]const u8 = null;
    while (lines.next()) |line| : (line_number += 1) {
        if (!lineMatchesPattern(line, pattern, case_insensitive)) continue;
        if (matches.items.len >= collection_cap) return .collection_cap;
        try appendMatch(arena, matches, &retained_path, display_path, line_number, line);
        if (matches.items.len >= collection_cap) return .collection_cap;
    }
    return null;
}

fn readModelSafeContent(
    display_path: []const u8,
    read_path: []const u8,
    content_buf: *[file_byte_cap + 1]u8,
    pattern: ?[]const u8,
    case_insensitive: bool,
) !?[]const u8 {
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), read_path, .{});
    defer file.close(io_mod.getIo());

    var read_buf: [8192]u8 = undefined;
    var reader = file.reader(io_mod.getIo(), &read_buf);
    const content_len = reader.interface.readSliceShort(content_buf) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
    };
    const content = content_buf[0..content_len];
    if (content.len > file_byte_cap) {
        logOversizedFile(display_path);
        return null;
    }
    if (pattern) |literal| {
        const contains_literal = if (case_insensitive)
            text_utils.containsIgnoreCase(content, literal)
        else
            std.mem.find(u8, content, literal) != null;
        // The only observable difference is omitting the non-text no-match debug log.
        if (!contains_literal) return null;
    }
    if (!text_utils.isModelSafeText(content)) {
        const reason = modelUnsafeReason(content);
        telemetry.log(.debug, "core", .{}, "grep_files skipped non-text file path_bytes={d} reason={s}", .{ display_path.len, reason });
        return null;
    }
    return content;
}

fn appendMatch(
    arena: Allocator,
    matches: *std.ArrayList(Match),
    retained_path: *?[]const u8,
    absolute_path: []const u8,
    line_number: usize,
    line: []const u8,
) !void {
    try matches.ensureUnusedCapacity(arena, 1);
    const path = retained_path.* orelse path: {
        const owned_path = try mem_utils.dupe(arena, absolute_path);
        retained_path.* = owned_path;
        break :path owned_path;
    };
    const owned_line = try mem_utils.dupe(arena, line);
    matches.appendAssumeCapacity(.{
        .absolute_path = path,
        .line_number = line_number,
        .line = owned_line,
    });
}

fn logOversizedFile(absolute_path: []const u8) void {
    telemetry.log(.debug, "core", .{}, "grep_files skipped oversized file path_bytes={d}", .{absolute_path.len});
}

fn modelUnsafeReason(content: []const u8) []const u8 {
    if (std.mem.findScalar(u8, content, 0) != null) return "contains_nul";
    if (!std.unicode.utf8ValidateSlice(content)) return "invalid_utf8";
    return "not_model_safe";
}

fn lineMatchesPattern(line: []const u8, pattern: []const u8, case_insensitive: bool) bool {
    return if (case_insensitive)
        text_utils.containsIgnoreCase(line, pattern)
    else
        std.mem.find(u8, line, pattern) != null;
}

fn collectDirectoryMatches(
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
) !Result {
    return collectDirectoryMatchesWithDiscovery(arena, workspace_root, absolute_root, pattern, case_insensitive, ignored_dirs.ignored_directory_names, include, null);
}

fn workspaceRoot(alloc: Allocator, tmp: std.testing.TmpDir) ![]u8 {
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
}

fn createSymlinkOrSkip(tmp: *std.testing.TmpDir, target_path: []const u8, link_path: []const u8) !void {
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "symlink fixtures require POSIX support");
    tmp.dir.symLink(std.testing.io, target_path, link_path, .{ .is_directory = false }) catch |err| {
        if (err == error.AccessDenied or std.mem.eql(u8, @errorName(err), "Permission" ++ "Denied")) return test_tier.skip(.platform_unsupported, "symlink creation is not permitted");
        return err;
    };
}

fn contentWithPrefix(alloc: Allocator, len: usize, prefix: []const u8) ![]u8 {
    const content = try alloc.alloc(u8, len);
    @memset(content, 'x');
    const prefix_len = @min(prefix.len, content.len);
    @memcpy(content[0..prefix_len], prefix[0..prefix_len]);
    return content;
}

fn readTelemetry(alloc: Allocator, log_path: []const u8) ![]u8 {
    telemetry.flush();
    const bytes = try test_env.readAbsoluteFile(alloc, log_path, 16 * 1024);
    errdefer alloc.free(bytes);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        const record = try std.json.parseFromSlice(struct {
            type: []const u8,
            level: []const u8,
            scope: []const u8,
            body: []const u8,
            trace_id: []const u8,
            span_id: []const u8,
        }, alloc, line, .{ .ignore_unknown_fields = true });
        defer record.deinit();
        try std.testing.expectEqualStrings("log", record.value.type);
        try std.testing.expectEqualStrings("core", record.value.scope);
        try std.testing.expect(record.value.body.len > 0);
        try std.testing.expect(record.value.level.len > 0);
        try std.testing.expectEqual(@as(usize, 32), record.value.trace_id.len);
        try std.testing.expectEqual(@as(usize, 16), record.value.span_id.len);
        count += 1;
    }
    try std.testing.expect(count > 0);
    return bytes;
}

test "grep search preserves explicitly requested ignored directory roots" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const ignored = try test_env.writeTempFileRealpath(alloc, &tmp, "node_modules/pkg/ignored.txt", "needle ignored\n");
    defer alloc.free(ignored);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(arena_state.allocator(), workspace, try io_mod.dirRealpathAlloc(arena_state.allocator(), tmp.dir, "node_modules/pkg"), "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(result.truncated_reason == null);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "node_modules/pkg/ignored.txt"));
    try std.testing.expectEqualStrings("needle ignored", result.matches[0].line);
}

test "grep search preserves explicitly requested ignored file roots" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const ignored = try test_env.writeTempFileRealpath(alloc, &tmp, "node_modules/pkg/ignored.txt", "needle ignored\n");
    defer alloc.free(ignored);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectRegularFileRoot(arena_state.allocator(), workspace, ignored, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(result.truncated_reason == null);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "node_modules/pkg/ignored.txt"));
    try std.testing.expectEqualStrings("needle ignored", result.matches[0].line);
}

test "grep search does not ignore workspace because ignored name is outside workspace" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try test_env.writeTempFileRealpath(alloc, &tmp, "build/workspace/src/file.txt", "needle kept\n");
    defer alloc.free(path);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "build/workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(arena_state.allocator(), workspace, workspace, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(result.truncated_reason == null);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "src/file.txt"));
}

test "grep search scans untracked files after git grep tracked backend" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    try test_env.runGitForTest(alloc, workspace, &.{"init"});
    const tracked = try test_env.writeTempFileRealpath(alloc, &tmp, "tracked.txt", "no match\n");
    defer alloc.free(tracked);
    try test_env.runGitForTest(alloc, workspace, &.{ "add", "tracked.txt" });
    const untracked = try test_env.writeTempFileRealpath(alloc, &tmp, "untracked.txt", "needle untracked\n");
    defer alloc.free(untracked);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(arena_state.allocator(), workspace, workspace, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "untracked.txt"));
    try std.testing.expectEqualStrings("needle untracked", result.matches[0].line);
}

test "grep search git grep backend skips files with unsafe bytes outside matched line" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    try test_env.runGitForTest(alloc, workspace, &.{"init"});
    const unsafe = try test_env.writeTempFileRealpath(alloc, &tmp, "unsafe.txt", "needle safe\ninvalid \xff bytes\n");
    defer alloc.free(unsafe);
    try test_env.runGitForTest(alloc, workspace, &.{ "add", "unsafe.txt" });

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(arena_state.allocator(), workspace, workspace, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 0), result.matches.len);
}

test "grep search directory traversal skips external symlink targets with trace" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var workspace_tmp = std.testing.tmpDir(.{});
    defer workspace_tmp.cleanup();
    var external_tmp = std.testing.tmpDir(.{});
    defer external_tmp.cleanup();

    const workspace = try workspaceRoot(alloc, workspace_tmp);
    defer alloc.free(workspace);
    const internal_target = try test_env.writeTempFileRealpath(alloc, &workspace_tmp, "target/internal.txt", "needle internal\n");
    defer alloc.free(internal_target);
    const external_target = try test_env.writeTempFileRealpath(alloc, &external_tmp, "outside.txt", "needle external\n");
    defer alloc.free(external_target);
    try workspace_tmp.dir.createDirPath(io_mod.getIo(), "links");
    try createSymlinkOrSkip(&workspace_tmp, "../target/internal.txt", "links/internal.txt");
    try createSymlinkOrSkip(&workspace_tmp, external_target, "links/external.txt");

    const trace_path = try std.fs.path.join(alloc, &.{ workspace, "telemetry.jsonl" });
    defer alloc.free(trace_path);
    const consent = telemetry.overrideConsentForTest(.{ .enabled = false });
    defer consent.restore();
    const debug = telemetry.overrideDebugForTest(.{ .log_level = .debug, .telemetry_log = trace_path });
    defer debug.restore();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const links_root = try io_mod.dirRealpathAlloc(arena_state.allocator(), workspace_tmp.dir, "links");
    const result = try collectDirectoryMatches(arena_state.allocator(), workspace, links_root, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "links/internal.txt"));
    try std.testing.expectEqualStrings("needle internal", result.matches[0].line);

    const trace = try readTelemetry(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "grep_files skipped external symlink target path_bytes=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "links/external.txt") == null);
    try std.testing.expect(std.mem.find(u8, trace, external_target) == null);
}

test "grep search scans files exactly at byte cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const content = try contentWithPrefix(alloc, file_byte_cap, "needle\n");
    defer alloc.free(content);
    const exact = try test_env.writeTempFileRealpath(alloc, &tmp, "exact.txt", content);
    defer alloc.free(exact);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectRegularFileRoot(arena_state.allocator(), workspace, exact, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(result.truncated_reason == null);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "exact.txt"));
    try std.testing.expectEqual(@as(usize, 1), result.matches[0].line_number);
    try std.testing.expectEqualStrings("needle", result.matches[0].line);
}

test "grep search retained allocations scale with matches not scanned bytes" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    const nonmatching_content = try contentWithPrefix(alloc, 12 * 1024, "not here\n");
    defer alloc.free(nonmatching_content);

    var i: usize = 0;
    while (i < 4) : (i += 1) {
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "large/file-{d}.txt", .{i});
        const path = try test_env.writeTempFileRealpath(alloc, &tmp, name, nonmatching_content);
        alloc.free(path);
    }
    const matching = try test_env.writeTempFileRealpath(alloc, &tmp, "large/match.txt", "needle kept\n");
    defer alloc.free(matching);

    var retained_buf: [8 * 1024]u8 = undefined;
    var retained_fba = std.heap.FixedBufferAllocator.init(&retained_buf);
    const result = try collectDirectoryMatches(retained_fba.allocator(), workspace, workspace, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(result.truncated_reason == null);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "large/match.txt"));
    try std.testing.expectEqualStrings("needle kept", result.matches[0].line);
}

test "grep search logs oversized files and continues directory traversal" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const good = try test_env.writeTempFileRealpath(alloc, &tmp, "good.txt", "needle good\n");
    defer alloc.free(good);
    const content = try contentWithPrefix(alloc, file_byte_cap + 1, "needle hidden\n");
    defer alloc.free(content);
    const large = try test_env.writeTempFileRealpath(alloc, &tmp, "large.txt", content);
    defer alloc.free(large);
    const trace_path = try std.fs.path.join(alloc, &.{ workspace, "telemetry.jsonl" });
    defer alloc.free(trace_path);

    const consent = telemetry.overrideConsentForTest(.{ .enabled = false });
    defer consent.restore();
    const debug = telemetry.overrideDebugForTest(.{ .log_level = .debug, .telemetry_log = trace_path });
    defer debug.restore();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(arena_state.allocator(), workspace, workspace, "needle", false, null);
    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(result.truncated_reason == null);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "good.txt"));

    const trace = try readTelemetry(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "grep_files skipped oversized file path_bytes=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "large.txt") == null);
}

test "grep search finds match beyond former traversal cap" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    var i: usize = 0;
    while (i < 2050) : (i += 1) {
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "many/file-{d:0>4}.txt", .{i});
        const path = try test_env.writeTempFileRealpath(alloc, &tmp, name, "not here\n");
        alloc.free(path);
    }
    const late = try test_env.writeTempFileRealpath(alloc, &tmp, "zzzz/match.txt", "needle late\n");
    defer alloc.free(late);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(arena_state.allocator(), workspace, workspace, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(result.truncated_reason == null);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "zzzz/match.txt"));
}

test "grep_files path narrowing applies before candidate cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const outside = try test_env.writeTempFileRealpath(alloc, &tmp, "aaa/outside.txt", "needle outside\n");
    defer alloc.free(outside);
    const target = try test_env.writeTempFileRealpath(alloc, &tmp, "src/core/target.txt", "needle target\n");
    defer alloc.free(target);
    const narrowed_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src/core");
    defer alloc.free(narrowed_root);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatchesWithOptions(
        arena_state.allocator(),
        workspace,
        narrowed_root,
        "needle",
        false,
        ignored_dirs.ignored_directory_names,
        null,
        .{
            .candidate_cap = 1,
            .force_fallback = true,
        },
        null,
    );

    try std.testing.expectEqual(@as(usize, 1), result.candidate_count);
    try std.testing.expect(!result.candidate_incomplete);
    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "src/core/target.txt"));
    try std.testing.expectEqualStrings("needle target", result.matches[0].line);
}

test "grep search collection cap takes precedence at traversal boundary" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    var i: usize = 0;
    while (i < 100) : (i += 1) {
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "file-{d:0>4}.txt", .{i});
        const path = try test_env.writeTempFileRealpath(alloc, &tmp, name, "not here\n");
        alloc.free(path);
    }

    var content: std.Io.Writer.Allocating = .init(alloc);
    defer content.deinit();
    i = 0;
    while (i < collection_cap + 1) : (i += 1) {
        try content.writer.writeAll("needle\n");
    }
    const match_path = try test_env.writeTempFileRealpath(alloc, &tmp, "zzzz/many.txt", content.written());
    defer alloc.free(match_path);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(arena_state.allocator(), workspace, workspace, "needle", false, null);

    try std.testing.expectEqual(collection_cap, result.matches.len);
    try std.testing.expectEqual(TruncatedReason.collection_cap, result.truncated_reason.?);
}

test "grep search whole-file literal prefilter preserves line-scan results" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const oversized_content = try contentWithPrefix(alloc, file_byte_cap + 1, "needle hidden\n");
    defer alloc.free(oversized_content);
    const trace_path = try std.fs.path.join(alloc, &.{ workspace, "telemetry.jsonl" });
    defer alloc.free(trace_path);

    const consent = telemetry.overrideConsentForTest(.{ .enabled = false });
    defer consent.restore();
    const debug = telemetry.overrideDebugForTest(.{ .log_level = .debug, .telemetry_log = trace_path });
    defer debug.restore();

    const Fixture = struct {
        name: []const u8,
        content: []const u8,
        pattern: []const u8 = "needle",
        case_insensitive: bool = false,
    };
    const fixtures = [_]Fixture{
        .{ .name = "hit.txt", .content = "not here\nneedle first\nneedle needle second\n" },
        .{ .name = "no-hit.txt", .content = "not here\nNEEDLE wrong case\n" },
        .{ .name = "ignore-case.txt", .content = "NeEdLe first\nnot here\nNEEDLE second\n", .case_insensitive = true },
        .{ .name = "non-text-hit.txt", .content = "needle safe\n\x00binary\n" },
        .{ .name = "invalid-utf8-hit.txt", .content = "needle safe\ninvalid \xff bytes\n", .case_insensitive = true },
        .{ .name = "non-text-no-hit.txt", .content = "unrelated\x00binary\n" },
        .{ .name = "oversized-hit.txt", .content = oversized_content },
        .{ .name = "oversized-no-hit.txt", .content = oversized_content, .pattern = "absent" },
        .{ .name = "empty-pattern.txt", .content = "first\n\nlast\n", .pattern = "" },
        .{ .name = "empty-file.txt", .content = "", .pattern = "" },
        .{ .name = "multiline-pattern.txt", .content = "needle\nsplit\n", .pattern = "needle\nsplit" },
    };
    for (fixtures) |fixture| {
        const file_path = try test_env.writeTempFileRealpath(alloc, &tmp, fixture.name, fixture.content);
        defer alloc.free(file_path);

        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const result = try collectRegularFileRoot(arena_state.allocator(), workspace, file_path, fixture.pattern, fixture.case_insensitive, null);
        const count = try countRegularFileRoot(arena_state.allocator(), workspace, file_path, fixture.pattern, fixture.case_insensitive, null);

        var expected_count: usize = 0;
        if (fixture.content.len <= file_byte_cap and text_utils.isModelSafeText(fixture.content)) {
            var line_number: usize = 1;
            var lines = std.mem.splitScalar(u8, fixture.content, '\n');
            while (lines.next()) |line| : (line_number += 1) {
                if (!lineMatchesPattern(line, fixture.pattern, fixture.case_insensitive)) continue;
                try std.testing.expect(expected_count < result.matches.len);
                const match = result.matches[expected_count];
                try std.testing.expectEqualStrings(file_path, match.absolute_path);
                try std.testing.expectEqual(line_number, match.line_number);
                try std.testing.expectEqualStrings(line, match.line);
                expected_count += 1;
            }
        }
        try std.testing.expectEqual(expected_count, result.matches.len);
        try std.testing.expectEqual(expected_count, count.matching_lines);
        try std.testing.expectEqual(@as(usize, if (expected_count > 0) 1 else 0), count.matching_files);
        try std.testing.expect(result.truncated_reason == null);
        try std.testing.expectEqual(@as(usize, 1), result.candidate_count);
        try std.testing.expectEqual(@as(usize, 1), count.candidate_count);
        try std.testing.expect(!result.candidate_incomplete);
        try std.testing.expect(!count.candidate_incomplete);
    }

    const trace = try readTelemetry(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "reason=contains_nul") != null);
    try std.testing.expect(std.mem.find(u8, trace, "reason=invalid_utf8") != null);
    try std.testing.expect(std.mem.find(u8, trace, "grep_files skipped oversized file path_bytes=") != null);
    for (fixtures) |fixture| {
        try std.testing.expect(std.mem.find(u8, trace, fixture.name) == null);
    }
    try std.testing.expect(std.mem.find(u8, trace, workspace) == null);
    try std.testing.expect(std.mem.find(u8, trace, "needle") == null);
}

test "grep_search prunes excluded protected directories and symlinks in match and count modes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const canary = try test_env.writeTempFileRealpath(alloc, &tmp, "fake_logs/agent/run.log", "reirin-marker secret\n");
    defer alloc.free(canary);
    const sibling = try test_env.writeTempFileRealpath(alloc, &tmp, "fake_logs/urgent/run.log", "reirin-marker public\n");
    defer alloc.free(sibling);

    if (comptime builtin.os.tag != .windows) {
        try tmp.dir.symLink(io_mod.getIo(), "agent/run.log", "fake_logs/link-run.log", .{});
    }

    const fake_logs = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "fake_logs");
    defer alloc.free(fake_logs);
    const protected_agent = try std.fs.path.join(alloc, &.{ fake_logs, "agent" });
    defer alloc.free(protected_agent);
    const excluded_roots = [_][]const u8{protected_agent};

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Searching parent with include="agent/**" finds nothing when agent/ is excluded.
    const include_agent = try glob_pattern.Pattern.compile(arena, "agent/**");
    const blocked_matches = try collectDirectoryMatchesWithOptions(
        arena,
        workspace,
        fake_logs,
        "reirin-marker",
        false,
        ignored_dirs.ignored_directory_names,
        include_agent,
        .{ .force_fallback = true, .excluded_absolute_roots = &excluded_roots },
        null,
    );
    try std.testing.expectEqual(@as(usize, 0), blocked_matches.matches.len);

    const blocked_count = try countDirectoryMatchesWithOptions(
        arena,
        workspace,
        fake_logs,
        "reirin-marker",
        false,
        ignored_dirs.ignored_directory_names,
        include_agent,
        .{ .force_fallback = true, .excluded_absolute_roots = &excluded_roots },
        null,
    );
    try std.testing.expectEqual(@as(usize, 0), blocked_count.matching_lines);
    try std.testing.expectEqual(@as(usize, 0), blocked_count.matching_files);

    // Searching parent without include skips agent/ and symlink to agent/, but matches sibling urgent/run.log.
    const sibling_matches = try collectDirectoryMatchesWithOptions(
        arena,
        workspace,
        fake_logs,
        "reirin-marker",
        false,
        ignored_dirs.ignored_directory_names,
        null,
        .{ .force_fallback = true, .excluded_absolute_roots = &excluded_roots },
        null,
    );
    try std.testing.expectEqual(@as(usize, 1), sibling_matches.matches.len);
    try std.testing.expectEqualStrings(sibling, sibling_matches.matches[0].absolute_path);

    const sibling_count = try countDirectoryMatchesWithOptions(
        arena,
        workspace,
        fake_logs,
        "reirin-marker",
        false,
        ignored_dirs.ignored_directory_names,
        null,
        .{ .force_fallback = true, .excluded_absolute_roots = &excluded_roots },
        null,
    );
    try std.testing.expectEqual(@as(usize, 1), sibling_count.matching_lines);
    try std.testing.expectEqual(@as(usize, 1), sibling_count.matching_files);
}
