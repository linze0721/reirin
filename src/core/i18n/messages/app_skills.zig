const catalog = @import("../catalog.zig");
const Translation = catalog.Translation;

pub const Messages = catalog.Catalog(.{
    .path = Translation{
        .en = "reirin workspace roots are auto-discovered from .reirin/skills and skills/.\n" ++
            "reirin managed install root: {s}\n" ++
            "compatibility roots are auto-discovered from workspace and home (.opencode/.codex/.claude/.agents/.claw).",
        .zh = "reirin 会自动从 .reirin/skills 和 skills/ 发现工作区技能目录。\n" ++
            "reirin 管理的安装目录：{s}\n" ++
            "兼容目录会自动从工作区和主目录中发现（.opencode/.codex/.claude/.agents/.claw）。",
        .ja = "reirin は .reirin/skills と skills/ からワークスペースのスキルディレクトリを自動検出します。\n" ++
            "reirin 管理のインストール先：{s}\n" ++
            "互換ディレクトリはワークスペースとホームから自動検出されます（.opencode/.codex/.claude/.agents/.claw）。",
    },
    .usage = Translation{
        .en = "usage: /skills [list|add|install|show|create|remove|path] [name|url|path]",
        .zh = "用法：/skills [list|add|install|show|create|remove|path] [name|url|path]",
        .ja = "使い方: /skills [list|add|install|show|create|remove|path] [name|url|path]",
    },
    .skill_not_found = Translation{
        .en = "Skill '{s}' not found.",
        .zh = "未找到技能 '{s}'。",
        .ja = "スキル '{s}' が見つかりません。",
    },
    .install_failed = Translation{
        .en = "Failed to install. Check the source path or URL and try again.",
        .zh = "安装失败。请检查来源路径或 URL，然后重试。",
        .ja = "インストールに失敗しました。ソースのパスまたは URL を確認して再試行してください。",
    },
    .repository_skill_not_found = Translation{
        .en = "Skill '{s}' not found in the repository.",
        .zh = "仓库中未找到技能 '{s}'。",
        .ja = "リポジトリにスキル '{s}' が見つかりません。",
    },
    .no_skills = Translation{
        .en = "No skills found (no SKILL.md files).",
        .zh = "未找到技能（没有 SKILL.md 文件）。",
        .ja = "スキルが見つかりません（SKILL.md ファイルがありません）。",
    },
    .invalid_skill_name = Translation{
        .en = "Invalid skill name. Use a single directory name without '/' or '\\'.",
        .zh = "技能名称无效。请使用不含 '/' 或 '\\' 的单个目录名。",
        .ja = "スキル名が無効です。'/' または '\\' を含まない単一のディレクトリ名を使用してください。",
    },
    .created = Translation{
        .en = "Created {s}",
        .zh = "已创建 {s}",
        .ja = "{s} を作成しました",
    },
    .not_managed = Translation{
        .en = "Skill '{s}' comes from {s}{s}, not the reirin managed install root. Remove it from {s}.",
        .zh = "技能 '{s}' 来自 {s}{s}，而非 reirin 管理的安装目录。请从 {s} 移除。",
        .ja = "スキル '{s}' は {s}{s} にあり、reirin 管理のインストール先にはありません。{s} から削除してください。",
    },
    .remove_failed = Translation{
        .en = "Failed to remove skill '{s}'.",
        .zh = "无法移除技能 '{s}'。",
        .ja = "スキル '{s}' の削除に失敗しました。",
    },
    .removed = Translation{
        .en = "Removed skill '{s}'.",
        .zh = "已移除技能 '{s}'。",
        .ja = "スキル '{s}' を削除しました。",
    },
    .workspace_source_prefix = Translation{ .en = "workspace ", .zh = "工作区 ", .ja = "ワークスペース " },
    .global_source_prefix = Translation{ .en = "global ", .zh = "全局 ", .ja = "グローバル " },
    .requested_loaded = Translation{ .en = "{d} requested skill{s} loaded", .zh = "已加载 {d} 个请求的技能{s}", .ja = "リクエストしたスキルを {d} 個{s}読み込みました" },
    .requested_failed = Translation{ .en = "Requested skills  {d} loaded  {d} failed (ctrl+o for details)", .zh = "请求的技能  已加载 {d} 个  失败 {d} 个（按 ctrl+o 查看详情）", .ja = "リクエストしたスキル  {d} 個読み込み  {d} 個失敗（ctrl+o で詳細）" },
    .loaded_row = Translation{ .en = "Loaded skill {s}", .zh = "已加载技能 {s}", .ja = "スキル {s} を読み込みました" },
    .failed_row = Translation{ .en = "Could not load {s}", .zh = "无法加载 {s}", .ja = "{s} を読み込めませんでした" },
    .failed_detail_row = Translation{ .en = "Could not load {s}: {s}", .zh = "无法加载 {s}：{s}", .ja = "{s} を読み込めませんでした：{s}" },
    .ambiguous_row = Translation{ .en = "ambiguous name", .zh = "名称不明确", .ja = "名前が曖昧です" },
    .explicit_missing = Translation{ .en = "Skill \"{s}\" was not found at advertised location \"{s}\". Refresh available skills and retry with an advertised name and location.", .zh = "技能 \"{s}\" 在已公布的位置 \"{s}\" 未找到。请刷新可用技能，并使用已公布的名称和位置重试。", .ja = "スキル \"{s}\" は公開された場所 \"{s}\" に見つかりません。利用可能なスキルを更新し、公開された名前と場所で再試行してください。" },
    .explicit_mismatch = Translation{ .en = "Skill \"{s}\" does not match the skill advertised at location \"{s}\". Refresh available skills and retry with an advertised name and location.", .zh = "技能 \"{s}\" 与位置 \"{s}\" 公布的技能不匹配。请刷新可用技能，并使用已公布的名称和位置重试。", .ja = "スキル \"{s}\" は場所 \"{s}\" に公開されたスキルと一致しません。利用可能なスキルを更新し、公開された名前と場所で再試行してください。" },
    .explicit_ambiguous = Translation{ .en = "Skill \"{s}\" is ambiguous. Retry with the name and one advertised location: ", .zh = "技能 \"{s}\" 的名称不明确。请使用名称和一个已公布的位置重试：", .ja = "スキル \"{s}\" の名前が曖昧です。名前と公開された場所のいずれかを指定して再試行してください：" },
    .explicit_incomplete = Translation{ .en = "Complete instructions were not loaded.", .zh = "未加载完整说明。", .ja = "完全な指示を読み込めませんでした。" },
    .explicit_limit = Translation{ .en = "Complete instructions were not loaded: {s} observed {d} bytes, effective limit {d} bytes ({s}). Override with --context-limit {s}=BYTES|off.", .zh = "未加载完整说明：{s} 检测到 {d} 字节，有效限制为 {d} 字节（{s}）。可使用 --context-limit {s}=BYTES|off 覆盖。", .ja = "完全な指示を読み込めませんでした：{s} は {d} バイト、有効な上限は {d} バイト（{s}）です。--context-limit {s}=BYTES|off で変更できます。" },
    .explicit_result_limit = Translation{ .en = "Complete skill content exceeds max_tool_result_bytes ({d} bytes). No complete instructions were loaded.", .zh = "完整技能内容超过 max_tool_result_bytes（{d} 字节）。未加载完整说明。", .ja = "完全なスキル内容が max_tool_result_bytes（{d} バイト）を超えています。完全な指示を読み込めませんでした。" },
    .limit_compiled = Translation{ .en = "compiled default", .zh = "编译默认值", .ja = "コンパイル時の既定値" },
    .limit_global = Translation{ .en = "global settings", .zh = "全局设置", .ja = "グローバル設定" },
    .limit_workspace = Translation{ .en = "workspace settings", .zh = "工作区设置", .ja = "ワークスペース設定" },
    .limit_command = Translation{ .en = "command line", .zh = "命令行", .ja = "コマンドライン" },
});

pub const Msg = Messages.Msg;
pub const text = Messages.text;
pub const format = Messages.format;
