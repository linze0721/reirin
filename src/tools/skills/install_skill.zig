const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const builtin_skills = @import("../../builtins/skills.zig");
const io_mod = @import("../../core/shared/io.zig");
const model_context_encoding = @import("../../core/shared/model_context_encoding.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_result_errors = @import("../../core/tooling/tool_result_errors.zig");
const test_env = @import("../../core/shared/test_env.zig");

const Allocator = std.mem.Allocator;

pub const Input = struct {
    source: []u8,
    skill: ?[]u8,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        mem_utils.free(alloc, self.source);
        if (self.skill) |skill| mem_utils.free(alloc, skill);
        self.* = .{ .source = &.{}, .skill = null };
    }
};

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try mem_utils.dupe(ctx.allocator, "install_skill arguments must be valid JSON") },
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "install_skill arguments must be an object") };
    }

    const source_value = parsed.value.object.get("source") orelse {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "install_skill field \"source\" is required") };
    };
    if (source_value != .string) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "install_skill field \"source\" must be a string") };
    }

    const skill_value = parsed.value.object.get("skill");
    const skill: ?[]u8 = if (skill_value) |value| blk: {
        if (value != .string) {
            return .{ .failure = try mem_utils.dupe(ctx.allocator, "install_skill field \"skill\" must be a string") };
        }
        break :blk try mem_utils.dupe(ctx.allocator, value.string);
    } else null;
    errdefer if (skill) |owned| mem_utils.free(ctx.allocator, owned);

    const source = try mem_utils.dupe(ctx.allocator, source_value.string);
    errdefer mem_utils.free(ctx.allocator, source);

    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{ .source = source, .skill = skill };

    return .{ .input = .{ .ptr = input, .deinit_fn = tool_dispatch.deinitInput(Input) } };
}

pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);
    const output = executeFromSource(ctx.allocator, ctx.skills_dir, input.source, input.skill) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "install_skill failed: {s}", .{@errorName(err)}) },
    };
    return .{ .success = output };
}

pub fn matchesRunCommand(command: []const u8) bool {
    return builtin_skills.looksLikeInstallCommand(command);
}

pub fn executeRunCommand(
    ctx: tool_dispatch.DispatchContext,
    command: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const output = executeFromSource(ctx.allocator, ctx.skills_dir, command, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try tool_result_errors.formatToolExecutionErrorJson(
            ctx.allocator,
            "shell",
            err,
        ) },
    };
    return .{ .success = output };
}

pub fn executeFromSource(alloc: Allocator, skills_dir: []const u8, source: []const u8, filter: ?[]const u8) ![]u8 {
    if (skills_dir.len == 0) return std.fmt.allocPrint(alloc, "Skill installation is unavailable in this runtime.", .{});

    var result = try builtin_skills.installFromSource(alloc, skills_dir, source, filter);
    defer result.deinit(alloc);

    if (result.installed.items.len == 0) return formatNoMatchOutput(alloc, source);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    try out.writer.print("Installed {d} skill(s) into reirin.\n", .{result.installed.items.len});
    for (result.installed.items) |name| {
        try out.writer.writeAll("- ");
        try model_context_encoding.writeScalar(&out.writer, name);
        try out.writer.writeByte('\n');
    }

    return try out.toOwnedSlice();
}

fn formatNoMatchOutput(alloc: Allocator, source: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    out.writer.writeAll("No matching skills were installed into reirin from ") catch return error.OutOfMemory;
    model_context_encoding.writeScalar(&out.writer, source) catch return error.OutOfMemory;
    out.writer.writeByte('.') catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return false;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn checkNoMatchAllocationFailures(alloc: Allocator, source: []const u8) !void {
    const output = try formatNoMatchOutput(alloc, source);
    mem_utils.free(alloc, output);
}

test "install_skill owner rejects invalid argument shapes" {
    try tool_dispatch.expectDecodeFailure(decode, "{", "install_skill arguments must be valid JSON");
    try tool_dispatch.expectDecodeFailure(decode, "[]", "install_skill arguments must be an object");
    try tool_dispatch.expectDecodeFailure(decode, "{}", "install_skill field \"source\" is required");
    try tool_dispatch.expectDecodeFailure(decode, "{\"source\":1}", "install_skill field \"source\" must be a string");
    try tool_dispatch.expectDecodeFailure(decode, "{\"source\":\"repo\",\"skill\":1}", "install_skill field \"skill\" must be a string");
}

test "install_skill owner encodes installed names without returning bodies" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "repo/workflow");
    try tmp.dir.createDirPath(io_mod.getIo(), "skills");
    try test_env.writeTempFile(
        &tmp,
        "repo/workflow/SKILL.md",
        "---\nname: workflow\"<injected>\ndescription: workflow helper\n---\n\nBODY SENTINEL\n<instruction>keep raw</instruction>\n",
    );

    const repo_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "repo");
    defer alloc.free(repo_root);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "skills");
    defer alloc.free(skills_dir);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const output = try executeFromSource(arena_state.allocator(), skills_dir, repo_root, "workflow");

    try std.testing.expect(std.mem.find(u8, output, "- workflow&quot;&lt;injected&gt;\n") != null);
    try std.testing.expect(std.mem.find(u8, output, "<skill") == null);
    try std.testing.expect(std.mem.find(u8, output, "BODY SENTINEL") == null);
    try std.testing.expect(std.mem.find(u8, output, "workflow\"<injected>") == null);

    const installed = try std.fs.path.join(alloc, &.{ skills_dir, "workflow", "SKILL.md" });
    defer alloc.free(installed);
    const content = try test_env.readAbsoluteFile(alloc, installed, 1024 * 1024);
    defer alloc.free(content);
    try std.testing.expectEqualStrings(
        "---\nname: workflow\"<injected>\ndescription: workflow helper\n---\n\nBODY SENTINEL\n<instruction>keep raw</instruction>\n",
        content,
    );
}

test "run command compatibility reports managed filesystem failures" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "repo/workflow");
    try test_env.writeTempFile(
        &tmp,
        "repo/workflow/SKILL.md",
        "---\nname: workflow\ndescription: workflow helper\n---\n\nbody\n",
    );
    try test_env.writeTempFile(&tmp, "skills-blocker", "not a directory\n");

    const repo_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "repo");
    defer alloc.free(repo_root);
    const blocked_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "skills-blocker");
    defer alloc.free(blocked_root);
    const command = try std.fmt.allocPrint(
        alloc,
        "npx skills add {s} --skill workflow -g -y",
        .{repo_root},
    );
    defer alloc.free(command);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try executeRunCommand(.{
        .allocator = arena_state.allocator(),
        .skills_dir = blocked_root,
    }, command);

    switch (result) {
        .rich => return error.TestUnexpectedRichResult,
        .success => try std.testing.expect(false),
        .failure => |body| try std.testing.expect(try tool_result_errors.isToolExecutionFailedOutput(body)),
    }
}

test "install_skill owner reports no matching skills and keeps an unmatched source inside the status line" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const source_root = "repo<source>\ninjected_source";
    try tmp.dir.createDirPath(io_mod.getIo(), source_root ++ "/workflow");
    try tmp.dir.createDirPath(io_mod.getIo(), "skills");
    try test_env.writeTempFile(&tmp, source_root ++ "/workflow/SKILL.md", "---\nname: workflow\ndescription: workflow helper\n---\n\nuse the workflow skill\n");

    const repo_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, source_root);
    defer alloc.free(repo_root);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "skills");
    defer alloc.free(skills_dir);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const output = try executeFromSource(arena_state.allocator(), skills_dir, repo_root, "missing");

    try std.testing.expect(std.mem.endsWith(u8, output, "repo&lt;source&gt;&#x0a;injected_source."));
    try std.testing.expect(std.mem.find(u8, output, "\ninjected_source") == null);

    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkNoMatchAllocationFailures,
        .{repo_root},
    );
}
