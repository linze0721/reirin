const std = @import("std");
const io_mod = @import("../shared/io.zig");

/// Match the dominant commit format, with an imperative fallback.
pub const prompt =
    \\# Git style
    \\
    \\- Read the last commits in `git log` first. When most share one format, follow it exactly. Check prefixes, case, length, body habits, and trailers. Refine only what that format leaves open. Use imperative mood and a specific subject. Add a body when the reason is not visible. With no dominant format, use the imperative rules below.
    \\
    \\- Write one imperative sentence for the commit subject. Use repository terms and no type prefix. Keep it under 72 characters.
    \\- Add a body only when the diff does not show the reason. Make one commit per requested change.
    \\- Give the PR a short imperative title. Use body sections Summary and Testing.
;

/// Returns true when `workspace_root` (or any ancestor directory) contains a `.git` file or directory.
pub fn hasGitRepo(workspace_root: []const u8) bool {
    return hasGitRepoWithin(workspace_root, null);
}

fn hasGitRepoWithin(workspace_root: []const u8, stop_at: ?[]const u8) bool {
    if (workspace_root.len == 0) return false;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var current: ?[]const u8 = workspace_root;
    while (current) |dir_path| {
        if (stop_at) |boundary| {
            if (std.mem.eql(u8, dir_path, boundary)) break;
        }
        const trimmed = std.mem.trimEnd(u8, dir_path, "/\\");
        const candidate = if (trimmed.len == 0)
            "/.git"
        else
            std.fmt.bufPrint(&path_buf, "{s}/.git", .{trimmed}) catch return false;
        if (std.Io.Dir.cwd().statFile(io_mod.getIo(), candidate, .{ .follow_symlinks = false })) |stat| {
            if (stat.kind == .directory or stat.kind == .file) return true;
        } else |_| {}
        const parent = std.fs.path.dirname(dir_path) orelse break;
        if (std.mem.eql(u8, parent, dir_path)) break;
        current = parent;
    }
    return false;
}

/// Returns `prompt` only when `workspace_root` is inside a git repository.
pub fn promptForWorkspace(workspace_root: []const u8) []const u8 {
    return if (hasGitRepo(workspace_root)) prompt else "";
}

/// Gates the built-in default `git_style.prompt` on `.git` presence while
/// preserving explicit custom/test overrides untouched.
pub fn effectivePrompt(configured: []const u8, workspace_root: []const u8) []const u8 {
    if (configured.len == 0) return "";
    if (std.mem.eql(u8, configured, prompt)) return promptForWorkspace(workspace_root);
    return configured;
}

test "git_style gates built-in prompt on .git presence and preserves custom overrides" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "no-git/sub");
    try tmp.dir.createDirPath(io_mod.getIo(), "with-git/.git");
    try tmp.dir.createDirPath(io_mod.getIo(), "with-git/nested");
    try tmp.dir.createDirPath(io_mod.getIo(), "with-worktree/nested");
    {
        var gitfile = try tmp.dir.createFile(io_mod.getIo(), "with-worktree/.git", .{});
        defer gitfile.close(io_mod.getIo());
        try gitfile.writeStreamingAll(io_mod.getIo(), "gitdir: ../.git/worktrees/wt\n");
    }

    const tmp_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_root);
    const no_git = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "no-git/sub");
    defer alloc.free(no_git);
    const with_git = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "with-git/nested");
    defer alloc.free(with_git);
    const with_worktree = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "with-worktree/nested");
    defer alloc.free(with_worktree);

    // Bounded walk stops before tmp_root so the host repo's `.git` above
    // `.zig-cache/tmp` does not mask the fixture's negative case.
    try std.testing.expect(!hasGitRepoWithin(no_git, tmp_root));
    try std.testing.expect(hasGitRepoWithin(with_git, tmp_root));
    try std.testing.expect(hasGitRepoWithin(with_worktree, tmp_root));

    // Unbounded public API on a non-git root path and empty workspace.
    const outside_git = "/nonexistent-reirin-git-style-no-git/sub";
    try std.testing.expect(!hasGitRepo(""));
    try std.testing.expect(!hasGitRepo(outside_git));
    try std.testing.expectEqualStrings("", promptForWorkspace(outside_git));
    try std.testing.expectEqualStrings("", effectivePrompt(prompt, outside_git));
    try std.testing.expectEqualStrings("custom style", effectivePrompt("custom style", outside_git));
    try std.testing.expectEqualStrings("", effectivePrompt("", with_git));

    try std.testing.expect(hasGitRepo(with_git));
    try std.testing.expectEqualStrings(prompt, promptForWorkspace(with_git));
    try std.testing.expectEqualStrings(prompt, effectivePrompt(prompt, with_git));
    try std.testing.expectEqualStrings("custom style", effectivePrompt("custom style", with_git));
}
