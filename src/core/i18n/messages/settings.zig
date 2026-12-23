const catalog = @import("../catalog.zig");
const Translation = catalog.Translation;

/// Settings menu chrome and the Language row.
pub const Messages = catalog.Catalog(.{
    .title = Translation{ .en = "Settings {d}", .zh = "设置 {d}", .ja = "設定 {d}" },
    .category_all = Translation{ .en = "All", .zh = "全部", .ja = "すべて" },
    .category_interface = Translation{ .en = "Interface", .zh = "界面", .ja = "インターフェース" },
    .category_agent = Translation{ .en = "Agent", .zh = "智能体", .ja = "エージェント" },
    .category_advanced = Translation{ .en = "Advanced", .zh = "高级", .ja = "詳細" },
    .category_project = Translation{ .en = "Project", .zh = "项目", .ja = "プロジェクト" },
    .empty = Translation{ .en = "No settings found.", .zh = "未找到设置。", .ja = "設定が見つかりません。" },
    .exit_confirm = Translation{ .en = "press ctrl+c again to exit", .zh = "再按一次 ctrl+c 退出", .ja = "もう一度 ctrl+c を押すと終了します" },
    .hint_change_wide = Translation{
        .en = "↑↓ navigate     tab category     ←→ change     esc close",
        .zh = "↑↓ 导航     tab 分类     ←→ 更改     esc 关闭",
        .ja = "↑↓ 移動     tab カテゴリ     ←→ 変更     esc 閉じる",
    },
    .hint_change_medium = Translation{
        .en = "↑↓ navigate  tab category  ←→ change  esc close",
        .zh = "↑↓ 导航  tab 分类  ←→ 更改  esc 关闭",
        .ja = "↑↓ 移動  tab カテゴリ  ←→ 変更  esc 閉じる",
    },
    .hint_change_compact = Translation{
        .en = "↑↓ move  tab category  ←→ change  esc",
        .zh = "↑↓ 移动  tab 分类  ←→ 更改  esc",
        .ja = "↑↓ 移動  tab カテゴリ  ←→ 変更  esc",
    },
    .hint_change_short = Translation{
        .en = "tab category  ←→ change  esc",
        .zh = "tab 分类  ←→ 更改  esc",
        .ja = "tab カテゴリ  ←→ 変更  esc",
    },
    .hint_change_minimal = Translation{ .en = "tab ←→ esc", .zh = "tab ←→ esc", .ja = "tab ←→ esc" },
    .hint_preview_wide = Translation{
        .en = "↑↓ navigate     tab category     ←→ preview     enter apply     esc close",
        .zh = "↑↓ 导航     tab 分类     ←→ 预览     enter 应用     esc 关闭",
        .ja = "↑↓ 移動     tab カテゴリ     ←→ プレビュー     enter 適用     esc 閉じる",
    },
    .hint_preview_medium = Translation{
        .en = "↑↓ navigate  tab category  ←→ preview  enter apply  esc close",
        .zh = "↑↓ 导航  tab 分类  ←→ 预览  enter 应用  esc 关闭",
        .ja = "↑↓ 移動  tab カテゴリ  ←→ プレビュー  enter 適用  esc 閉じる",
    },
    .hint_preview_compact = Translation{
        .en = "↑↓ move  tab category  ←→ preview  enter apply  esc",
        .zh = "↑↓ 移动  tab 分类  ←→ 预览  enter 应用  esc",
        .ja = "↑↓ 移動  tab カテゴリ  ←→ プレビュー  enter 適用  esc",
    },
    .hint_preview_short = Translation{
        .en = "←→ preview  enter apply  esc",
        .zh = "←→ 预览  enter 应用  esc",
        .ja = "←→ プレビュー  enter 適用  esc",
    },
    .hint_preview_minimal = Translation{ .en = "←→ enter esc", .zh = "←→ enter esc", .ja = "←→ enter esc" },
    .language_label = Translation{ .en = "Language", .zh = "语言", .ja = "言語" },
    .language_description = Translation{
        .en = "Choose the interface and reply language. Auto follows your system for the interface and your message for replies.",
        .zh = "选择界面和回复语言。自动模式下，界面跟随系统，回复使用消息的语言。",
        .ja = "表示言語と返信言語を選びます。自動では、表示はシステムに、返信はメッセージの言語に合わせます。",
    },
    .language_auto = Translation{ .en = "auto", .zh = "自动", .ja = "自動" },
    // Endonyms: each language keeps its own name in every locale.
    .language_en = Translation{ .en = "English", .zh = "English", .ja = "English" },
    .language_zh = Translation{ .en = "中文", .zh = "中文", .ja = "中文" },
    .language_ja = Translation{ .en = "日本語", .zh = "日本語", .ja = "日本語" },
    .language_auto_description = Translation{
        .en = "Follow the system locale for the interface and reply in the language of each message",
        .zh = "界面跟随系统区域设置，回复使用每条消息的语言",
        .ja = "表示はシステムのロケールに従い、返信は各メッセージの言語に合わせます",
    },
    .language_en_description = Translation{
        .en = "Show the interface in English and reply in English",
        .zh = "界面使用英语，并用英语回复",
        .ja = "英語で表示し、英語で返信します",
    },
    .language_zh_description = Translation{
        .en = "Show the interface in Chinese and reply in Chinese",
        .zh = "界面使用中文，并用中文回复",
        .ja = "中国語で表示し、中国語で返信します",
    },
    .language_ja_description = Translation{
        .en = "Show the interface in Japanese and reply in Japanese",
        .zh = "界面使用日语，并用日语回复",
        .ja = "日本語で表示し、日本語で返信します",
    },
});

pub const Msg = Messages.Msg;
pub const text = Messages.text;
pub const format = Messages.format;
