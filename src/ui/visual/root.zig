//! Visual blocks in the TUI: the compact inline transcript card and the
//! interactive full-screen viewer.
pub const inline_card = @import("inline_card.zig");
pub const viewer = @import("viewer.zig");

test {
    _ = @import("draw.zig");
    _ = @import("scene.zig");
    _ = inline_card;
    _ = viewer;
}
