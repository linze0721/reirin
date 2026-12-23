//! Localized text for daemon startup and transport failures shared by the TUI,
//! the ACP bridge and the daemon CLI, so none of them print raw error names.
const std = @import("std");
const endpoint = @import("endpoint.zig");
const i18n = @import("../i18n/i18n.zig");
const messages = @import("../i18n/messages/daemon.zig");
const output_messages = @import("../i18n/messages/output.zig");

const Allocator = std.mem.Allocator;

/// Startup causes a retry cannot repair: the client reports them and exits.
pub fn terminal(err: anyerror) bool {
    return switch (err) {
        error.DaemonDirectoryUnsafe,
        error.DaemonEndpointUnsafe,
        error.HomeNotSet,
        error.InvalidHome,
        error.DaemonProfileSettingsInvalid,
        error.DaemonLaunchDisabled,
        => true,
        else => false,
    };
}

/// Caller owns the returned sentence, without prefix or newline; null when err
/// is not a daemon startup or transport failure.
pub fn message(alloc: Allocator, locale: i18n.Locale, err: anyerror) !?[]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    switch (err) {
        error.DaemonDirectoryUnsafe, error.DaemonEndpointUnsafe => {
            const socket = try endpoint.path(alloc);
            defer alloc.free(socket);
            if (err == error.DaemonEndpointUnsafe) {
                try messages.Messages.format(&out.writer, locale, .startup_endpoint_unsafe, .{socket});
            } else {
                try messages.Messages.format(&out.writer, locale, .startup_runtime_dir_unsafe, .{std.fs.path.dirname(socket) orelse socket});
            }
        },
        error.HomeNotSet => try out.writer.writeAll(messages.Messages.text(locale, .startup_home_unset)),
        error.InvalidHome => try out.writer.writeAll(messages.Messages.text(locale, .startup_home_invalid)),
        error.DaemonConnectTimeout => try out.writer.writeAll(messages.Messages.text(locale, .startup_daemon_timeout)),
        error.DaemonInitializeTimeout, error.DaemonResponseTimeout => try out.writer.writeAll(messages.Messages.text(locale, .startup_daemon_unresponsive)),
        error.DaemonDisconnected, error.ConnectionResetByPeer, error.SocketUnconnected => try out.writer.writeAll(messages.Messages.text(locale, .startup_daemon_disconnected)),
        error.DaemonVersionMismatch => try out.writer.writeAll(messages.Messages.text(locale, .startup_version_mismatch)),
        else => return null,
    }
    return try out.toOwnedSlice();
}

/// Caller owns the complete stderr line. An invalid profile prints the settings
/// loader's error name exactly as main's startup does (`reirin: UnknownField`).
pub fn render(alloc: Allocator, locale: i18n.Locale, err: anyerror, settings_error: ?[]const u8) ![]u8 {
    if (err == error.DaemonProfileSettingsInvalid) {
        if (settings_error) |name| if (std.mem.eql(u8, name, @errorName(error.InvalidAuth))) {
            return std.fmt.allocPrint(alloc, "reirin: {s}\n", .{output_messages.text(locale, .config_invalid_credential_auth)});
        };
        if (settings_error) |name| return std.fmt.allocPrint(alloc, "reirin: {s}\n", .{name});
    }
    const text = try message(alloc, locale, err) orelse return std.fmt.allocPrint(alloc, "reirin: {s}\n", .{@errorName(err)});
    defer alloc.free(text);
    return std.fmt.allocPrint(alloc, "reirin: {s}\n", .{text});
}

test "daemon startup failures render actionable text instead of error names" {
    const alloc = std.testing.allocator;
    const io_mod = @import("../shared/io.zig");
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", "/home/alice");
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    const socket = try endpoint.path(alloc);
    defer alloc.free(socket);
    for ([_]anyerror{
        error.DaemonDirectoryUnsafe, error.DaemonEndpointUnsafe,    error.HomeNotSet,         error.InvalidHome,
        error.DaemonConnectTimeout,  error.DaemonInitializeTimeout, error.DaemonDisconnected, error.DaemonVersionMismatch,
    }) |err| {
        inline for (std.meta.tags(i18n.Locale)) |locale| {
            const line = try render(alloc, locale, err, null);
            defer alloc.free(line);
            try std.testing.expect(std.mem.startsWith(u8, line, "reirin: "));
            try std.testing.expect(std.mem.endsWith(u8, line, "\n"));
            try std.testing.expect(std.mem.find(u8, line, @errorName(err)) == null);
            if (err == error.DaemonDirectoryUnsafe) try std.testing.expect(std.mem.find(u8, line, std.fs.path.dirname(socket).?) != null);
        }
    }
    const settings = try render(alloc, .zh, error.DaemonProfileSettingsInvalid, "UnknownField");
    defer alloc.free(settings);
    try std.testing.expectEqualStrings("reirin: UnknownField\n", settings);
    const unknown = try render(alloc, .en, error.OutOfMemory, null);
    defer alloc.free(unknown);
    try std.testing.expectEqualStrings("reirin: OutOfMemory\n", unknown);
    try std.testing.expect(terminal(error.DaemonDirectoryUnsafe) and terminal(error.DaemonProfileSettingsInvalid));
    try std.testing.expect(!terminal(error.DaemonConnectTimeout) and !terminal(error.DaemonVersionMismatch));
}
