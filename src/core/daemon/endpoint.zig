//! Private, per-user daemon transport. Streams own their OS handles; listeners
//! own the single-instance lock and endpoint until close().
const builtin = @import("builtin");
const platform = if (builtin.os.tag == .windows)
    @import("endpoint_windows.zig")
else
    @import("endpoint_unix.zig");

pub const Stream = platform.Stream;
pub const Listener = platform.Listener;
pub const connect = platform.connect;
/// Returns an owned UTF-8 endpoint name. The caller frees it with alloc.
pub const path = platform.path;
/// Returns the owned Unix anchor runtime directory shared by every daemon for
/// this HOME. The caller frees it with alloc.
pub const anchorDir = platform.anchorDir;

test {
    @import("std").testing.refAllDecls(platform);
}
