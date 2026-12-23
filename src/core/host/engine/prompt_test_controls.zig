const std = @import("std");
const io_mod = @import("../../shared/io.zig");
const test_config = @import("../../config/test_config.zig");

const private_file_permissions = io_mod.private_file_permissions;

const Controls = struct {
    terminal_ready_path: []const u8,
    reap_ready_path: []const u8,
    release_path: []const u8,
};

pub fn pauseAfterTerminalWrite() std.Io.Cancelable!void {
    const control = controls() orelse return;
    writeMarker(control.terminal_ready_path, "terminal_response_written") catch return;
    while (!pathExists(control.release_path)) {
        try io_mod.sleep(std.time.ns_per_ms);
    }
}

pub fn noteReapBeforeJoin() void {
    const control = controls() orelse return;
    writeMarker(control.reap_ready_path, "reap_before_join") catch {};
}

fn controls() ?Controls {
    const hooks = test_config.get();
    return .{
        .terminal_ready_path = hooks.e2e_acp_prompt_terminal_ready orelse return null,
        .reap_ready_path = hooks.e2e_acp_prompt_reap_ready orelse return null,
        .release_path = hooks.e2e_acp_prompt_release orelse return null,
    };
}

fn writeMarker(path: []const u8, contents: []const u8) !void {
    var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{
        .truncate = true,
        .permissions = private_file_permissions,
    });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), contents);
    try io_mod.syncFile(file);
}

fn pathExists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{}) catch return false;
    return true;
}
