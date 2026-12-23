const std = @import("std");
const git_context = @import("git_context.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;
const ConversationLanguage = types.ConversationLanguage;

pub const Workflow = enum {
    pull_request,
    issue,
};

pub fn buildPrompt(alloc: Allocator, workflow: Workflow, language: ConversationLanguage, context: []const u8) ![]u8 {
    const snapshot = try git_context.snapshot(alloc);
    defer snapshot.deinit(alloc);
    return buildPromptFromSnapshot(alloc, workflow, language, context, snapshot.in_git_repo, snapshot.text);
}

fn buildPromptFromSnapshot(alloc: Allocator, workflow: Workflow, language: ConversationLanguage, context: []const u8, in_git_repo: bool, snapshot_text: []const u8) ![]u8 {
    _ = language;
    const trimmed = std.mem.trim(u8, context, " \t\r\n");
    if (workflow == .pull_request and !in_git_repo) return error.NotGitRepository;
    return switch (workflow) {
        .pull_request => buildPullRequestPrompt(alloc, trimmed, snapshot_text),
        .issue => buildIssuePrompt(alloc, trimmed, snapshot_text),
    };
}

fn buildPullRequestPrompt(alloc: Allocator, context: []const u8, snapshot_text: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;

    try writer.writeAll("Draft a GitHub pull request for the current branch. Reply in the same natural language as the current session. ");
    if (context.len > 0) try writer.print("Additional context: {s}. ", .{context});
    try writer.print("Use this prepared git snapshot first and avoid shell commands unless they are truly necessary:\n\n{s}\n\nIf you need more context, read relevant files. Return only: Title, blank line, then a GitHub-flavored Markdown body. Follow explicit user instructions and any repository PR template or written PR rules. Otherwise match a dominant format in the recent commit titles. If there is none, write a short imperative title without a type prefix and use sections '## Summary' and '## Testing'. ", .{snapshot_text});
    try writer.writeAll("Do not create the PR with gh or publish anything unless I explicitly ask you to.");
    return out.toOwnedSlice();
}

fn buildIssuePrompt(alloc: Allocator, context: []const u8, snapshot_text: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "Draft a GitHub issue from the current context. Reply in the same natural language as the current session. {s}{s}{s}Use this prepared git snapshot first and avoid shell commands unless they are truly necessary:\n\n{s}\n\nIf you need more context, inspect relevant files, errors, or logs. Return only: Title, blank line, then a GitHub-flavored Markdown body with sections '## Summary', '## Steps to Reproduce', '## Expected', and '## Actual'. Do not create the issue with gh or publish anything unless I explicitly ask you to.", .{
        if (context.len > 0) "Additional context: " else "",
        context,
        if (context.len > 0) ". " else "",
        snapshot_text,
    });
}

test "pull request prompt requires a git repository" {
    try std.testing.expectError(error.NotGitRepository, buildPromptFromSnapshot(std.testing.allocator, .pull_request, ConversationLanguage.default(), "", false, "Git snapshot\nBranch: unavailable\n"));
}
