const catalog = @import("../catalog.zig");
const Translation = catalog.Translation;

pub const Messages = catalog.Catalog(.{
    .cloud_review_fallback = Translation{
        .en = "Cloud review unavailable; using model review.",
        .zh = "云端审查暂不可用，改用模型审查。",
        .ja = "クラウドレビューを利用できないため、モデルレビューを使用します。",
    },
    .mode_ask = Translation{ .en = "ask", .zh = "询问", .ja = "確認" },
    .mode_auto = Translation{ .en = "auto", .zh = "自动", .ja = "自動" },
    .mode_full_access = Translation{ .en = "full access", .zh = "完全访问", .ja = "フルアクセス" },
    .full_access_warning = Translation{
        .en = "Full access enabled: reirin permission checks disabled",
        .zh = "已启用完全访问：reirin 权限检查已禁用",
        .ja = "フルアクセスが有効です：reirin の権限チェックは無効です",
    },
    // The status row already names the mode on its left; its right side adds
    // only what the mode means, longest first.
    .full_access_status_detail = Translation{ .en = "⚠ permission checks off", .zh = "⚠ 权限检查已关闭", .ja = "⚠ 権限チェックはオフ" },
    .full_access_status_compact = Translation{ .en = "⚠ checks off", .zh = "⚠ 检查已关闭", .ja = "⚠ チェックオフ" },
});

pub const Msg = Messages.Msg;
pub const text = Messages.text;
pub const format = Messages.format;
