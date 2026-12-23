const catalog = @import("../catalog.zig");
const Translation = catalog.Translation;

/// Human OAuth callback copy only. Product names, HTTP metadata, and provider
/// responses are not translated; callback markup remains owned by auth.
pub const Messages = catalog.Catalog(.{
    .authorization_complete = Translation{ .en = "Authorization complete", .zh = "授权完成", .ja = "認証が完了しました" },
    .returning_to_reirin = Translation{ .en = "Returning you to reirin. You can close this tab.", .zh = "正在返回 reirin。你可以关闭此标签页。", .ja = "reirin に戻ります。このタブを閉じてもかまいません。" },
    .authorization_failed = Translation{ .en = "Authorization failed", .zh = "授权失败", .ja = "認証に失敗しました" },
    .return_for_details = Translation{ .en = "Return to reirin for details.", .zh = "请返回 reirin 查看详情。", .ja = "詳細は reirin に戻って確認してください。" },
});

pub const Msg = Messages.Msg;
pub const text = Messages.text;
