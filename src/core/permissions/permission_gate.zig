const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const command_admission = @import("command_admission.zig");
const core_types = @import("../shared/types.zig");
const telemetry = @import("../telemetry/telemetry.zig");

/// Permission mode threaded through core tool dispatch.
pub const PermissionMode = core_types.PermissionMode;

/// Action selected by the core permission gate.
pub const Action = enum {
    allow,
    deny,
    ask,
};

pub const PermissionDecisionError = error{
    OutOfMemory,
    Canceled,
    Unexpected,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
};

/// Pure permission decision with a human-readable reason.
pub const Decision = struct {
    action: Action,
    reason: []const u8,
    reason_owned: bool = false,
    denial_reason: ?core_types.ToolPermissionDenialReason = null,
    structured_model_output: bool = false,
    // Single-grant behavior is unchanged; suggestions are additive metadata.
    grant_suggestions: []core_types.PermissionGrant = &.{},
    grant_suggestions_owned: bool = false,
    grant_suggestions_alloc: ?std.mem.Allocator = null,
    execution_authority: ?command_admission.ToolExecutionAuthority = null,
    authority_owned_cwd: ?[]u8 = null,

    pub fn deinit(self: *Decision, alloc: std.mem.Allocator) void {
        if (self.reason_owned) mem_utils.free(alloc, self.reason);
        if (self.grant_suggestions_owned) {
            core_types.freePermissionGrantSlice(self.grant_suggestions_alloc orelse alloc, self.grant_suggestions);
        }
        if (self.authority_owned_cwd) |cwd| mem_utils.free(alloc, cwd);
        self.* = undefined;
    }
};

fn requireDecisionShape(
    comptime ToolPtr: type,
    comptime Input: type,
    comptime Ctx: type,
    comptime Return: type,
) void {
    const Tool = switch (@typeInfo(ToolPtr)) {
        .pointer => |ptr| ptr.child,
        else => @compileError("permission gate expects a pointer to a tool descriptor"),
    };

    if (!@hasField(Tool, "reads_only_fn")) @compileError("permission gate tool must expose reads_only_fn");
    if (!@hasField(Tool, "irreversible_fn")) @compileError("permission gate tool must expose irreversible_fn");
    if (!@hasField(Ctx, "permission_decider")) @compileError("permission gate context must expose permission_decider");

    const reads_only_type = @TypeOf(@field(@as(Tool, undefined), "reads_only_fn"));
    const irreversible_type = @TypeOf(@field(@as(Tool, undefined), "irreversible_fn"));
    const decider_type = @TypeOf(@field(@as(Ctx, undefined), "permission_decider"));

    if (reads_only_type != *const fn (Input) bool) @compileError("permission gate reads_only_fn has an unexpected signature");
    if (irreversible_type != *const fn (Input) bool) @compileError("permission gate irreversible_fn has an unexpected signature");
    if (decider_type != ?*const fn (ToolPtr, Input, Ctx) Return) @compileError("permission gate decider has an unexpected signature");
}

fn fullAccessDecision() Decision {
    return .{
        .action = .allow,
        .reason = "allowed by full access mode",
    };
}

fn fallbackDecision(tool: anytype, input: anytype) Decision {
    if (!tool.reads_only_fn(input)) {
        return .{
            .action = .deny,
            .reason = "tool invocation is not read-only",
            .denial_reason = .permission_required,
        };
    }
    if (tool.irreversible_fn(input)) {
        return .{
            .action = .deny,
            .reason = "tool invocation is irreversible",
            .denial_reason = .permission_required,
        };
    }
    return .{
        .action = .allow,
        .reason = "read-only invocation allowed",
    };
}

fn auditLocalDecision(tool: anytype, ctx: anytype, decision: Decision) Decision {
    const parent: telemetry.Context = if (@hasField(@TypeOf(ctx), "telemetry_ctx")) ctx.telemetry_ctx else .{};
    var span = telemetry.startSpan("reirin.permission", parent, .internal);
    defer span.end();
    if (@hasField(@TypeOf(tool.*), "name")) span.attr("reirin.permission.tool", tool.name);
    span.attr("reirin.permission.mode", ctx.permission_mode.id());
    span.attr("reirin.permission.decision", decision.action);
    const source: []const u8 = if (ctx.permission_mode == .full_access) "full_access" else "routine";
    span.attr("reirin.permission.source", source);
    if (@hasField(@TypeOf(ctx), "permission_action")) {
        if (ctx.permission_action) |action| span.content("reirin.permission.action", action);
    }
    telemetry.count("reirin.permission.decisions", span.context(), 1, .{ .decision = @tagName(decision.action), .source = source });
    return decision;
}

/// Decides an ordinary typed-tool invocation without an operational error edge.
pub fn decideOrdinary(tool: anytype, input: anytype, ctx: anytype) Decision {
    comptime requireDecisionShape(@TypeOf(tool), @TypeOf(input), @TypeOf(ctx), Decision);

    if (ctx.permission_mode == .full_access) return auditLocalDecision(tool, ctx, fullAccessDecision());
    if (ctx.permission_decider) |decider| return decider(tool, input, ctx);
    return auditLocalDecision(tool, ctx, fallbackDecision(tool, input));
}

/// Decides a run-dispatch invocation while preserving policy I/O failures.
pub fn decide(tool: anytype, input: anytype, ctx: anytype) PermissionDecisionError!Decision {
    comptime requireDecisionShape(
        @TypeOf(tool),
        @TypeOf(input),
        @TypeOf(ctx),
        PermissionDecisionError!Decision,
    );

    if (ctx.permission_mode == .full_access) return auditLocalDecision(tool, ctx, fullAccessDecision());
    if (ctx.permission_decider) |decider| return decider(tool, input, ctx);
    return auditLocalDecision(tool, ctx, fallbackDecision(tool, input));
}

const MockInput = struct {
    read_only: bool = true,
    destructive: bool = false,
};

const MockTool = struct {
    reads_only_fn: *const fn (MockInput) bool = mockReadsOnly,
    irreversible_fn: *const fn (MockInput) bool = mockIrreversible,

    fn mockReadsOnly(input: MockInput) bool {
        return input.read_only;
    }

    fn mockIrreversible(input: MockInput) bool {
        return input.destructive;
    }
};

const MockContext = struct {
    permission_mode: PermissionMode,
    permission_decider: ?*const fn (*const MockTool, MockInput, MockContext) Decision = null,
};

test "permission fallback allows only reversible read-only actions in ask and auto modes" {
    const tool = MockTool{};
    const cases = [_]struct {
        input: MockInput,
        action: Action,
        reason: []const u8,
        denial_reason: ?core_types.ToolPermissionDenialReason,
    }{
        .{ .input = .{}, .action = .allow, .reason = "read-only invocation allowed", .denial_reason = null },
        .{ .input = .{ .read_only = false }, .action = .deny, .reason = "tool invocation is not read-only", .denial_reason = .permission_required },
        .{ .input = .{ .destructive = true }, .action = .deny, .reason = "tool invocation is irreversible", .denial_reason = .permission_required },
    };
    for ([_]PermissionMode{ .ask, .auto }) |mode| {
        for (cases) |case| {
            const ordinary = decideOrdinary(&tool, case.input, MockContext{ .permission_mode = mode });
            const fallible = try decide(&tool, case.input, RunMockContext{ .permission_mode = mode });
            for ([_]Decision{ ordinary, fallible }) |decision| {
                try std.testing.expectEqual(case.action, decision.action);
                try std.testing.expectEqualStrings(case.reason, decision.reason);
                try std.testing.expectEqual(case.denial_reason, decision.denial_reason);
            }
        }
    }
}

test "decide allows irreversible invocation in full access mode without consulting a decider" {
    const tool = MockTool{};
    const decision = decideOrdinary(
        &tool,
        MockInput{ .read_only = false, .destructive = true },
        MockContext{
            .permission_mode = .full_access,
            .permission_decider = struct {
                fn deny(_: *const MockTool, _: MockInput, _: MockContext) Decision {
                    return .{ .action = .deny, .reason = "must not be called" };
                }
            }.deny,
        },
    );

    try std.testing.expectEqual(.allow, decision.action);
    try std.testing.expectEqualStrings("allowed by full access mode", decision.reason);
    const fallible = try decide(
        &tool,
        MockInput{ .read_only = false, .destructive = true },
        RunMockContext{ .permission_mode = .full_access, .permission_decider = failRunDecision },
    );
    try std.testing.expectEqual(.allow, fallible.action);
    try std.testing.expectEqualStrings("allowed by full access mode", fallible.reason);
}

const RunMockContext = struct {
    permission_mode: PermissionMode,
    permission_decider: ?*const fn (
        *const MockTool,
        MockInput,
        RunMockContext,
    ) PermissionDecisionError!Decision = null,
};

fn failRunDecision(
    _: *const MockTool,
    _: MockInput,
    _: RunMockContext,
) PermissionDecisionError!Decision {
    return error.Canceled;
}
