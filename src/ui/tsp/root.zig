//! Stencil Tern Surface Protocol (TSP) native inline and screen TUI backend.
pub const utf16 = @import("utf16.zig");
pub const protocol = @import("protocol.zig");
pub const probe = @import("probe.zig");
pub const visual_bridge = @import("visual_bridge.zig");
pub const transcript_projector = @import("transcript_projector.zig");
pub const chrome_projector = @import("chrome_projector.zig");
pub const app_bridge = @import("app_bridge.zig");
pub const session = @import("session.zig");

test {
    _ = utf16;
    _ = protocol;
    _ = probe;
    _ = visual_bridge;
    _ = transcript_projector;
    _ = chrome_projector;
    _ = session;
}
