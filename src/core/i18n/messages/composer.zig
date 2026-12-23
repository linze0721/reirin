const catalog = @import("../catalog.zig");
const Translation = catalog.Translation;

/// Composer-adjacent startup copy: the welcome line above the first prompt.
/// One sentence naming the one primary action: typing a request.
pub const Messages = catalog.Catalog(.{
    .welcome_action = Translation{ .en = "Type a request below to get started.", .zh = "在下方输入请求即可开始。", .ja = "下に依頼を入力して始めましょう。" },
});

pub const Msg = Messages.Msg;
pub const text = Messages.text;
pub const format = Messages.format;
