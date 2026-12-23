const catalog = @import("../catalog.zig");
const Translation = catalog.Translation;

pub const Messages = catalog.Catalog(.{
    .files_unavailable = Translation{ .en = "Files unavailable. tab to retry; esc to dismiss.", .zh = "文件不可用。按 tab 重试；按 esc 关闭。", .ja = "ファイルを利用できません。tab で再試行、esc で閉じます。" },
    .directory_unavailable = Translation{ .en = "Directory unavailable. tab to retry; esc to dismiss.", .zh = "目录不可用。按 tab 重试；按 esc 关闭。", .ja = "ディレクトリを利用できません。tab で再試行、esc で閉じます。" },
    .selection_unavailable = Translation{ .en = "Selection unavailable. navigate to choose; tab to retry.", .zh = "所选项不可用。请移动选择；按 tab 重试。", .ja = "選択項目を利用できません。移動して選択し、tab で再試行してください。" },
});

pub const Msg = Messages.Msg;
pub const text = Messages.text;
pub const format = Messages.format;
