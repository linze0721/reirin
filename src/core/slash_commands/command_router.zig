const std = @import("std");
const command_specs = @import("command_specs.zig");

const SlashKind = command_specs.SlashKind;
const SlashRegistry = command_specs.SlashRegistry;

/// A recognised slash command: its kind and the trimmed text after the command
/// token (empty for commands that take no payload).
pub const Parsed = struct {
    kind: SlashKind,
    payload: []const u8,
};

pub const CommandHandlers = struct {
    ctx: *anyopaque,
    quit: *const fn (ctx: *anyopaque) anyerror!void,
    new_session: *const fn (ctx: *anyopaque) anyerror!void,
    resume_session: *const fn (ctx: *anyopaque) anyerror!void,
    fork_session: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    session_tree: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    show_help: *const fn (ctx: *anyopaque) anyerror!void,
    provider: *const fn (ctx: *anyopaque) anyerror!void,
    show_status: *const fn (ctx: *anyopaque) anyerror!void,
    handle_computer: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_crew: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_whiteboard: *const fn (ctx: *anyopaque) anyerror!void,
    attach_image: *const fn (ctx: *anyopaque, path: []const u8) anyerror!void,
    handle_model: *const fn (ctx: *anyopaque, query: []const u8) anyerror!void,
    handle_permissions: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_allowlist: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    show_usage: *const fn (ctx: *anyopaque) anyerror!void,
    undo_last: *const fn (ctx: *anyopaque) anyerror!void,
    handle_mcp: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_skills: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    copy_last: *const fn (ctx: *anyopaque) anyerror!void,
    create_trace: *const fn (ctx: *anyopaque) anyerror!void,
    compact_history: *const fn (ctx: *anyopaque) anyerror!void,
    handle_settings: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    toggle_fast: *const fn (ctx: *anyopaque) anyerror!void,
    rename_session: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_notifications: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    handle_workspace: *const fn (ctx: *anyopaque, rest: []const u8) anyerror!void,
    show_version: *const fn (ctx: *anyopaque) anyerror!void,
    check_update: *const fn (ctx: *anyopaque) anyerror!void,
    unknown: *const fn (ctx: *anyopaque, cmd: []const u8) anyerror!void,
};

fn command_payload(cmd: []const u8, prefix: []const u8) []const u8 {
    return std.mem.trim(u8, cmd[prefix.len..], " \t");
}

/// Null for anything that is not a registered command.
pub fn parse(registry: SlashRegistry, cmd: []const u8) ?Parsed {
    for (registry.commands) |spec| {
        const kind = spec.kind orelse continue;
        if (spec.accepts_payload) {
            if (command_specs.matchedSlashPrefix(registry, cmd, kind)) |prefix| {
                return .{ .kind = kind, .payload = command_payload(cmd, prefix) };
            }
        } else if (command_specs.matchesSlashExact(registry, cmd, kind)) {
            return .{ .kind = kind, .payload = "" };
        }
    }
    return null;
}

pub fn route(registry: SlashRegistry, handlers: *const CommandHandlers, cmd: []const u8) !void {
    const parsed = parse(registry, cmd) orelse return handlers.unknown(handlers.ctx, cmd);
    const rest = parsed.payload;
    switch (parsed.kind) {
        .quit => try handlers.quit(handlers.ctx),
        .new_session => try handlers.new_session(handlers.ctx),
        .resume_session => try handlers.resume_session(handlers.ctx),
        .fork_session => try handlers.fork_session(handlers.ctx, rest),
        .session_tree => try handlers.session_tree(handlers.ctx, rest),
        .rename_session => try handlers.rename_session(handlers.ctx, rest),
        .help => try handlers.show_help(handlers.ctx),
        .provider => try handlers.provider(handlers.ctx),
        .status => try handlers.show_status(handlers.ctx),
        .computer => try handlers.handle_computer(handlers.ctx, rest),
        .crew => try handlers.handle_crew(handlers.ctx, rest),
        .whiteboard => try handlers.handle_whiteboard(handlers.ctx),
        .image => try handlers.attach_image(handlers.ctx, rest),
        .model => try handlers.handle_model(handlers.ctx, rest),
        .permissions => try handlers.handle_permissions(handlers.ctx, rest),
        .allowlist => try handlers.handle_allowlist(handlers.ctx, rest),
        .usage => try handlers.show_usage(handlers.ctx),
        .undo => try handlers.undo_last(handlers.ctx),
        .mcp => try handlers.handle_mcp(handlers.ctx, rest),
        .skills => try handlers.handle_skills(handlers.ctx, rest),
        .copy => try handlers.copy_last(handlers.ctx),
        .trace => try handlers.create_trace(handlers.ctx),
        .compact => try handlers.compact_history(handlers.ctx),
        .settings => try handlers.handle_settings(handlers.ctx, rest),
        .fast => try handlers.toggle_fast(handlers.ctx),
        .notifications => try handlers.handle_notifications(handlers.ctx, rest),
        .workspace => try handlers.handle_workspace(handlers.ctx, rest),
        .version => try handlers.show_version(handlers.ctx),
        .update => try handlers.check_update(handlers.ctx),
    }
}

test "parse maps commands to a kind and the trimmed payload" {
    const Case = struct { command: []const u8, kind: ?SlashKind, payload: []const u8 = "" };
    const cases = [_]Case{
        .{ .command = "/wat", .kind = null },
        .{ .command = "hello", .kind = null },
        .{ .command = "/copy extra", .kind = null },
        .{ .command = " /model claude-opus", .kind = null },
        .{ .command = "/exit \t", .kind = .quit },
        .{ .command = "/update", .kind = .update },
        .{ .command = "/update \t", .kind = .update },
        .{ .command = "/update now", .kind = null },
        .{ .command = "/model", .kind = .model },
        .{ .command = "/model \t claude-opus \t", .kind = .model, .payload = "claude-opus" },
        .{ .command = "/rename\t my  session \t", .kind = .rename_session, .payload = "my  session" },
    };
    for (cases) |case| {
        const parsed = parse(command_specs.testSlashRegistry(), case.command);
        if (case.kind) |kind| {
            try std.testing.expectEqual(kind, parsed.?.kind);
            try std.testing.expectEqualStrings(case.payload, parsed.?.payload);
        } else try std.testing.expect(parsed == null);
    }
}

test "route passes the payload to the matched handler, reports unknown commands, and propagates handler failure" {
    const NoArg = *const fn (ctx: *anyopaque) anyerror!void;
    const Host = struct {
        goal: ?[]const u8 = null,
        unknown: ?[]const u8 = null,
        calls: usize = 0,
        fail: bool = false,

        fn start(ctx: *anyopaque, goal: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.goal = goal;
            self.calls += 1;
            if (self.fail) return error.BackgroundStartFailed;
        }

        fn unknownCommand(ctx: *anyopaque, cmd: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.unknown = cmd;
        }

        fn unexpected(_: *anyopaque) anyerror!void {
            return error.UnexpectedCommand;
        }

        fn unexpectedArgs(_: *anyopaque, _: []const u8) anyerror!void {
            return error.UnexpectedCommand;
        }
    };
    var test_host: Host = .{};
    var handlers: CommandHandlers = undefined;
    inline for (std.meta.fields(CommandHandlers)) |field| {
        @field(handlers, field.name) = if (comptime std.mem.eql(u8, field.name, "ctx"))
            @ptrCast(&test_host)
        else if (field.type == NoArg)
            Host.unexpected
        else
            Host.unexpectedArgs;
    }
    handlers.handle_model = Host.start;
    handlers.rename_session = Host.start;
    handlers.unknown = Host.unknownCommand;

    const cases = [_]struct { command: []const u8, goal: []const u8 }{
        .{ .command = "/model", .goal = "" },
        .{ .command = "/model\t claude-opus \t", .goal = "claude-opus" },
        .{ .command = "/rename", .goal = "" },
        .{ .command = "/rename\t retell  this session \t", .goal = "retell  this session" },
    };
    for (cases, 0..) |case, index| {
        try route(command_specs.testSlashRegistry(), &handlers, case.command);
        try std.testing.expectEqual(index + 1, test_host.calls);
        try std.testing.expectEqualStrings(case.goal, test_host.goal.?);
    }
    try route(command_specs.testSlashRegistry(), &handlers, "/wat now");
    try std.testing.expectEqualStrings("/wat now", test_host.unknown.?);
    try std.testing.expectEqual(cases.len, test_host.calls);
    test_host.fail = true;
    for ([_][]const u8{ "/model another-model", "/rename another title" }, 0..) |command, index| {
        try std.testing.expectError(error.BackgroundStartFailed, route(command_specs.testSlashRegistry(), &handlers, command));
        try std.testing.expectEqual(cases.len + index + 1, test_host.calls);
    }
}
