//! Shared helpers for in-file unit tests.
const std = @import("std");
const io_mod = @import("io.zig");
const types = @import("types.zig");

pub fn writeFixtureFile(dir: std.Io.Dir, sub_path: []const u8, text: []const u8) !void {
    var file = try dir.createFile(io_mod.getIo(), sub_path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), text);
}

pub fn expectPermissionRule(rule: types.PermissionRule, permission: []const u8, pattern: []const u8, action: types.PermissionAction) !void {
    try std.testing.expectEqualStrings(permission, rule.permission);
    try std.testing.expectEqualStrings(pattern, rule.pattern);
    try std.testing.expectEqual(action, rule.action);
}

pub fn serveJsonOnce(listener: *std.Io.net.Server, path: []const u8, body: []const u8) !void {
    const io = std.testing.io;
    const stream = try listener.accept(io);
    defer stream.close(io);
    var input: [4096]u8 = undefined;
    var output: [4096]u8 = undefined;
    var reader = stream.reader(io, &input);
    var writer = stream.writer(io, &output);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    try std.testing.expectEqualStrings(path, request.head.target);
    try request.respond(body, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
}
