//! Explicit helper test discovery without duplicating named module sources.
//! Keep test-bearing file ownership in sync with src/test_discovery.json.

const builtin = @import("builtin");

comptime {
    _ = @import("protected_pids.zig");
    _ = @import("control.zig");
    _ = @import("image.zig");
    _ = @import("journal.zig");
    _ = @import("local_server.zig");
    _ = @import("observe.zig");
    _ = @import("platform/macos.zig");
    // Non-Windows AArch64 cannot compile the Windows calling convention.
    // Keep the platform-independent Windows tests covered on x86_64 hosts.
    if (builtin.cpu.arch == .x86_64 or builtin.os.tag == .windows) {
        _ = @import("platform/windows.zig");
        _ = @import("platform/windows_uia.zig");
        _ = @import("platform/windows_uia_abi.zig");
        _ = @import("platform/windows_virtual.zig");
    }
    _ = @import("platform/windows_preview.zig");
    _ = @import("server.zig");
    if (builtin.os.tag == .linux) {
        _ = @import("platform/atspi.zig");
        _ = @import("platform/dbus.zig");
        _ = @import("platform/x11.zig");
    }
}
