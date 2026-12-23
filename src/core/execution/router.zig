const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const io_mod = @import("../shared/io.zig");
const command_admission = @import("../permissions/command_admission.zig");
const command_environment = @import("command_environment.zig");
const command_effect = @import("../shell_command/command_effect.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const local_executor = @import("local_executor.zig");

const PreparedCommandRoute = local_executor.PreparedCommand;

/// Revalidates the retained authority against the admitted command context and
/// plans the local route. Direct-only authority never widens to a shell.
pub fn prepareAuthorizedRoute(
    alloc: std.mem.Allocator,
    command_ctx: command_admission.CommandContext,
    authority: command_admission.CommandExecutionAuthority,
) !PreparedCommandRoute {
    if (command_ctx.target_os != builtin.os.tag) return error.CommandTargetMismatch;
    return switch (authority) {
        .direct_only => |fingerprint| blk: {
            if (!fingerprint.matches(command_ctx)) return error.CommandAdmissionChanged;
            var admission = command_effect.plan(
                alloc,
                command_ctx.command,
                command_ctx.resolved_cwd,
                false,
                command_ctx.target_os,
            ) catch return error.CommandAdmissionChanged;
            switch (admission) {
                .direct_read_only => |plan| {
                    telemetry.log(.debug, "core", .{}, "shell.run authority=direct_only route=direct_read_only", .{});
                    break :blk .{ .direct_read_only = plan };
                },
                .approval_required => {
                    admission.deinit(alloc);
                    return error.CommandAdmissionChanged;
                },
            }
        },
        .shell_allowed => |shell| blk: {
            if (!shell.fingerprint.matches(command_ctx)) {
                return error.CommandAuthorityContextMismatch;
            }
            if (command_ctx.environment.requiresShellRoute()) {
                telemetry.log(.debug, "core", .{}, "shell.run authority=shell_allowed source={s} route=approved_shell environment={s}", .{ @tagName(shell.source), @tagName(std.meta.activeTag(command_ctx.environment)) });
                break :blk .{ .approved_shell = .{
                    .command_ctx = command_ctx,
                    .reason = .dynamic_shell,
                    .source = shell.source,
                } };
            }
            const admission = command_effect.plan(
                alloc,
                command_ctx.command,
                command_ctx.resolved_cwd,
                false,
                command_ctx.target_os,
            ) catch |err| {
                telemetry.log(.warn, "core", .{}, "command route planning failed err={s}", .{@errorName(err)});
                break :blk .{ .approved_shell = .{
                    .command_ctx = command_ctx,
                    .reason = .planning_failure,
                    .source = shell.source,
                } };
            };
            switch (admission) {
                .direct_read_only => |plan| {
                    telemetry.log(.debug, "core", .{}, "shell.run authority=shell_allowed source={s} route=direct_read_only", .{@tagName(shell.source)});
                    break :blk .{ .direct_read_only = plan };
                },
                .approval_required => |reason| {
                    telemetry.log(.debug, "core", .{}, "shell.run authority=shell_allowed source={s} route=approved_shell reason={s}", .{ @tagName(shell.source), @tagName(reason) });
                    break :blk .{ .approved_shell = .{
                        .command_ctx = command_ctx,
                        .reason = reason,
                        .source = shell.source,
                    } };
                },
            }
        },
    };
}

fn context(command: []const u8) command_admission.CommandContext {
    return .{
        .command = command,
        .resolved_cwd = "/tmp",
        .target_os = builtin.os.tag,
    };
}

fn directAuthority(ctx: command_admission.CommandContext) command_admission.CommandExecutionAuthority {
    return .{ .direct_only = .init(ctx) };
}

fn shellAuthority(
    ctx: command_admission.CommandContext,
    source: command_admission.ShellAuthorizationSource,
) command_admission.CommandExecutionAuthority {
    return .{ .shell_allowed = .{
        .fingerprint = .init(ctx),
        .source = source,
    } };
}

test "router direct-only authority rejects changed and approval-bearing commands" {
    const ctx = context("pwd");
    var route = try prepareAuthorizedRoute(std.testing.allocator, ctx, directAuthority(ctx));
    defer route.deinit(std.testing.allocator);
    try std.testing.expect(route == .direct_read_only);

    var changed = ctx;
    changed.command = "touch changed";
    try std.testing.expectError(
        error.CommandAdmissionChanged,
        prepareAuthorizedRoute(std.testing.allocator, changed, directAuthority(ctx)),
    );

    const writer = context("touch created.txt");
    try std.testing.expectError(
        error.CommandAdmissionChanged,
        prepareAuthorizedRoute(std.testing.allocator, writer, directAuthority(writer)),
    );
}

test "router keeps direct grammar on the safer route for every shell source" {
    const ctx = context("pwd");
    const sources = [_]command_admission.ShellAuthorizationSource{
        .configured_rule,
        .session_grant,
        .js_host,
        .interactive_once,
        .interactive_always,
        .auto_mode,
        .auto_classifier,
        .yolo,
    };
    for (sources) |source| {
        var route = try prepareAuthorizedRoute(
            std.testing.allocator,
            ctx,
            shellAuthority(ctx, source),
        );
        defer route.deinit(std.testing.allocator);
        try std.testing.expect(route == .direct_read_only);
    }
}

test "router never sends explicit profiles through direct execution" {
    for ([_]command_environment.Environment{
        .{ .clean = "/bin/zsh" },
        .{ .user = "/bin/zsh" },
    }) |environment| {
        var ctx = context("ls -l");
        ctx.environment = environment;
        var route = try prepareAuthorizedRoute(
            std.testing.allocator,
            ctx,
            shellAuthority(ctx, .interactive_once),
        );
        defer route.deinit(std.testing.allocator);
        try std.testing.expect(route == .approved_shell);
        try std.testing.expectEqual(
            command_effect.ApprovalReason.dynamic_shell,
            route.approved_shell.reason,
        );
    }
}

test "router permits approval-bearing grammar only with sourced shell authority" {
    const ctx = context("touch created.txt");
    var route = try prepareAuthorizedRoute(
        std.testing.allocator,
        ctx,
        shellAuthority(ctx, .configured_rule),
    );
    defer route.deinit(std.testing.allocator);
    try std.testing.expect(route == .approved_shell);
    try std.testing.expectEqual(
        @as(usize, 1024),
        local_executor.foregroundResultComparisonLimit(route, 1024),
    );
    try std.testing.expectEqual(command_effect.ApprovalReason.filesystem_write, route.approved_shell.reason);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.configured_rule,
        route.approved_shell.source,
    );
}

test "router rejects shell fingerprint and target mismatches" {
    const ctx = context("git status");
    var changed = ctx;
    changed.resolved_cwd = "/other";
    try std.testing.expectError(
        error.CommandAuthorityContextMismatch,
        prepareAuthorizedRoute(
            std.testing.allocator,
            changed,
            shellAuthority(ctx, .interactive_once),
        ),
    );

    var changed_target = ctx;
    changed_target.target_os = if (builtin.os.tag == .macos) .linux else .macos;
    try std.testing.expectError(
        error.CommandTargetMismatch,
        prepareAuthorizedRoute(std.testing.allocator, changed_target, shellAuthority(changed_target, .interactive_once)),
    );

    var changed_environment = ctx;
    changed_environment.environment = .{ .clean = "/bin/zsh" };
    try std.testing.expectError(
        error.CommandAuthorityContextMismatch,
        prepareAuthorizedRoute(
            std.testing.allocator,
            changed_environment,
            shellAuthority(ctx, .interactive_once),
        ),
    );
}

test "router direct plan executes without consulting approved shell capacity" {
    try test_tier.requireSlow();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    var ctx = context("printf x | wc -c");
    ctx.resolved_cwd = cwd;
    const route = try prepareAuthorizedRoute(arena, ctx, directAuthority(ctx));
    const routed = try local_executor.executePreparedCommand(.{
        .max_command_output_bytes = 1,
    }, arena, route);
    try std.testing.expectEqual(local_executor.RouteKind.direct_read_only, routed.route);
    try std.testing.expect(std.mem.find(u8, routed.result.output, "<stdout>\n1\n</stdout>") != null);
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        routed.result.command_result.?.output_file,
    );
}
