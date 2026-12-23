//! Native system URL opener behind the host.UrlOpener contract. Opens a URL
//! in the user's default browser via the platform launcher; shared by
//! authentication and user-consented URL flows.

const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const builtin = @import("builtin");
const telemetry = @import("../telemetry/telemetry.zig");
const host = @import("host.zig");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

pub const native_opener = host.UrlOpener{
    .open_fn = openUrlForHost,
};

fn openUrlForHost(_: ?*anyopaque, alloc: Allocator, url: []const u8) host.UrlOpenError!bool {
    return launchUrl(alloc, url, builtin.os.tag);
}

fn launchUrl(
    alloc: Allocator,
    url: []const u8,
    os_tag: std.Target.Os.Tag,
) bool {
    var macos_argv = [_][]const u8{ "open", url };
    var linux_argv = [_][]const u8{ "xdg-open", url };
    const argv: []const []const u8 = switch (os_tag) {
        .macos => &macos_argv,
        .linux => &linux_argv,
        else => return false,
    };

    const result = std.process.run(alloc, io_mod.getIo(), .{ .argv = argv }) catch |err| {
        telemetry.log(.err, "core", .{}, "url opener launcher failed err={s}", .{@errorName(err)});
        return false;
    };
    defer mem_utils.free(alloc, result.stdout);
    defer mem_utils.free(alloc, result.stderr);
    switch (result.term) {
        .exited => |code| if (code == 0) return true,
        else => {},
    }

    logUnsuccessfulTerm(result.term);
    return false;
}

fn logUnsuccessfulTerm(term: std.process.Child.Term) void {
    switch (term) {
        .exited => |code| telemetry.log(.err, "core", .{}, "url opener unsuccessful term=exited exit_code={d}", .{code}),
        .signal => |sig| telemetry.log(.err, "core", .{}, "url opener unsuccessful term=signal signal={d}", .{@intFromEnum(sig)}),
        .stopped => |sig| telemetry.log(.err, "core", .{}, "url opener unsuccessful term=stopped signal={d}", .{@intFromEnum(sig)}),
        .unknown => |code| telemetry.log(.err, "core", .{}, "url opener unsuccessful term=unknown status={d}", .{code}),
    }
}
