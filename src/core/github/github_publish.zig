const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

const Workflow = @import("github_workflows.zig").Workflow;

pub const Draft = struct {
    title: []u8,
    body: []u8,

    pub fn deinit(self: Draft, alloc: Allocator) void {
        mem_utils.free(alloc, self.title);
        mem_utils.free(alloc, self.body);
    }
};

const PublishResult = struct {
    ok: bool,
    text: []u8,

    pub fn deinit(self: PublishResult, alloc: Allocator) void {
        mem_utils.free(alloc, self.text);
    }
};

pub fn parseDraft(alloc: Allocator, text: []const u8) !Draft {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidGithubDraft;

    const first_break = std.mem.findScalar(u8, trimmed, '\n') orelse {
        const title = try mem_utils.dupe(alloc, trimmed);
        errdefer mem_utils.free(alloc, title);
        const body = try mem_utils.dupe(alloc, "");
        return .{
            .title = title,
            .body = body,
        };
    };

    const title_slice = std.mem.trim(u8, trimmed[0..first_break], " \t\r\n");

    const body_slice = std.mem.trimStart(u8, trimmed[first_break + 1 ..], " \t\r\n");
    const title = try mem_utils.dupe(alloc, title_slice);
    errdefer mem_utils.free(alloc, title);
    const body = try mem_utils.dupe(alloc, body_slice);
    return .{
        .title = title,
        .body = body,
    };
}

pub fn publish(alloc: Allocator, workflow: Workflow, draft: Draft) !PublishResult {
    var argv = try buildPublishArgv(alloc, workflow, draft.title, draft.body);
    defer argv.deinit(alloc);

    const result = std.process.run(alloc, io_mod.getIo(), .{ .argv = argv.items }) catch |err| switch (err) {
        error.FileNotFound => return .{ .ok = false, .text = try mem_utils.dupe(alloc, "gh CLI not found in PATH") },
        else => return err,
    };
    return publishResultFromProcess(alloc, result);
}

fn buildPublishArgv(alloc: Allocator, workflow: Workflow, title: []const u8, body: []const u8) !std.ArrayList([]const u8) {
    var argv = std.ArrayList([]const u8).empty;
    errdefer argv.deinit(alloc);

    try argv.append(alloc, "gh");
    try argv.append(alloc, switch (workflow) {
        .pull_request => "pr",
        .issue => "issue",
    });
    try argv.append(alloc, "create");
    try argv.append(alloc, "--title");
    try argv.append(alloc, title);
    try argv.append(alloc, "--body");
    try argv.append(alloc, body);
    return argv;
}

fn publishResultFromProcess(alloc: Allocator, result: std.process.RunResult) !PublishResult {
    defer mem_utils.free(alloc, result.stderr);

    if (result.term.exited != 0) {
        defer mem_utils.free(alloc, result.stdout);
        const stderr_trimmed = std.mem.trim(u8, result.stderr, " \t\r\n");
        if (stderr_trimmed.len > 0) {
            return .{ .ok = false, .text = try mem_utils.dupe(alloc, stderr_trimmed) };
        }
        return .{ .ok = false, .text = try mem_utils.dupe(alloc, "gh command failed") };
    }

    const stdout_trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (stdout_trimmed.len == 0) {
        mem_utils.free(alloc, result.stdout);
        return .{ .ok = true, .text = try mem_utils.dupe(alloc, "created successfully") };
    }
    if (stdout_trimmed.len == result.stdout.len) {
        return .{ .ok = true, .text = result.stdout };
    }

    const text = mem_utils.dupe(alloc, stdout_trimmed) catch |err| {
        mem_utils.free(alloc, result.stdout);
        return err;
    };
    mem_utils.free(alloc, result.stdout);
    return .{ .ok = true, .text = text };
}

test "parse draft rejects empty input and preserves trimmed title and markdown body" {
    for ([_][]const u8{ "", " \n\t " }) |text| {
        try std.testing.expectError(error.InvalidGithubDraft, parseDraft(std.testing.allocator, text));
    }
    const cases = [_]struct { input: []const u8, title: []const u8, body: []const u8 }{
        .{ .input = "Title only", .title = "Title only", .body = "" },
        .{ .input = " \r\n  Title with space  \r\n\r\n  - one\r\n  - two\r\n\n", .title = "Title with space", .body = "- one\r\n  - two" },
    };
    for (cases) |case| {
        const draft = try parseDraft(std.testing.allocator, case.input);
        defer draft.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.title, draft.title);
        try std.testing.expectEqualStrings(case.body, draft.body);
    }
}

test "publish process results preserve failure details and trim successful output" {
    const cases = [_]struct { code: u8, stdout: []const u8, stderr: []const u8, ok: bool, text: []const u8, transfers_stdout: bool = false }{
        .{ .code = 1, .stdout = "ignored", .stderr = " \nfailed to create\n ", .ok = false, .text = "failed to create" },
        .{ .code = 1, .stdout = "ignored", .stderr = " \t\n", .ok = false, .text = "gh command failed" },
        .{ .code = 0, .stdout = " \nhttps://github.com/owner/reirin/pull/1\n ", .stderr = "", .ok = true, .text = "https://github.com/owner/reirin/pull/1" },
        .{ .code = 0, .stdout = "https://github.com/owner/reirin/issues/2", .stderr = "", .ok = true, .text = "https://github.com/owner/reirin/issues/2", .transfers_stdout = true },
        .{ .code = 0, .stdout = " \n", .stderr = "", .ok = true, .text = "created successfully" },
    };
    for (cases) |case| {
        const stdout = try std.testing.allocator.dupe(u8, case.stdout);
        const stderr = try std.testing.allocator.dupe(u8, case.stderr);
        const result = try publishResultFromProcess(std.testing.allocator, .{
            .term = .{ .exited = case.code },
            .stdout = stdout,
            .stderr = stderr,
        });
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.ok, result.ok);
        try std.testing.expectEqualStrings(case.text, result.text);
        if (case.transfers_stdout) try std.testing.expect(result.text.ptr == stdout.ptr);
    }
}
