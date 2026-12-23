const catalog = @import("../catalog.zig");
const Translation = catalog.Translation;

/// Generated Markdown presentation chrome, never assistant-authored content.
pub const Messages = catalog.Catalog(.{
    .image = Translation{ .en = "image", .zh = "图片", .ja = "画像" },
});

pub const Msg = Messages.Msg;
pub const text = Messages.text;
pub const format = Messages.format;
