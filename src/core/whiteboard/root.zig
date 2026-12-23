//! Shared interactive whiteboard domain: spatial state, blueprint PNG
//! rasterization, OpenAI-compatible HTTP ASR transcription, and live
//! active-model Co-Drawer orchestration.

pub const state = @import("state.zig");
pub const raster = @import("raster.zig");
pub const asr = @import("asr.zig");
pub const codraw = @import("codraw.zig");

pub const WhiteboardStore = state.WhiteboardStore;
pub const Box = state.Box;
pub const Edge = state.Edge;
pub const Owner = state.Owner;

test {
    _ = state;
    _ = raster;
    _ = asr;
    _ = codraw;
}
