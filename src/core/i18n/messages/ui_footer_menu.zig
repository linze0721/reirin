const std = @import("std");
const catalog = @import("../catalog.zig");
const Locale = @import("../i18n.zig").Locale;
const Translation = catalog.Translation;

pub const Messages = blk: {
    @setEvalBranchQuota(100_000);
    break :blk catalog.Catalog(.{
        .workspace_recovery = Translation{ .en = "Workspace recovery", .zh = "工作区恢复", .ja = "ワークスペースの復旧" },
        .head_d = Translation{ .en = "head {d}", .zh = "当前节点 {d}", .ja = "ヘッド {d}" },
        .fork_session = Translation{ .en = "Fork session", .zh = "分支会话", .ja = "セッションを分岐" },
        .session_tree = Translation{ .en = "Session tree", .zh = "会话树", .ja = "セッションツリー" },
        .search_up_down_select_enter_fork_esc_cancel = Translation{ .en = "Search  Up/Down select  Enter fork  Esc cancel", .zh = "搜索  Up/Down 选择  Enter 分支  Esc 取消", .ja = "検索  Up/Down 選択  Enter 分岐  Esc キャンセル" },
        .search_tab_filter_left_right_fold_enter_choose_esc_cancel = Translation{ .en = "Search  Tab filter  Left/Right fold  Enter choose  Esc cancel", .zh = "搜索  Tab 筛选  Left/Right 折叠  Enter 选择  Esc 取消", .ja = "検索  Tab 絞り込み  Left/Right 折り畳み  Enter 選択  Esc キャンセル" },
        .search_backups_up_down_select_enter_recover_esc_cancel = Translation{ .en = "Search backups  Up/Down select  Enter recover  Esc cancel", .zh = "搜索备份  Up/Down 选择  Enter 恢复  Esc 取消", .ja = "バックアップを検索  Up/Down 選択  Enter 復旧  Esc キャンセル" },
        .no_matching_recovery_backups = Translation{ .en = "No matching recovery backups", .zh = "没有匹配的恢复备份", .ja = "一致する復旧用バックアップがありません" },
        .no_matching_conversation_entries = Translation{ .en = "No matching conversation entries", .zh = "没有匹配的对话条目", .ja = "一致する会話項目がありません" },
        .d_workspace_entries_will_change_files_may_be_overwritten_or_removed = Translation{ .en = "{d} workspace entries will change; files may be overwritten or removed.", .zh = "将更改 {d} 个工作区条目；文件可能被覆盖或移除。", .ja = "ワークスペースの {d} 項目が変更されます。ファイルは上書きまたは削除される可能性があります。" },
        .select_how_to_continue_no_files_changed = Translation{ .en = "Select how to continue (no files changed)", .zh = "选择继续方式（尚未更改文件）", .ja = "続行方法を選択（ファイルの変更なし）" },
        .continue_conversation_only_keep_workspace_files = Translation{ .en = "Continue conversation only; keep workspace files", .zh = "仅继续对话；保留工作区文件", .ja = "会話のみ続行し、ワークスペースのファイルを保持" },
        .restore_workspace_files_and_continue = Translation{ .en = "Restore workspace files and continue...", .zh = "恢复工作区文件并继续...", .ja = "ワークスペースのファイルを復元して続行..." },
        .workspace_restore_unavailable_at_this_entry = Translation{ .en = "Workspace restore unavailable at this entry", .zh = "此条目无法恢复工作区", .ja = "この項目ではワークスペースを復元できません" },
        .entry_unavailable = Translation{ .en = "Entry unavailable", .zh = "条目不可用", .ja = "項目を利用できません" },
        .restore_skips_git_ignored_hard_linked_and_oversized_paths_git_and_runtime_state = Translation{ .en = "Restore skips Git-ignored, hard-linked and oversized paths, Git and runtime state.", .zh = "恢复将跳过 Git 忽略项、硬链接和超大路径，以及 Git 和运行时状态。", .ja = "復元では Git の無視対象、ハードリンク、サイズ超過のパス、Git とランタイムの状態を除外します。" },
        .up_down_choose_enter_continue_esc_back = Translation{ .en = "Up/Down choose  Enter continue  Esc back", .zh = "Up/Down 选择  Enter 继续  Esc 返回", .ja = "Up/Down 選択  Enter 続行  Esc 戻る" },
        .stop_external_writers_before_preparing_a_restore_preview = Translation{ .en = "Stop external writers before preparing a restore preview", .zh = "准备恢复预览前请停止外部写入", .ja = "復元プレビューの準備前に外部の書き込みを停止" },
        .stop_other_sessions_shells_and_editors_writing_this_workspace = Translation{ .en = "Stop other sessions, shells and editors writing this workspace.", .zh = "请停止向此工作区写入的其他会话、终端和编辑器。", .ja = "このワークスペースに書き込む他のセッション、シェル、エディターを停止してください。" },
        .no_new_restore_scan_starts_until_you_attest = Translation{ .en = "No new restore scan starts until you attest.", .zh = "确认前不会启动新的恢复扫描。", .ja = "確認するまで新しい復元スキャンは開始しません。" },
        .type_stopped_to_attest_writers_are_stopped_and_prepare_a_preview = Translation{ .en = "Type STOPPED to attest writers are stopped and prepare a preview.", .zh = "输入 STOPPED 确认写入已停止并准备预览。", .ja = "STOPPED を入力して書き込みの停止を確認し、プレビューを準備します。" },
        .esc_cancels_preparing_a_preview_does_not_overwrite_workspace_files = Translation{ .en = "Esc cancels. Preparing a preview does not overwrite workspace files.", .zh = "Esc 取消。准备预览不会覆盖工作区文件。", .ja = "Esc でキャンセル。プレビューの準備ではワークスペースのファイルを上書きしません。" },
        .confirm_workspace_restore = Translation{ .en = "Confirm workspace restore", .zh = "确认恢复工作区", .ja = "ワークスペースの復元を確認" },
        .existing_files_may_be_overwritten_or_removed = Translation{ .en = "Existing files may be overwritten or removed.", .zh = "现有文件可能被覆盖或移除。", .ja = "既存のファイルは上書きまたは削除される可能性があります。" },
        .keep_other_sessions_shells_and_editors_stopped_until_restore_finishes = Translation{ .en = "Keep other sessions, shells and editors stopped until restore finishes.", .zh = "恢复完成前请保持其他会话、终端和编辑器停止写入。", .ja = "復元が完了するまで他のセッション、シェル、エディターを停止したままにしてください。" },
        .type_restore_to_replace_the_previewed_files_esc_cancels = Translation{ .en = "Type RESTORE to replace the previewed files; Esc cancels.", .zh = "输入 RESTORE 替换预览中的文件；Esc 取消。", .ja = "RESTORE を入力するとプレビューしたファイルを置き換えます。Esc でキャンセル。" },
        .a_durable_backup_and_journal_are_required_before_any_overwrite = Translation{ .en = "A durable backup and journal are required before any overwrite.", .zh = "任何覆盖操作前都需要持久备份和日志。", .ja = "上書きの前に永続的なバックアップとジャーナルが必要です。" },
        .status_line = Translation{ .en = "Status line", .zh = "状态栏", .ja = "ステータス行" },
        .usage_unavailable_press_r_to_retry = Translation{ .en = "Usage unavailable  press r to retry", .zh = "用量不可用  按 r 重试", .ja = "使用量を利用できません  r で再試行" },
        .loading_usage = Translation{ .en = "Loading usage", .zh = "正在加载用量", .ja = "使用量を読み込み中" },
        .no_model_usage_in_this_scope = Translation{ .en = "No model usage in this scope.", .zh = "此范围内没有模型用量。", .ja = "この範囲にモデルの使用量はありません。" },
        .usage = Translation{ .en = "Usage", .zh = "用量", .ja = "使用量" },
        .usage_unavailable = Translation{ .en = "Usage unavailable", .zh = "用量不可用", .ja = "使用量を利用できません" },
        .s_tokens_s = Translation{ .en = "{s} tokens  {s}", .zh = "{s} 词元  {s}", .ja = "{s} トークン  {s}" },
        .usage_summary_unavailable = Translation{ .en = "Usage summary unavailable", .zh = "用量摘要不可用", .ja = "使用量の概要を利用できません" },
        .session_activity = Translation{ .en = "Session activity", .zh = "会话活动", .ja = "セッションのアクティビティ" },
        .api_s_wall_s = Translation{ .en = "API {s}  Wall {s}", .zh = "API {s}  总耗时 {s}", .ja = "API {s}  経過時間 {s}" },
        .unavailable = Translation{ .en = "Unavailable", .zh = "不可用", .ja = "利用不可" },
        .session_timing_unavailable = Translation{ .en = "Session timing unavailable", .zh = "会话计时不可用", .ja = "セッションの所要時間を利用できません" },
        .code_d_d = Translation{ .en = "Code +{d}  -{d}", .zh = "代码 +{d}  -{d}", .ja = "コード +{d}  -{d}" },
        .code_activity_unavailable = Translation{ .en = "Code activity unavailable", .zh = "代码活动不可用", .ja = "コードのアクティビティを利用できません" },
        .refresh_failed_showing_previous_data = Translation{ .en = "Refresh failed  showing previous data", .zh = "刷新失败  显示先前数据", .ja = "更新に失敗  前回のデータを表示" },
        .tracking_has_not_started = Translation{ .en = "Tracking has not started", .zh = "尚未开始记录", .ja = "記録はまだ開始されていません" },
        .partial_data = Translation{ .en = "Partial data", .zh = "部分数据", .ja = "一部のデータ" },
        .partial_data_some_usage_may_be_missing = Translation{ .en = "Partial data  some usage may be missing", .zh = "部分数据  某些用量可能缺失", .ja = "一部のデータ  使用量に欠落の可能性" },
        .local_reirin_activity = Translation{ .en = "Local reirin activity", .zh = "本地 reirin 活动", .ja = "ローカルの reirin アクティビティ" },
        .tokens = Translation{ .en = "tokens", .zh = "词元", .ja = "トークン" },
        .tokens_unknown = Translation{ .en = "tokens unknown", .zh = "词元数未知", .ja = "トークン数不明" },
        .spent = Translation{ .en = "spent", .zh = "花费", .ja = "費用" },
        .spend_unknown = Translation{ .en = "spend unknown", .zh = "花费未知", .ja = "費用不明" },
        .planner = Translation{ .en = "Planner", .zh = "规划器", .ja = "プランナー" },
        .review = Translation{ .en = "Review", .zh = "代码审查", .ja = "レビュー" },
        .retro = Translation{ .en = "Retro", .zh = "复盘", .ja = "振り返り" },
        .input = Translation{ .en = "input", .zh = "输入", .ja = "入力" },
        .output = Translation{ .en = "output", .zh = "输出", .ja = "出力" },
        .reasoning = Translation{ .en = "reasoning", .zh = "推理", .ja = "推論" },
        .reasoning_unavailable = Translation{ .en = "Reasoning unavailable", .zh = "推理用量不可用", .ja = "推論の使用量を利用できません" },
        .cache_read = Translation{ .en = "cache read", .zh = "缓存读取", .ja = "キャッシュ読取" },
        .cache_write = Translation{ .en = "cache write", .zh = "缓存写入", .ja = "キャッシュ書込" },
        .models = Translation{ .en = "Models", .zh = "模型", .ja = "モデル" },
        .models_d = Translation{ .en = "Models {d}", .zh = "模型 {d}", .ja = "モデル {d}" },
        .model = Translation{ .en = "Model", .zh = "模型", .ja = "モデル" },
        .tokens_57 = Translation{ .en = "Tokens", .zh = "词元", .ja = "トークン" },
        .share = Translation{ .en = "Share", .zh = "占比", .ja = "割合" },
        .spend = Translation{ .en = "Spend", .zh = "花费", .ja = "費用" },
        .input_s_output_s_cache_s_s_reasoning_s_requests_s_s = Translation{ .en = "Input {s}  Output {s}  Cache {s}/{s}  Reasoning {s}  Requests {s}  {s}", .zh = "输入 {s}  输出 {s}  缓存 {s}/{s}  推理 {s}  请求 {s}  {s}", .ja = "入力 {s}  出力 {s}  キャッシュ {s}/{s}  推論 {s}  リクエスト {s}  {s}" },
        .n_a = Translation{ .en = "n/a", .zh = "不适用", .ja = "該当なし" },
        .usage_details_unavailable = Translation{ .en = "Usage details unavailable", .zh = "用量详情不可用", .ja = "使用量の詳細を利用できません" },
        .requests_unavailable = Translation{ .en = "Requests unavailable", .zh = "请求次数不可用", .ja = "リクエスト数を利用できません" },
        .request = Translation{ .en = "request", .zh = "次请求", .ja = "リクエスト" },
        .requests = Translation{ .en = "requests", .zh = "次请求", .ja = "リクエスト" },
        .workspace = Translation{ .en = "Workspace", .zh = "工作区", .ja = "ワークスペース" },
        .primary = Translation{ .en = "Primary", .zh = "主目录", .ja = "メイン" },
        .d_d_saved_roots_suppressed = Translation{ .en = "{d} / {d}  Saved roots suppressed", .zh = "{d} / {d}  已忽略保存的根目录", .ja = "{d} / {d}  保存済みルートは抑制中" },
        .additional_directories = Translation{ .en = "Additional directories", .zh = "附加目录", .ja = "追加ディレクトリ" },
        .add_directory = Translation{ .en = "Add directory…", .zh = "添加目录…", .ja = "ディレクトリを追加…" },
        .grant_access_to_another_directory = Translation{ .en = "Grant access to another directory", .zh = "授予另一目录的访问权限", .ja = "別のディレクトリへのアクセスを許可" },
        .clear_saved_directories = Translation{ .en = "Clear saved directories", .zh = "清除保存的目录", .ja = "保存済みディレクトリを消去" },
        .remove_every_saved_additional_directory = Translation{ .en = "Remove every saved additional directory", .zh = "移除所有保存的附加目录", .ja = "保存済みの追加ディレクトリをすべて削除" },
        .active = Translation{ .en = "Active", .zh = "已启用", .ja = "有効" },
        .inactive = Translation{ .en = "Inactive", .zh = "未启用", .ja = "無効" },
        .saved_launch = Translation{ .en = "Saved + launch", .zh = "已保存 + 启动参数", .ja = "保存済み + 起動時指定" },
        .saved = Translation{ .en = "Saved", .zh = "已保存", .ja = "保存済み" },
        .launch_only = Translation{ .en = "Launch only", .zh = "仅启动参数", .ja = "起動時指定のみ" },
        .session = Translation{ .en = "Session", .zh = "会话", .ja = "セッション" },
        .d_h_d_m_d_s = Translation{ .en = "{d}h {d}m {d}s", .zh = "{d}小时 {d}分 {d}秒", .ja = "{d}時間 {d}分 {d}秒" },
        .d_m_d_s = Translation{ .en = "{d}m {d}s", .zh = "{d}分 {d}秒", .ja = "{d}分 {d}秒" },
        .d_s = Translation{ .en = "{d}s", .zh = "{d}秒", .ja = "{d}秒" },
        .count_30_days = Translation{ .en = "30 days", .zh = "30天", .ja = "30日" },
        .count_7_days = Translation{ .en = "7 days", .zh = "7天", .ja = "7日" },
        .count_24_hours = Translation{ .en = "24 hours", .zh = "24小时", .ja = "24時間" },
        .filter_conversation = Translation{ .en = "conversation", .zh = "对话", .ja = "会話" },
        .filter_users = Translation{ .en = "users", .zh = "用户", .ja = "ユーザー" },
        .filter_labeled = Translation{ .en = "labeled", .zh = "已标记", .ja = "ラベル付き" },
        .filter_all = Translation{ .en = "all", .zh = "全部", .ja = "すべて" },
        .entry_user = Translation{ .en = "user", .zh = "用户", .ja = "ユーザー" },
        .entry_assistant = Translation{ .en = "assistant", .zh = "助手", .ja = "アシスタント" },
        .entry_tool = Translation{ .en = "tool", .zh = "工具", .ja = "ツール" },
        .entry_checkpoint = Translation{ .en = "checkpoint", .zh = "检查点", .ja = "チェックポイント" },
        .entry_completed = Translation{ .en = "completed", .zh = "已完成", .ja = "完了" },
        .entry_summary = Translation{ .en = "summary", .zh = "摘要", .ja = "要約" },
        .entry_backup = Translation{ .en = "backup", .zh = "备份", .ja = "バックアップ" },
    });
};

pub const Msg = Messages.Msg;
pub const text = Messages.text;
pub const format = Messages.format;

/// Writes a localized format directly into caller-provided storage.
pub fn bufPrint(buf: []u8, locale: Locale, comptime msg: Msg, args: anytype) std.fmt.BufPrintError![]u8 {
    switch (locale) {
        inline else => |selected| return std.fmt.bufPrint(buf, comptime Messages.text(selected, msg), args),
    }
}

/// Returns caller-owned formatted text.
pub fn allocPrint(alloc: std.mem.Allocator, locale: Locale, comptime msg: Msg, args: anytype) std.mem.Allocator.Error![]u8 {
    switch (locale) {
        inline else => |selected| return std.fmt.allocPrint(alloc, comptime Messages.text(selected, msg), args),
    }
}
