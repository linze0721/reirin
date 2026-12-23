//! `.gitignore` and `.ignore` evaluation for workspaces outside a Git work tree.
//!
//! Syntax follows gitignore: blank lines and `#` comments are skipped, `\`
//! escapes the next byte, a leading `!` re-includes, a trailing `/` matches
//! directories only, and a pattern with a slash anywhere but the end is
//! anchored to the directory holding the ignore file. `*` and `?` never match
//! `/`; `[...]` classes support `!`/`^` negation and ranges; `**` matches any
//! number of directories when it forms a whole segment (leading, middle or
//! trailing) and acts like `*` otherwise.
//!
//! Precedence follows ripgrep: a match in any `.ignore` file wins over any
//! `.gitignore` match; within one kind the deepest directory decides, and
//! within one file the last matching rule wins. The walk never descends into
//! an ignored directory, so a re-include cannot resurrect a path whose parent
//! directory is excluded, exactly as in Git. Ignored directories are reported
//! once as whole paths, ignored files individually.
const std = @import("std");
const test_tier = @import("test_tier");
const io_mod = @import("../shared/io.zig");
const mem_utils = @import("../shared/mem_utils.zig");

const Allocator = std.mem.Allocator;

const Rule = struct {
    /// Pattern bytes with `\` escapes intact; no leading `/`, no trailing `/`.
    pattern: []const u8,
    negate: bool,
    dir_only: bool,
    anchored: bool,

    /// `relative` is the path relative to the directory holding the rule.
    fn matches(self: Rule, relative: []const u8, is_dir: bool) bool {
        if (self.dir_only and !is_dir) return false;
        const subject = if (self.anchored) relative else std.fs.path.basenamePosix(relative);
        return glob(self.pattern, subject);
    }
};

/// Appends the rules of one ignore file. Pattern slices borrow from `text`.
fn parse(arena: Allocator, text: []const u8, rules: *std.ArrayList(Rule)) Allocator.Error!void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        var line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        // Trailing spaces are dropped unless the last one is escaped.
        while (line.len > 0 and line[line.len - 1] == ' ' and !escaped_at(line, line.len - 1)) line = line[0 .. line.len - 1];
        var negate = false;
        if (line.len > 0 and line[0] == '!') {
            negate = true;
            line = line[1..];
        }
        var dir_only = false;
        if (line.len > 0 and line[line.len - 1] == '/' and !escaped_at(line, line.len - 1)) {
            dir_only = true;
            line = line[0 .. line.len - 1];
        }
        const anchored = std.mem.findScalar(u8, line, '/') != null;
        if (line.len > 0 and line[0] == '/') line = line[1..];
        if (line.len == 0) continue;
        try rules.append(arena, .{ .pattern = line, .negate = negate, .dir_only = dir_only, .anchored = anchored });
    }
}

/// True when the byte at `index` is preceded by an odd run of backslashes.
fn escaped_at(text: []const u8, index: usize) bool {
    var count: usize = 0;
    var i = index;
    while (i > 0 and text[i - 1] == '\\') : (i -= 1) count += 1;
    return count % 2 == 1;
}

/// Gitignore glob over a `/`-separated path.
fn glob(pattern: []const u8, subject: []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    while (pi < pattern.len) {
        switch (pattern[pi]) {
            '*' => {
                const whole_segment = pi + 1 < pattern.len and pattern[pi + 1] == '*' and
                    (pi == 0 or pattern[pi - 1] == '/') and
                    (pi + 2 == pattern.len or pattern[pi + 2] == '/');
                if (whole_segment) {
                    if (pi + 2 == pattern.len) return true;
                    const rest = pattern[pi + 3 ..];
                    if (glob(rest, subject[si..])) return true;
                    var k = si;
                    while (k < subject.len) : (k += 1) {
                        if (subject[k] == '/' and glob(rest, subject[k + 1 ..])) return true;
                    }
                    return false;
                }
                while (pi < pattern.len and pattern[pi] == '*') pi += 1;
                const rest = pattern[pi..];
                var k = si;
                while (true) : (k += 1) {
                    if (glob(rest, subject[k..])) return true;
                    if (k == subject.len or subject[k] == '/') return false;
                }
            },
            '?' => {
                if (si >= subject.len or subject[si] == '/') return false;
                pi += 1;
                si += 1;
            },
            '[' => {
                if (si >= subject.len or subject[si] == '/') return false;
                if (match_class(pattern[pi..], subject[si])) |class| {
                    if (!class.matched) return false;
                    pi += class.len;
                    si += 1;
                } else {
                    // Unterminated class: `[` is literal.
                    if (subject[si] != '[') return false;
                    pi += 1;
                    si += 1;
                }
            },
            '\\' => {
                // A trailing backslash is invalid and matches nothing.
                if (pi + 1 >= pattern.len) return false;
                if (si >= subject.len or subject[si] != pattern[pi + 1]) return false;
                pi += 2;
                si += 1;
            },
            else => |c| {
                if (si >= subject.len or subject[si] != c) return false;
                pi += 1;
                si += 1;
            },
        }
    }
    return si == subject.len;
}

const ClassMatch = struct { matched: bool, len: usize };

/// Matches `c` against the class starting at `pattern[0] == '['`. Null when
/// the class is unterminated.
fn match_class(pattern: []const u8, c: u8) ?ClassMatch {
    var i: usize = 1;
    var negated = false;
    if (i < pattern.len and (pattern[i] == '!' or pattern[i] == '^')) {
        negated = true;
        i += 1;
    }
    var matched = false;
    var first = true;
    while (i < pattern.len) {
        if (pattern[i] == ']' and !first) return .{ .matched = matched != negated, .len = i + 1 };
        first = false;
        var low = pattern[i];
        if (low == '\\' and i + 1 < pattern.len) {
            i += 1;
            low = pattern[i];
        }
        i += 1;
        var high = low;
        if (i + 1 < pattern.len and pattern[i] == '-' and pattern[i + 1] != ']') {
            high = pattern[i + 1];
            i += 2;
            if (high == '\\' and i < pattern.len) {
                high = pattern[i];
                i += 1;
            }
        }
        if (low <= c and c <= high) matched = true;
    }
    return null;
}

/// Rules of one directory, in file order.
const Frame = struct {
    /// Directory relative to the workspace root; empty for the root.
    base: []const u8,
    ignore: []const Rule,
    gitignore: []const Rule,

    fn decide(self: Frame, comptime field: []const u8, path: []const u8, is_dir: bool) ?bool {
        const relative = if (self.base.len == 0) path else relative: {
            if (path.len <= self.base.len or !std.mem.startsWith(u8, path, self.base) or path[self.base.len] != '/') return null;
            break :relative path[self.base.len + 1 ..];
        };
        const rules = @field(self, field);
        var r = rules.len;
        while (r > 0) {
            r -= 1;
            if (rules[r].matches(relative, is_dir)) return !rules[r].negate;
        }
        return null;
    }
};

/// True: ignored. False: re-included. Null: no rule matched.
fn decide(frames: []const Frame, path: []const u8, is_dir: bool) ?bool {
    inline for (.{ "ignore", "gitignore" }) |field| {
        var f = frames.len;
        while (f > 0) {
            f -= 1;
            if (frames[f].decide(field, path, is_dir)) |ignored| return ignored;
        }
    }
    return null;
}

const max_gitignore_file_bytes: usize = 1024 * 1024;

/// Incremental `.gitignore` scopes for an existing directory walk. Patterns
/// share the parser and matcher used by ignoredPaths; `.ignore` is not loaded.
/// All loads and deinit must use the same allocator. Each loaded scope owns its
/// bytes until restore or deinit, so directory path arguments may be borrowed.
pub const Rules = struct {
    frames: std.ArrayList(Scope),

    const Scope = struct {
        storage: std.heap.ArenaAllocator,
        frame: Frame,
    };

    pub const empty: Rules = .{ .frames = .empty };

    pub fn deinit(self: *Rules, alloc: Allocator) void {
        self.restore(0);
        self.frames.deinit(alloc);
        self.* = .empty;
    }

    /// Reads `.gitignore` in the already-open current directory. `path` is the
    /// directory's `/`-separated walk-root-relative name, or "." at the root;
    /// it is only a matching scope and is never used for a filesystem lookup.
    /// Missing, symlinked and other non-regular files contribute no rules.
    /// Caller owns read authorization and must open walk directories nofollow.
    pub fn load(self: *Rules, alloc: Allocator, dir: std.Io.Dir, path: []const u8) !void {
        const io = io_mod.getIo();
        var file = io_mod.openExistingReadOnlyRegularFile(dir, ".gitignore", .no_follow) catch |err| switch (err) {
            error.FileNotFound, error.DurablePathUnsafe => return,
            else => return err,
        };
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.size > max_gitignore_file_bytes) return error.IgnoreFileTooLarge;

        var storage = std.heap.ArenaAllocator.init(alloc);
        errdefer storage.deinit();
        const arena = storage.allocator();
        const text = try io_mod.readFileToEnd(arena, &file, max_gitignore_file_bytes + 1);
        if (text.len > max_gitignore_file_bytes) return error.IgnoreFileTooLarge;
        var rules: std.ArrayList(Rule) = .empty;
        try parse(arena, text, &rules);
        if (rules.items.len == 0) {
            storage.deinit();
            return;
        }
        const base = if (std.mem.eql(u8, path, ".")) "" else path;
        try self.frames.append(alloc, .{
            .storage = storage,
            .frame = .{
                .base = try arena.dupe(u8, base),
                .ignore = &.{},
                .gitignore = rules.items,
            },
        });
    }

    /// Returns whether the path or any parent directory is excluded. The walk
    /// should prune ignored directories: negation cannot reopen a child until
    /// every excluded parent has itself been re-included.
    pub fn ignored(self: *const Rules, path: []const u8, is_dir: bool) bool {
        if (path.len == 0 or std.mem.eql(u8, path, ".")) return false;
        if (self.decide(path, is_dir)) return true;
        for (path, 0..) |byte, index| {
            if (byte == '/' and self.decide(path[0..index], true)) return true;
        }
        return false;
    }

    pub fn checkpoint(self: *const Rules) usize {
        return self.frames.items.len;
    }

    /// Drops all scopes loaded after a saved checkpoint, releasing their bytes.
    pub fn restore(self: *Rules, mark: usize) void {
        for (self.frames.items[mark..]) |*scope| scope.storage.deinit();
        self.frames.shrinkRetainingCapacity(mark);
    }

    fn decide(self: *const Rules, path: []const u8, is_dir: bool) bool {
        var f = self.frames.items.len;
        while (f > 0) {
            f -= 1;
            if (self.frames.items[f].frame.decide("gitignore", path, is_dir)) |result| return result;
        }
        return false;
    }
};

pub const Options = struct {
    max_depth: usize,
    /// Directory entries visited before the walk fails.
    max_entries: usize,
    max_ignore_file_bytes: usize = 1024 * 1024,
    /// Workspace-relative paths whose subtrees are never listed or reported.
    skip: []const []const u8 = &.{},
    /// Called with a workspace-relative path ("." for the root) before a
    /// directory is listed and before an ignore file is read. Its errors are
    /// returned unchanged.
    check: ?Check = null,
};

pub const Check = struct {
    context: *const anyopaque,
    require_read: *const fn (context: *const anyopaque, relative: []const u8) anyerror!void,
};

const Walk = struct {
    arena: Allocator,
    options: Options,
    frames: std.ArrayList(Frame) = .empty,
    path: std.ArrayList(u8) = .empty,
    out: std.ArrayList([]const u8) = .empty,
    visited: usize = 0,

    fn require_read(self: *Walk, relative: []const u8) !void {
        const check = self.options.check orelse return;
        try check.require_read(check.context, if (relative.len == 0) "." else relative);
    }

    fn read_rules(self: *Walk, dir: std.Io.Dir, name: []const u8) ![]const Rule {
        const io = io_mod.getIo();
        const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        // Like Git, never follow a symlinked ignore file.
        if (stat.kind != .file) return &.{};
        const mark = self.path.items.len;
        defer self.path.shrinkRetainingCapacity(mark);
        try self.push(name);
        try self.require_read(self.path.items);
        if (stat.size > self.options.max_ignore_file_bytes) return error.IgnoreFileTooLarge;
        var file = try io_mod.openFileNoFollow(dir, name, .{ .follow_symlinks = false, .allow_directory = false });
        defer file.close(io);
        const text = try io_mod.readFileToEnd(self.arena, &file, self.options.max_ignore_file_bytes + 1);
        if (text.len > self.options.max_ignore_file_bytes) return error.IgnoreFileTooLarge;
        var rules: std.ArrayList(Rule) = .empty;
        try parse(self.arena, text, &rules);
        return rules.items;
    }

    fn push(self: *Walk, name: []const u8) !void {
        if (self.path.items.len > 0) try self.path.append(self.arena, '/');
        try self.path.appendSlice(self.arena, name);
    }

    fn skipped(self: *Walk, path: []const u8) bool {
        for (self.options.skip) |prefix| {
            if (std.mem.eql(u8, prefix, path)) return true;
            if (std.mem.startsWith(u8, path, prefix) and path.len > prefix.len and path[prefix.len] == '/') return true;
        }
        return false;
    }

    /// Returns true when the directory has entries and every one of them was
    /// reported ignored, so the caller can report the directory whole.
    fn walk_dir(self: *Walk, handle: std.Io.Dir, depth: usize) anyerror!bool {
        if (depth > self.options.max_depth) return error.IgnoreWalkLimitExceeded;
        const io = io_mod.getIo();
        try self.require_read(self.path.items);
        const base = try mem_utils.dupe(self.arena, self.path.items);
        const ignore = try self.read_rules(handle, ".ignore");
        const gitignore = try self.read_rules(handle, ".gitignore");
        const pushed = ignore.len + gitignore.len > 0;
        if (pushed) try self.frames.append(self.arena, .{ .base = base, .ignore = ignore, .gitignore = gitignore });
        defer if (pushed) {
            _ = self.frames.pop();
        };

        var any = false;
        var all_ignored = true;
        var iter = handle.iterate();
        while (try iter.next(io)) |item| {
            any = true;
            if (std.mem.eql(u8, item.name, ".git")) {
                all_ignored = false;
                continue;
            }
            self.visited += 1;
            if (self.visited > self.options.max_entries) return error.IgnoreWalkLimitExceeded;
            const mark = self.path.items.len;
            defer self.path.shrinkRetainingCapacity(mark);
            try self.push(item.name);
            const path = self.path.items;
            if (self.skipped(path)) {
                all_ignored = false;
                continue;
            }
            const kind = if (item.kind == .unknown)
                (try handle.statFile(io, item.name, .{ .follow_symlinks = false })).kind
            else
                item.kind;
            const is_dir = kind == .directory;
            if (decide(self.frames.items, path, is_dir) orelse false) {
                try self.out.append(self.arena, try mem_utils.dupe(self.arena, path));
                continue;
            }
            if (!is_dir) {
                all_ignored = false;
                continue;
            }
            var child = try handle.openDir(io, item.name, .{ .iterate = true, .follow_symlinks = false });
            defer child.close(io);
            const out_mark = self.out.items.len;
            if (try self.walk_dir(child, depth + 1)) {
                // Like `git ls-files --directory`: one entry for the subtree.
                self.out.shrinkRetainingCapacity(out_mark);
                try self.out.append(self.arena, try mem_utils.dupe(self.arena, path));
            } else all_ignored = false;
        }
        return any and all_ignored;
    }
};

/// Ignored paths under `root`, relative to it and sorted in walk order:
/// ignored directories once, without a trailing separator, and ignored files
/// individually. Ignore files are read from `root` and every non-ignored
/// descendant directory; `.git` entries are never listed and symlinks are
/// never followed. Fails on any I/O error, on an oversized ignore file and
/// when `options` bounds are exceeded; callers decide how to degrade.
/// Slices borrow from `arena`.
pub fn ignoredPaths(arena: Allocator, root: std.Io.Dir, options: Options) ![]const []const u8 {
    var walk: Walk = .{ .arena = arena, .options = options };
    _ = try walk.walk_dir(root, 0);
    return walk.out.items;
}

fn expect_ignored(files: []const [2][]const u8, path: []const u8, is_dir: bool, expected: ?bool) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // files: {directory, ".ignore:" or ".gitignore:" prefixed text}
    var frames: std.ArrayList(Frame) = .empty;
    for (files) |file| {
        var ignore: std.ArrayList(Rule) = .empty;
        var gitignore: std.ArrayList(Rule) = .empty;
        const text = file[1];
        if (std.mem.startsWith(u8, text, ".ignore:")) {
            try parse(arena, text[".ignore:".len..], &ignore);
        } else {
            try parse(arena, text[".gitignore:".len..], &gitignore);
        }
        try frames.append(arena, .{ .base = file[0], .ignore = ignore.items, .gitignore = gitignore.items });
    }
    try std.testing.expectEqual(expected, decide(frames.items, path, is_dir));
}

test "ignore files double star forms" {
    const files = [_][2][]const u8{.{ "", ".gitignore:**/foo\nabc/**\na/**/b\nx**y\n" }};
    try expect_ignored(&files, "foo", false, true);
    try expect_ignored(&files, "p/q/foo", true, true);
    try expect_ignored(&files, "abc/d", false, true);
    try expect_ignored(&files, "abc/d/e", false, true);
    try expect_ignored(&files, "abc", true, null);
    try expect_ignored(&files, "a/b", false, true);
    try expect_ignored(&files, "a/x/y/b", false, true);
    try expect_ignored(&files, "a/xb", false, null);
    // Not a whole segment: acts like `*` and does not cross `/`.
    try expect_ignored(&files, "xzzy", false, true);
    try expect_ignored(&files, "x/y", false, null);
}

test "ignore files dot ignore overrides gitignore" {
    const files = [_][2][]const u8{
        .{ "", ".gitignore:.slim/deepwork/\n" },
        .{ "", ".ignore:!.slim/deepwork/\n!.slim/deepwork/**\n" },
    };
    try expect_ignored(&files, ".slim/deepwork", true, false);
    try expect_ignored(&files, ".slim/deepwork/a/b", false, false);
    // A shallower .ignore still beats a deeper .gitignore (ripgrep order).
    const nested = [_][2][]const u8{
        .{ "", ".ignore:!*.dat\n" },
        .{ "d", ".gitignore:*.dat\n" },
    };
    try expect_ignored(&nested, "d/x.dat", false, false);
}

test "ignore files comments escapes and character classes" {
    const files = [_][2][]const u8{.{ "", ".gitignore:# comment\n\n\\#hash\n\\!bang\nsp\\ \ntrail   \nfile[0-9]\nx[!a]\n" }};
    try expect_ignored(&files, "# comment", false, null);
    try expect_ignored(&files, "#hash", false, true);
    try expect_ignored(&files, "!bang", false, true);
    try expect_ignored(&files, "sp ", false, true);
    try expect_ignored(&files, "trail", false, true);
    try expect_ignored(&files, "file7", false, true);
    try expect_ignored(&files, "filex", false, null);
    try expect_ignored(&files, "xb", false, true);
    try expect_ignored(&files, "xa", false, null);
}

test "ignore files walk reports ignored directories whole and never descends" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "build/\n*.pyc\n!build/keep\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".ignore", .data = "!b.pyc\n" });
    try tmp.dir.createDirPath(io, "build/deep");
    try tmp.dir.writeFile(io, .{ .sub_path = "build/keep", .data = "" });
    try tmp.dir.createDirPath(io, "src/skipme");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.pyc", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/b.pyc", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/.gitignore", .data = "gen\n" });
    try tmp.dir.createDirPath(io, "src/gen/x");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/skipme/c.pyc", .data = "" });
    // A cache that ignores itself is reported whole, like Git's --directory.
    try tmp.dir.createDirPath(io, "cache/v");
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/.gitignore", .data = "*\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/v/data", .data = "" });
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/d.pyc", .data = "" });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const paths = try ignoredPaths(arena_state.allocator(), tmp.dir, .{ .max_depth = 16, .max_entries = 1000, .skip = &.{"src/skipme"} });
    const sorted = try arena_state.allocator().dupe([]const u8, paths);
    std.mem.sort([]const u8, sorted, {}, struct {
        fn less(_: void, l: []const u8, r: []const u8) bool {
            return std.mem.lessThan(u8, l, r);
        }
    }.less);
    try std.testing.expectEqual(@as(usize, 4), sorted.len);
    try std.testing.expectEqualStrings("build", sorted[0]);
    try std.testing.expectEqualStrings("cache", sorted[1]);
    try std.testing.expectEqualStrings("src/a.pyc", sorted[2]);
    try std.testing.expectEqualStrings("src/gen", sorted[3]);
    try std.testing.expectError(error.IgnoreWalkLimitExceeded, ignoredPaths(arena_state.allocator(), tmp.dir, .{ .max_depth = 0, .max_entries = 1000 }));
}

test "gitignore rules load root names globs and directory patterns" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = ".gitignore",
        .data = "# comment\r\n/root-only.txt\ncache\n*.tmp\nlogs/\nsrc/*.gen\ndeep/**/scratch?.txt\nfile[0-9].out\n\\#literal\n\\!literal\nspace\\ \ntrail   \n!keep.tmp\n",
    });

    var rules: Rules = .empty;
    defer rules.deinit(alloc);
    try rules.load(alloc, tmp.dir, ".");

    try std.testing.expect(rules.ignored("root-only.txt", false));
    try std.testing.expect(!rules.ignored("nested/root-only.txt", false));
    try std.testing.expect(rules.ignored("nested/cache", true));
    try std.testing.expect(rules.ignored("cache", false));
    try std.testing.expect(rules.ignored("nested/output.tmp", false));
    try std.testing.expect(!rules.ignored("nested/keep.tmp", false));
    try std.testing.expect(rules.ignored("nested/logs", true));
    try std.testing.expect(rules.ignored("nested/logs/output.txt", false));
    try std.testing.expect(!rules.ignored("logs", false));
    try std.testing.expect(rules.ignored("src/output.gen", false));
    try std.testing.expect(!rules.ignored("src/deep/output.gen", false));
    try std.testing.expect(rules.ignored("deep/scratch1.txt", false));
    try std.testing.expect(rules.ignored("deep/a/b/scratch2.txt", false));
    try std.testing.expect(!rules.ignored("deep/scratch12.txt", false));
    try std.testing.expect(rules.ignored("file7.out", false));
    try std.testing.expect(!rules.ignored("filex.out", false));
    try std.testing.expect(rules.ignored("#literal", false));
    try std.testing.expect(rules.ignored("!literal", false));
    try std.testing.expect(rules.ignored("space ", false));
    try std.testing.expect(rules.ignored("trail", false));
    try std.testing.expect(!rules.ignored("# comment", false));
}

test "gitignore rules scope nested files and restore sibling precedence" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.tmp\nsub/from-root.txt\n" });
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/.gitignore", .data = "!keep.tmp\n/local\n*.cache\n" });
    try tmp.dir.createDirPath(io, "sibling");
    try tmp.dir.writeFile(io, .{ .sub_path = "sibling/.gitignore", .data = "!other.tmp\n" });

    var rules: Rules = .empty;
    defer rules.deinit(alloc);
    try rules.load(alloc, tmp.dir, ".");
    const root_mark = rules.checkpoint();
    const sub = try tmp.dir.openDir(io, "sub", .{ .follow_symlinks = false });
    defer sub.close(io);
    try rules.load(alloc, sub, "sub");

    try std.testing.expect(!rules.ignored("sub/keep.tmp", false));
    try std.testing.expect(rules.ignored("sub/other.tmp", false));
    try std.testing.expect(rules.ignored("sub/from-root.txt", false));
    try std.testing.expect(rules.ignored("sub/local", false));
    try std.testing.expect(!rules.ignored("sub/deep/local", false));
    try std.testing.expect(rules.ignored("sub/deep/data.cache", false));
    try std.testing.expect(!rules.ignored("sibling/data.cache", false));
    try std.testing.expect(!rules.ignored("submarine/data.cache", false));
    try std.testing.expect(rules.ignored("keep.tmp", false));

    rules.restore(root_mark);
    try std.testing.expectEqual(root_mark, rules.checkpoint());
    try std.testing.expect(rules.ignored("sub/keep.tmp", false));
    try std.testing.expect(!rules.ignored("sub/local", false));
    const sibling = try tmp.dir.openDir(io, "sibling", .{ .follow_symlinks = false });
    defer sibling.close(io);
    try rules.load(alloc, sibling, "sibling");
    try std.testing.expect(!rules.ignored("sibling/other.tmp", false));
    try std.testing.expect(rules.ignored("sub/other.tmp", false));
    rules.restore(0);
    try std.testing.expect(!rules.ignored("sub/other.tmp", false));
}

test "gitignore rules require excluded parents to be reopened before negation" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = ".gitignore",
        .data = "blocked/\n!blocked/keep.txt\nopen/*\n!open/keep/\nopen/keep/*\n!open/keep/keep.txt\n*.log\n!keep.log\nkeep.log\n",
    });

    var rules: Rules = .empty;
    defer rules.deinit(alloc);
    try rules.load(alloc, tmp.dir, ".");
    try std.testing.expect(rules.ignored("blocked", true));
    try std.testing.expect(rules.ignored("blocked/keep.txt", false));
    try std.testing.expect(!rules.ignored("open", true));
    try std.testing.expect(rules.ignored("open/drop", true));
    try std.testing.expect(!rules.ignored("open/keep", true));
    try std.testing.expect(!rules.ignored("open/keep/keep.txt", false));
    try std.testing.expect(rules.ignored("open/keep/drop.txt", false));
    try std.testing.expect(rules.ignored("keep.log", false));
    try std.testing.expect(!rules.ignored(".", true));
}

test "gitignore rules skip absent empty and non-regular rule files" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rules: Rules = .empty;
    defer rules.deinit(alloc);

    try rules.load(alloc, tmp.dir, ".");
    try std.testing.expectEqual(@as(usize, 0), rules.checkpoint());
    try tmp.dir.createDir(io, ".gitignore", .default_dir);
    try rules.load(alloc, tmp.dir, ".");
    try std.testing.expectEqual(@as(usize, 0), rules.checkpoint());
    try tmp.dir.deleteDir(io, ".gitignore");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "# no rules\n\n" });
    try rules.load(alloc, tmp.dir, ".");
    try std.testing.expectEqual(@as(usize, 0), rules.checkpoint());
}

test "gitignore rules never follow a symlinked ignore file outside its directory" {
    if (comptime @import("builtin").os.tag == .windows) return test_tier.skip(.platform_unsupported, "symlink fixtures require POSIX support");
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "workspace", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "external-rules", .data = "secret\n" });
    try tmp.dir.symLink(io, "../external-rules", "workspace/.gitignore", .{});
    const workspace = try tmp.dir.openDir(io, "workspace", .{ .follow_symlinks = false });
    defer workspace.close(io);

    var rules: Rules = .empty;
    defer rules.deinit(alloc);
    try rules.load(alloc, workspace, ".");
    try std.testing.expectEqual(@as(usize, 0), rules.checkpoint());
    try std.testing.expect(!rules.ignored("secret", false));
}

test "gitignore rules bound file size without changing loaded rules" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "kept-rule\n" });
    var rules: Rules = .empty;
    defer rules.deinit(alloc);
    try rules.load(alloc, tmp.dir, ".");
    const mark = rules.checkpoint();
    const oversized = try alloc.alloc(u8, max_gitignore_file_bytes + 1);
    defer alloc.free(oversized);
    @memset(oversized, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = oversized });

    try std.testing.expectError(error.IgnoreFileTooLarge, rules.load(alloc, tmp.dir, "."));
    try std.testing.expectEqual(mark, rules.checkpoint());
    try std.testing.expect(rules.ignored("kept-rule", false));
}
