const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const builtin_skills = @import("../../builtins/skills.zig");
const skill_invocation = @import("../../core/skills/skill_invocation.zig");
const skill_runtime = @import("../../core/skills/skill_runtime.zig");
const skill_contract = @import("../../core/skills/skill_contract.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const io_mod = @import("../../core/shared/io.zig");

const Allocator = std.mem.Allocator;

pub const Input = struct {
    location: []u8,
    resource: ?[]u8 = null,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        mem_utils.free(alloc, self.location);
        if (self.resource) |resource| mem_utils.free(alloc, resource);
        self.* = .{ .location = &.{} };
    }
};

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try mem_utils.dupe(ctx.allocator, "skill arguments must be valid JSON") },
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "skill arguments must be an object") };
    }

    const location_value = parsed.value.object.get("location") orelse {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "skill requires an advertised location") };
    };
    if (location_value != .string) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "skill field \"location\" must be a string") };
    }
    const resource_value = parsed.value.object.get("resource");
    if (resource_value) |value| {
        if (value != .string) {
            return .{ .failure = try mem_utils.dupe(ctx.allocator, "skill field \"resource\" must be a string") };
        }
    }

    const location = try mem_utils.dupe(ctx.allocator, location_value.string);
    errdefer mem_utils.free(ctx.allocator, location);
    const resource = if (resource_value) |value| try mem_utils.dupe(ctx.allocator, value.string) else null;
    errdefer if (resource) |value| mem_utils.free(ctx.allocator, value);

    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{ .location = location, .resource = resource };

    return .{ .input = .{ .ptr = input, .deinit_fn = tool_dispatch.deinitInput(Input) } };
}

pub fn presentation(args: std.json.ObjectMap) ?tool_dispatch.CallPresentation {
    const resource = skill_contract.resource_path_or_main(if (args.get("resource")) |value| resource: {
        if (value != .string) return null;
        break :resource value.string;
    } else null);
    if (std.mem.eql(u8, resource, "SKILL.md")) return null;
    return .{
        .activity_kind = .read,
        .action_label = "Reading skill resource",
        .completed_action_label = "Read skill resource",
        .label_arg_kind = .resource,
        .label_arg_default = "SKILL.md",
    };
}

pub fn prepare(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!skill_contract.CallPreparation {
    const decoded = try decode(ctx, args_json);
    const input = switch (decoded) {
        .failure => |reason| return .{ .failure = .{ .model_output = reason } },
        .input => |value| value,
    };
    defer input.deinit(ctx.allocator);
    return prepareInput(ctx, input.as(Input)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return error.Cancelled,
        else => return .{ .failure = .{ .model_output = try std.fmt.allocPrint(ctx.allocator, "skill failed: {s}. Refresh available skills and retry with an exact advertised location.", .{@errorName(err)}) } },
    };
}

fn prepareInput(ctx: tool_dispatch.DispatchContext, input: *const Input) !skill_contract.CallPreparation {
    const preparation = try resolveInput(ctx, input);
    errdefer skill_invocation.freeCallPreparation(ctx.allocator, preparation);
    const references: skill_runtime.ExplicitSkillReferences = .{ .banned_names = ctx.banned_skill_names };
    if (preparation == .selected and references.isBanned(preparation.selected.skill.name)) {
        const output = try disallowedOutput(ctx.allocator, preparation.selected.skill.name);
        skill_invocation.freeCallPreparation(ctx.allocator, preparation);
        return .{ .failure = output };
    }
    return preparation;
}

fn disallowedOutput(alloc: Allocator, name: []const u8) !skill_contract.ExecuteOutput {
    return .{ .model_output = try std.fmt.allocPrint(alloc, "user disallowed skill {s} for this request", .{name}) };
}

fn resolveInput(ctx: tool_dispatch.DispatchContext, input: *const Input) !skill_contract.CallPreparation {
    if (ctx.cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
    const locations = if (ctx.skill_locations) |value| value.* else skill_contract.Locations{};
    const location = try locations.resolve(ctx.allocator, input.location);
    defer mem_utils.free(ctx.allocator, location);
    const catalog: skill_invocation.Catalog = .{ .skills = locations.skills, .diagnostics = locations.diagnostics };
    for (locations.skills) |skill| {
        if (!std.mem.eql(u8, skill.path, location)) continue;
        return skill_invocation.prepareIdentity(ctx.allocator, catalog, null, location, ctx.max_tool_result_bytes, ctx.telemetry_ctx);
    }
    if (std.mem.startsWith(u8, input.location, "skill:")) {
        return skill_invocation.prepareIdentity(ctx.allocator, catalog, null, location, ctx.max_tool_result_bytes, ctx.telemetry_ctx);
    }
    var discovery = try builtin_skills.loadVisibleSkillsForTool(ctx.allocator, ctx.workspace_root, ctx.skills_dir);
    defer discovery.deinit(ctx.allocator);
    skill_runtime.traceDiagnostics("skill_tool", discovery.diagnostics, ctx.telemetry_ctx);
    return skill_invocation.prepareIdentity(ctx.allocator, .{ .skills = discovery.skills, .diagnostics = discovery.diagnostics }, null, location, ctx.max_tool_result_bytes, ctx.telemetry_ctx);
}

pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);
    const result = loadInput(ctx, input) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return error.Cancelled,
        else => return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "skill failed: {s}", .{@errorName(err)}) },
    };
    errdefer skill_invocation.freeExecuteResult(ctx.allocator, result);
    if (result.contextNotice()) |notice| try tool_dispatch.reportContextNotice(ctx, notice);
    if (result.discoveryNotice()) |notice| try tool_dispatch.reportSkillDiscoveryNotice(ctx, notice);
    if (result == .loaded and result.loaded.complete) {
        if (ctx.model_content_kind_sink) |kind| kind.* = .complete_skill;
    }
    return switch (result) {
        .failure => .{ .failure = skill_invocation.takeModelOutput(ctx.allocator, result) },
        .loaded => .{ .success = skill_invocation.takeModelOutput(ctx.allocator, result) },
    };
}

fn loadInput(ctx: tool_dispatch.DispatchContext, input: *const Input) !skill_invocation.ExecuteResult {
    if (ctx.cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
    if (ctx.resolved_skill) |skill| return loadSelected(ctx, input, skill.*);
    const preparation = try prepareInput(ctx, input);
    return switch (preparation) {
        .failure => |output| .{ .failure = output },
        .selected => |skill| selected: {
            defer skill_invocation.freeCallPreparation(ctx.allocator, preparation);
            break :selected try loadSelected(ctx, input, skill);
        },
    };
}

fn loadSelected(ctx: tool_dispatch.DispatchContext, input: *const Input, prepared: skill_contract.PreparedSkill) !skill_invocation.ExecuteResult {
    const skill = prepared.skill;
    const references: skill_runtime.ExplicitSkillReferences = .{ .banned_names = ctx.banned_skill_names };
    if (references.isBanned(skill.name)) return .{ .failure = try disallowedOutput(ctx.allocator, skill.name) };
    const catalog: skill_invocation.Catalog = .{ .skills = &.{skill}, .diagnostics = prepared.diagnostics };
    return skill_invocation.loadWholeByLocation(ctx.allocator, catalog, skill.path, input.resource, ctx.context_limits, ctx.max_tool_result_bytes, ctx.cancel_flag, ctx.telemetry_ctx);
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return false;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

test "skill tool refuses banned resolved identities and allows the next request" {
    const alloc = std.testing.allocator;
    var home: @import("../../core/shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "skills/different-directory");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "skills/different-directory/SKILL.md", .data = "---\nname: workflow\ndescription: test skill\n---\nALLOWED_NEXT_REQUEST_BODY\n" });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "skills/different-directory/reference.md", .data = "prefix\nALLOWED_NEXT_REQUEST_RESOURCE\n" });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "skills");
    defer alloc.free(skills_dir);
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "skills/different-directory");
    defer alloc.free(path);
    const skills = [_]skill_contract.Skill{.{ .name = "workflow", .description = "test skill", .path = path, .source = .global_reirin }};
    const locations: skill_contract.Locations = .{ .namespace = 7, .roots = &.{skills_dir}, .skills = &skills };
    const selected: skill_contract.PreparedSkill = .{ .skill = skills[0] };
    const Case = struct { location: []const u8, resource: ?[]const u8 = null };
    for ([_]Case{
        .{ .location = path },
        .{ .location = "skill:0000000000000007:0/different-directory" },
        .{ .location = path, .resource = "reference.md" },
    }) |case| {
        const args = try std.json.Stringify.valueAlloc(alloc, case, .{ .emit_null_optional_fields = false });
        defer alloc.free(args);
        var ctx: tool_dispatch.DispatchContext = .{
            .allocator = alloc,
            .workspace_root = root,
            .skills_dir = skills_dir,
            .skill_locations = &locations,
            .banned_skill_names = &.{"WORKFLOW"},
        };
        const preparation = try prepare(ctx, args);
        defer skill_invocation.freeCallPreparation(alloc, preparation);
        try std.testing.expect(preparation == .failure);
        try std.testing.expectEqualStrings("user disallowed skill workflow for this request", preparation.failure.model_output);
        const decoded = try decode(ctx, args);
        const input = decoded.input;
        defer input.deinit(alloc);
        for ([_]bool{ false, true }) |bound| {
            ctx.banned_skill_names = &.{"WORKFLOW"};
            ctx.resolved_skill = if (bound) &selected else null;
            const refused = try call(ctx, input);
            defer refused.deinit(alloc);
            try std.testing.expect(refused == .failure);
            try std.testing.expectEqualStrings("user disallowed skill workflow for this request", refused.failure);
            ctx.banned_skill_names = &.{};
            const allowed = try call(ctx, input);
            defer allowed.deinit(alloc);
            try std.testing.expect(allowed == .success);
            try std.testing.expect(std.mem.find(u8, allowed.success, "ALLOWED_NEXT_REQUEST_") != null);
        }
    }
}

test "skill preparation binds retained aliases and canonical paths before reading" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "skills/workflow");
    var file = try tmp.dir.createFile(io_mod.getIo(), "skills/workflow/SKILL.md", .{});
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), "---\nname: renamed\n---\nREPLACEMENT BODY\n");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "skills");
    defer alloc.free(skills_dir);
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "skills/workflow");
    defer alloc.free(path);
    const skills = [_]skill_contract.Skill{.{ .name = "original", .description = "", .path = path, .source = .global_reirin }};
    const diagnostics = [_]skill_contract.SkillDiagnostic{.{ .path = "/malformed", .source = .global_reirin, .scope = .candidate, .cause = .{ .invalid_metadata = .missing_name } }};
    const locations: skill_contract.Locations = .{ .namespace = 7, .roots = &.{skills_dir}, .skills = &skills, .diagnostics = &diagnostics };
    for ([_][]const u8{ "skill:0000000000000007:0/workflow", path }) |location| {
        const args = try std.json.Stringify.valueAlloc(alloc, .{ .location = location }, .{});
        defer alloc.free(args);
        var ctx: tool_dispatch.DispatchContext = .{ .allocator = alloc, .workspace_root = root, .skills_dir = skills_dir, .skill_locations = &locations };
        const preparation = try prepare(ctx, args);
        defer skill_invocation.freeCallPreparation(alloc, preparation);
        const selected = switch (preparation) {
            .selected => |value| value,
            .failure => return error.UnexpectedSkillPreparationFailure,
        };
        try std.testing.expectEqualStrings("original", selected.skill.name);
        try std.testing.expectEqual(@as(usize, 1), selected.diagnostics.len);
        ctx.resolved_skill = &selected;
        const decoded = try decode(ctx, args);
        defer decoded.input.deinit(alloc);
        const result = try loadInput(ctx, decoded.input.as(Input));
        defer skill_invocation.freeExecuteResult(alloc, result);
        try std.testing.expect(result == .failure);
        try std.testing.expect(std.mem.find(u8, result.modelOutput(), "REPLACEMENT BODY") == null);
        ctx.resolved_skill = null;
        const direct = try loadInput(ctx, decoded.input.as(Input));
        defer skill_invocation.freeExecuteResult(alloc, direct);
        try std.testing.expect(direct == .failure);
        try std.testing.expect(std.mem.find(u8, direct.modelOutput(), "REPLACEMENT BODY") == null);
    }
    const stale = try prepare(.{ .allocator = alloc, .skill_locations = &locations }, "{\"location\":\"skill:0000000000000006:0/workflow\"}");
    defer skill_invocation.freeCallPreparation(alloc, stale);
    try std.testing.expect(std.mem.find(u8, stale.failure.model_output, "StaleSkillLocation") != null);
}

test "skill preparation discovers canonical locations added after the catalog" {
    const alloc = std.testing.allocator;
    var home: @import("../../core/shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "managed/new-directory");
    var file = try tmp.dir.createFile(io_mod.getIo(), "managed/new-directory/SKILL.md", .{});
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), "---\nname: newly-installed-name\n---\nNEW INSTRUCTIONS\n");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const managed = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "managed");
    defer alloc.free(managed);
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "managed/new-directory");
    defer alloc.free(path);
    const args = try std.json.Stringify.valueAlloc(alloc, .{ .location = path }, .{});
    defer alloc.free(args);
    const empty_catalog: skill_contract.Locations = .{ .namespace = 3 };
    const preparation = try prepare(.{ .allocator = alloc, .workspace_root = root, .skills_dir = managed, .skill_locations = &empty_catalog }, args);
    defer skill_invocation.freeCallPreparation(alloc, preparation);
    const selected = switch (preparation) {
        .selected => |value| value,
        .failure => return error.NewSkillNotDiscovered,
    };
    try std.testing.expectEqualStrings("newly-installed-name", selected.skill.name);
    try std.testing.expectEqualStrings(path, selected.skill.path);
}

test "skill tool decodes only valid argument shapes" {
    try tool_dispatch.expectDecodeFailure(decode, "{", "skill arguments must be valid JSON");
    try tool_dispatch.expectDecodeFailure(decode, "[]", "skill arguments must be an object");
    try tool_dispatch.expectDecodeFailure(decode, "{}", "skill requires an advertised location");
    try tool_dispatch.expectDecodeFailure(decode, "{\"location\":1}", "skill field \"location\" must be a string");
    try tool_dispatch.expectDecodeFailure(decode, "{\"location\":\"/installed/workflow\",\"resource\":null}", "skill field \"resource\" must be a string");
    try tool_dispatch.expectDecodeFailure(decode, "{\"location\":\"/installed/workflow\",\"resource\":1}", "skill field \"resource\" must be a string");
}

fn checkDecodeAllocationFailures(alloc: Allocator) !void {
    const decoded = try decode(
        .{ .allocator = alloc },
        "{\"location\":\"/tmp/skills/workflow\"}",
    );
    switch (decoded) {
        .input => |input| input.deinit(alloc),
        .failure => |body| {
            mem_utils.free(alloc, body);
            return error.TestExpectedDecodedInput;
        },
    }
}

test "skill tool decode cleans allocation failures" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkDecodeAllocationFailures,
        .{},
    );
}
