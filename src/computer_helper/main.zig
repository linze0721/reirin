const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const server = @import("server.zig");
const local_server = @import("local_server.zig");
const paths = @import("paths.zig");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        try std.Io.File.stdout().writeStreamingAll(init.io, build_options.version ++ "\n");
        return;
    }
    if (args.len >= 2 and std.mem.eql(u8, args[1], "serve")) {
        const supplied: ?[]const u8 = switch (args.len) {
            2 => null,
            4 => if (std.mem.eql(u8, args[2], "--journal") and paths.isAbsolutePath(args[3])) args[3] else return error.InvalidServeArguments,
            else => return error.InvalidServeArguments,
        };
        // Standalone Windows serving has always required durable recovery.
        const default_journal: ?[]const u8 = if (builtin.os.tag == .windows and supplied == null) blk: {
            const state_dir = try paths.defaultDir(init.gpa, init.environ_map);
            defer init.gpa.free(state_dir);
            break :blk try paths.journalPath(init.gpa, state_dir);
        } else null;
        defer if (default_journal) |path| init.gpa.free(path);
        server.serve(init.gpa, init.io, init.minimal.environ, supplied orelse default_journal) catch |err| {
            // Never include a request or typed text in diagnostics.
            var buffer: [160]u8 = undefined;
            const message = try std.fmt.bufPrint(&buffer, "reirin-computer: {s}\n", .{@errorName(err)});
            std.Io.File.stderr().writeStreamingAll(init.io, message) catch {};
            return err;
        };
        return;
    }
    if (args.len >= 2 and std.mem.eql(u8, args[1], "serve-local")) {
        const parsed = try parseServeLocalArgs(args[2..]);
        local_server.serve(init.gpa, init.io, init.minimal.environ, init.environ_map, parsed) catch |err| {
            // Never include a request or typed text in diagnostics.
            var buffer: [160]u8 = undefined;
            const message = try std.fmt.bufPrint(&buffer, "reirin-computer: {s}\n", .{@errorName(err)});
            std.Io.File.stderr().writeStreamingAll(init.io, message) catch {};
            return err;
        };
        return;
    }
    try std.Io.File.stderr().writeStreamingAll(init.io, "Usage: reirin-computer serve [--journal PATH] | serve-local [--socket PATH] [--journal PATH] | --version\n");
    std.process.exit(2);
}

fn parseServeLocalArgs(args: []const []const u8) !local_server.Options {
    var options: local_server.Options = .{};
    var index: usize = 0;
    while (index < args.len) {
        if (std.mem.eql(u8, args[index], "--socket")) {
            if (options.socket_path != null or index + 1 >= args.len or !paths.isAbsolutePath(args[index + 1])) return error.InvalidServeLocalArguments;
            options.socket_path = args[index + 1];
            index += 2;
        } else if (std.mem.eql(u8, args[index], "--journal")) {
            if (options.journal_path != null or index + 1 >= args.len or !paths.isAbsolutePath(args[index + 1])) return error.InvalidServeLocalArguments;
            options.journal_path = args[index + 1];
            index += 2;
        } else return error.InvalidServeLocalArguments;
    }
    return options;
}

comptime {
    if (@import("builtin").is_test) _ = @import("test_discovery.zig");
}
