const catalog = @import("../catalog.zig");
const Translation = catalog.Translation;

pub const Messages = catalog.Catalog(.{
    .call_running = Translation{ .en = "  running", .zh = "  运行中", .ja = "  実行中" },
    .call_failed = Translation{ .en = "  failed", .zh = "  失败", .ja = "  失敗" },
});

pub const Msg = Messages.Msg;
pub const text = Messages.text;
pub const format = Messages.format;
