//! Turn-owned attribution of host-committed file mutations. Feed this ledger
//! from publish_committed_file_handoff with handoff.tracker.raw_path, the
//! canonical prepared target, never the encoded display path or filesystem
//! inference. Hosts serialize access and use one allocator for owned storage.
const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const pathing = @import("../workspace/pathing.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const Allocator = std.mem.Allocator;

pub const Ledger = struct {
    /// Owned raw paths in first-commit order, including external targets.
    /// Recovery may transfer an existing owned slice into this list.
    paths: std.ArrayList([]u8) = .empty,
    /// Per-path committed mutation count, parallel to `paths`.
    /// Entries missing after recovery transfer are treated as count 1.
    counts: std.ArrayList(usize) = .empty,

    pub fn deinit(self: *Ledger, alloc: Allocator) void {
        for (self.paths.items) |path| alloc.free(path);
        self.paths.deinit(alloc);
        self.counts.deinit(alloc);
        self.* = .{};
    }

    fn syncCounts(self: *Ledger, alloc: Allocator) Allocator.Error!void {
        while (self.counts.items.len < self.paths.items.len) {
            try self.counts.append(alloc, 1);
        }
    }

    /// Copies a newly attributed path; duplicate commits retain their position
    /// and increment that path's mutation count.
    pub fn remember(self: *Ledger, alloc: Allocator, path: []const u8) Allocator.Error!bool {
        try self.syncCounts(alloc);
        for (self.paths.items, 0..) |existing, idx| {
            if (std.mem.eql(u8, existing, path)) {
                self.counts.items[idx] += 1;
                return false;
            }
        }
        const owned = try alloc.dupe(u8, path);
        errdefer alloc.free(owned);
        try self.paths.append(alloc, owned);
        errdefer _ = self.paths.pop();
        try self.counts.append(alloc, 1);
        return true;
    }

    /// Returns the number of committed mutations recorded for `path` (0 if never mutated).
    pub fn editCountForPath(self: *const Ledger, path: []const u8) usize {
        for (self.paths.items, 0..) |existing, idx| {
            if (std.mem.eql(u8, existing, path)) {
                return if (idx < self.counts.items.len) self.counts.items[idx] else 1;
            }
        }
        return 0;
    }

    /// Caller owns the returned slice and every string. Preserves raw paths and
    /// insertion order for existing root-turn persistence and presentation.
    pub fn snapshot(self: *const Ledger, alloc: Allocator) Allocator.Error![][]u8 {
        const paths = try alloc.alloc([]u8, self.paths.items.len);
        errdefer alloc.free(paths);
        var copied: usize = 0;
        errdefer for (paths[0..copied]) |path| alloc.free(path);
        for (paths, self.paths.items) |*path, source| {
            path.* = try alloc.dupe(u8, source);
            copied += 1;
        }
        return paths;
    }

    /// Caller owns the returned slice and every string. Projects canonical
    /// committed targets into sorted, deduplicated workspace-relative paths.
    /// External targets are omitted. No filesystem lookup is needed, including
    /// for deleted files.
    pub fn workspaceRelativeSnapshot(self: *const Ledger, alloc: Allocator, workspace_root: []const u8) Allocator.Error![][]u8 {
        var paths: std.ArrayList([]u8) = .empty;
        errdefer {
            for (paths.items) |path| alloc.free(path);
            paths.deinit(alloc);
        }
        next_path: for (self.paths.items) |source| {
            const relative = workspaceRelative(workspace_root, source) orelse continue;
            for (paths.items) |existing| if (normalizedPathEqual(existing, relative)) continue :next_path;
            const owned = try alloc.dupe(u8, relative);
            errdefer alloc.free(owned);
            if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, owned, '\\', '/');
            try paths.append(alloc, owned);
        }
        sort_utils.sort([]u8, paths.items, {}, pathLessThan);
        return paths.toOwnedSlice(alloc);
    }
};

fn workspaceRelative(root: []const u8, path: []const u8) ?[]const u8 {
    if (path.len == 0) return null;
    if (root.len == 0) return null;
    var base = root;
    while (base.len > 1 and std.fs.path.isSep(base[base.len - 1])) base = base[0 .. base.len - 1];
    if (!pathing.pathInside(base, path)) return null;
    var start = base.len;
    if (start < path.len and std.fs.path.isSep(path[start])) start += 1;
    if (start == path.len) return null;
    return path[start..];
}

fn normalizedPathEqual(normalized: []const u8, source: []const u8) bool {
    if (builtin.os.tag != .windows) return std.mem.eql(u8, normalized, source);
    if (normalized.len != source.len) return false;
    for (normalized, source) |actual, raw| {
        const expected = if (raw == '\\') '/' else raw;
        if (actual != expected) return false;
    }
    return true;
}

fn pathLessThan(_: void, lhs: []u8, rhs: []u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}

fn freeSnapshot(alloc: Allocator, paths: [][]u8) void {
    for (paths) |path| alloc.free(path);
    alloc.free(paths);
}

test "committed file ledger owns paths and keeps first-commit order" {
    const alloc = std.testing.allocator;
    var ledger: Ledger = .{};
    defer ledger.deinit(alloc);
    var source = [_]u8{ 'z', '.', 'z', 'i', 'g' };
    try std.testing.expect(try ledger.remember(alloc, &source));
    source[0] = 'a';
    try std.testing.expect(try ledger.remember(alloc, &source));
    try std.testing.expect(!try ledger.remember(alloc, "z.zig"));
    const paths = try ledger.snapshot(alloc);
    defer freeSnapshot(alloc, paths);
    try std.testing.expectEqual(@as(usize, 2), paths.len);
    try std.testing.expectEqualStrings("z.zig", paths[0]);
    try std.testing.expectEqualStrings("a.zig", paths[1]);
    paths[0][0] = 'x';
    try std.testing.expectEqualStrings("z.zig", ledger.paths.items[0]);
}

test "committed file ledger projects sorted unique workspace paths without filesystem inference" {
    const alloc = std.testing.allocator;
    const windows = builtin.os.tag == .windows;
    const root = if (windows) "C:\\workspace\\" else "/workspace/";
    var ledger: Ledger = .{};
    defer ledger.deinit(alloc);
    _ = try ledger.remember(alloc, if (windows) "C:\\workspace\\src\\z.zig" else "/workspace/src/z.zig");
    _ = try ledger.remember(alloc, if (windows) "C:\\external\\outside.zig" else "/external/outside.zig");
    _ = try ledger.remember(alloc, if (windows) "C:\\workspace-other\\outside.zig" else "/workspace-other/outside.zig");
    _ = try ledger.remember(alloc, if (windows) "C:\\workspace\\deleted.zig" else "/workspace/deleted.zig");
    _ = try ledger.remember(alloc, if (windows) "C:\\workspace" else "/workspace");
    _ = try ledger.remember(alloc, "");
    const paths = try ledger.workspaceRelativeSnapshot(alloc, root);
    defer freeSnapshot(alloc, paths);
    try std.testing.expectEqual(@as(usize, 2), paths.len);
    try std.testing.expectEqualStrings("deleted.zig", paths[0]);
    try std.testing.expectEqualStrings("src/z.zig", paths[1]);
    try std.testing.expectEqualStrings(if (windows) "C:\\workspace\\src\\z.zig" else "/workspace/src/z.zig", ledger.paths.items[0]);
}

test "committed file ledger projects a filesystem-root workspace" {
    if (builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX filesystem root projection");
    const alloc = std.testing.allocator;
    var ledger: Ledger = .{};
    defer ledger.deinit(alloc);
    _ = try ledger.remember(alloc, "/src/main.zig");
    const paths = try ledger.workspaceRelativeSnapshot(alloc, "/");
    defer freeSnapshot(alloc, paths);
    try std.testing.expectEqual(@as(usize, 1), paths.len);
    try std.testing.expectEqualStrings("src/main.zig", paths[0]);
}
