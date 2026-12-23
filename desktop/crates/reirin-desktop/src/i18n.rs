//! Desktop chrome strings in English, Chinese and Japanese (architecture D8). Text that comes
//! from the daemon (block text, interaction titles, settings labels, command descriptions,
//! error messages) is already localized for the connection; this catalog covers only what the
//! desktop draws itself.
//!
//! Keys are `area.item` literals at the call site (`s.tr("composer.placeholder")`). The tests
//! check that every key used under `src/` is cataloged in all three languages with the same
//! `{placeholders}`.

use std::collections::HashMap;
use std::sync::LazyLock;

/// A chrome language. The order matches the columns of [`CATALOG`].
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Default)]
pub enum Locale {
    #[default]
    En,
    Zh,
    Ja,
}

impl Locale {
    /// `en`, `zh` or `ja`, with or without a region or script (`zh-Hans`, `ja_JP.UTF-8`).
    pub fn from_tag(tag: &str) -> Option<Locale> {
        let language = tag.trim().split(['-', '_', '.', '@']).next().unwrap_or("");
        [Locale::En, Locale::Zh, Locale::Ja]
            .into_iter()
            .find(|locale| language.eq_ignore_ascii_case(locale.tag()))
    }

    /// The protocol locale (`initialize` `_meta.reirin.locale`).
    pub fn tag(self) -> &'static str {
        match self {
            Locale::En => "en",
            Locale::Zh => "zh",
            Locale::Ja => "ja",
        }
    }

    /// The BCP 47 tag for `rune::text::set_language`, which picks CJK fallback fonts.
    pub fn text_language(self) -> &'static str {
        match self {
            Locale::En => "en",
            Locale::Zh => "zh-Hans",
            Locale::Ja => "ja",
        }
    }
}

/// The chrome string for `key` in `locale` (a protocol tag; anything else reads as English).
/// An uncataloged key returns itself, so a missing string shows its key rather than nothing;
/// the tests keep every key used in the crate cataloged.
pub fn tr<'a>(locale: &str, key: &'a str) -> &'a str {
    let column = Locale::from_tag(locale).unwrap_or_default() as usize;
    INDEX.get(key).map_or(key, |row| row[column])
}

/// [`tr`] with each `{name}` in the string replaced by the value paired with `name` in `args`.
/// A placeholder without a value stays as written.
pub fn trf(locale: &str, key: &str, args: &[(&str, &str)]) -> String {
    fill(tr(locale, key), args)
}

fn fill(template: &str, args: &[(&str, &str)]) -> String {
    let mut out =
        String::with_capacity(template.len() + args.iter().map(|(_, v)| v.len()).sum::<usize>());
    let mut rest = template;
    while let Some(open) = rest.find('{') {
        out.push_str(&rest[..open]);
        let after = &rest[open + 1..];
        let value = after.find('}').and_then(|close| {
            let name = &after[..close];
            args.iter()
                .find(|(n, _)| *n == name)
                .map(|(_, value)| (*value, close))
        });
        match value {
            Some((value, close)) => {
                out.push_str(value);
                rest = &after[close + 1..];
            }
            None => {
                out.push('{');
                rest = after;
            }
        }
    }
    out.push_str(rest);
    out
}

static INDEX: LazyLock<HashMap<&'static str, [&'static str; 3]>> =
    LazyLock::new(|| CATALOG.iter().map(|(key, row)| (*key, *row)).collect());

/// `(key, [en, zh, ja])`, grouped by surface.
const CATALOG: &[(&str, [&str; 3])] = &[
    // Application, tray and notifications.
    ("app.title", ["Reirin", "Reirin", "Reirin"]),
    (
        "app.show_window",
        ["Show Reirin", "显示 Reirin", "Reirin を表示"],
    ),
    (
        "app.new_window",
        ["New Window", "新建窗口", "新規ウインドウ"],
    ),
    ("app.quit", ["Quit Reirin", "退出 Reirin", "Reirin を終了"]),
    (
        "app.connected",
        [
            "Connected to the Reirin daemon",
            "已连接到 Reirin 守护进程",
            "Reirin デーモンに接続しました",
        ],
    ),
    (
        "app.disconnected",
        [
            "Disconnected from the Reirin daemon",
            "已与 Reirin 守护进程断开连接",
            "Reirin デーモンとの接続が切れました",
        ],
    ),
    (
        "app.reconnecting",
        [
            "Reconnecting to the Reirin daemon…",
            "正在重新连接 Reirin 守护进程…",
            "Reirin デーモンに再接続しています…",
        ],
    ),
    (
        "app.daemon_stopped",
        ["Daemon stopped", "守护进程已停止", "デーモンは停止しました"],
    ),
    ("app.reconnect", ["Reconnect", "重新连接", "再接続"]),
    (
        "app.daemon_starting",
        [
            "Starting the Reirin daemon…",
            "正在启动 Reirin 守护进程…",
            "Reirin デーモンを起動しています…",
        ],
    ),
    (
        "app.daemon_restart",
        ["Restart daemon", "重启守护进程", "デーモンを再起動"],
    ),
    (
        "app.daemon_version_mismatch",
        [
            "The running daemon speaks protocol {daemon}; this desktop needs protocol {client}.",
            "正在运行的守护进程使用协议 {daemon}；此桌面端需要协议 {client}。",
            "実行中のデーモンはプロトコル {daemon} を使用しています。このデスクトップにはプロトコル {client} が必要です。",
        ],
    ),
    (
        "app.daemon_restart_when_idle",
        [
            "Restart it once its turns finish and its questions are answered.",
            "请在其运行中的轮次结束且待处理事项都已答复后重启。",
            "実行中のターンが終わり、確認事項に回答してから再起動してください。",
        ],
    ),
    (
        "app.reirin_not_found",
        [
            "Could not find the reirin binary. Set the Reirin path in desktop settings.",
            "找不到 reirin 可执行文件。请在桌面端设置中填写 Reirin 路径。",
            "reirin の実行ファイルが見つかりません。デスクトップ設定で Reirin のパスを指定してください。",
        ],
    ),
    (
        "app.attention",
        [
            "A session needs your attention",
            "有会话需要您处理",
            "対応が必要なセッションがあります",
        ],
    ),
    (
        "app.turn_finished",
        ["A turn finished", "一轮已完成", "ターンが完了しました"],
    ),
    (
        "app.turn_failed",
        ["A turn failed", "一轮执行失败", "ターンが失敗しました"],
    ),
    (
        "app.turn_cancelled",
        [
            "A turn was cancelled",
            "一轮已取消",
            "ターンがキャンセルされました",
        ],
    ),
    (
        "app.already_running",
        [
            "Reirin is already running in the tray.",
            "Reirin 已在托盘中运行。",
            "Reirin はすでにトレイで実行中です。",
        ],
    ),
    (
        "app.invalid_local_setting",
        [
            "A desktop setting is invalid: {detail}",
            "桌面端设置无效：{detail}",
            "デスクトップ設定が無効です: {detail}",
        ],
    ),
    (
        "app.invalid_blob",
        [
            "The daemon sent an unreadable attachment: {detail}",
            "守护进程发送的附件无法读取：{detail}",
            "デーモンから読み取れない添付ファイルが届きました: {detail}",
        ],
    ),
    // Menus.
    ("menu.file", ["File", "文件", "ファイル"]),
    ("menu.edit", ["Edit", "编辑", "編集"]),
    ("menu.view", ["View", "视图", "表示"]),
    ("menu.session", ["Session", "会话", "セッション"]),
    ("menu.window", ["Window", "窗口", "ウインドウ"]),
    ("menu.help", ["Help", "帮助", "ヘルプ"]),
    (
        "menu.new_session",
        ["New Session", "新建会话", "新規セッション"],
    ),
    (
        "menu.new_window",
        ["New Window", "新建窗口", "新規ウインドウ"],
    ),
    (
        "menu.open_session",
        ["Open Session…", "打开会话…", "セッションを開く…"],
    ),
    (
        "menu.close_tab",
        ["Close Tab", "关闭标签页", "タブを閉じる"],
    ),
    (
        "menu.close_window",
        ["Close Window", "关闭窗口", "ウインドウを閉じる"],
    ),
    ("menu.settings", ["Settings…", "设置…", "設定…"]),
    ("menu.command_palette", ["Commands…", "命令…", "コマンド…"]),
    ("menu.models", ["Models…", "模型…", "モデル…"]),
    ("menu.find", ["Find", "查找", "検索"]),
    ("menu.undo", ["Undo", "撤销", "取り消す"]),
    ("menu.redo", ["Redo", "重做", "やり直す"]),
    ("menu.cut", ["Cut", "剪切", "カット"]),
    ("menu.copy", ["Copy", "复制", "コピー"]),
    ("menu.paste", ["Paste", "粘贴", "ペースト"]),
    ("menu.select_all", ["Select All", "全选", "すべてを選択"]),
    (
        "menu.toggle_sidebar",
        [
            "Toggle Sidebar",
            "显示或隐藏侧边栏",
            "サイドバーの表示を切り替え",
        ],
    ),
    (
        "menu.toggle_inspector",
        [
            "Toggle Inspector",
            "显示或隐藏检查器",
            "インスペクタの表示を切り替え",
        ],
    ),
    (
        "menu.toggle_detail",
        ["Full Detail", "完整详情", "詳細表示"],
    ),
    (
        "menu.toggle_progress",
        ["Progress Tree", "进度树", "進捗ツリー"],
    ),
    ("menu.next_tab", ["Next Tab", "下一个标签页", "次のタブ"]),
    (
        "menu.previous_tab",
        ["Previous Tab", "上一个标签页", "前のタブ"],
    ),
    (
        "menu.remote",
        ["Remote Machines…", "远程机器…", "リモートマシン…"],
    ),
    (
        "menu.about",
        ["About Reirin", "关于 Reirin", "Reirin について"],
    ),
    // Sidebar.
    ("sidebar.machines", ["Machines", "机器", "マシン"]),
    (
        "sidebar.this_machine",
        ["This machine", "本机", "このマシン"],
    ),
    (
        "sidebar.workspaces",
        ["Workspaces", "工作区", "ワークスペース"],
    ),
    ("sidebar.sessions", ["Sessions", "会话", "セッション"]),
    ("sidebar.conversations", ["Conversations", "会话", "会話"]),
    ("explorer.files", ["Files", "文件", "ファイル"]),
    (
        "explorer.filter",
        ["Filter files", "筛选文件", "ファイルを絞り込む"],
    ),
    (
        "explorer.clear_filter",
        ["Clear file filter", "清除文件筛选", "絞り込みを解除"],
    ),
    (
        "explorer.results",
        ["Matching files", "匹配的文件", "一致するファイル"],
    ),
    (
        "explorer.insert_mention",
        ["Mention in draft", "在草稿中引用", "下書きでファイルを参照"],
    ),
    (
        "explorer.search_name",
        [
            "Enter part of a file name.",
            "请输入文件名的一部分。",
            "ファイル名の一部を入力してください。",
        ],
    ),
    (
        "explorer.no_session",
        [
            "Select a conversation to browse its files.",
            "选择会话以浏览其中的文件。",
            "ファイルを参照する会話を選んでください。",
        ],
    ),
    (
        "explorer.no_workspace",
        [
            "This conversation has no workspace.",
            "此会话没有工作区。",
            "この会話にはワークスペースがありません。",
        ],
    ),
    (
        "explorer.loading",
        ["Loading files…", "正在加载文件…", "ファイルを読み込み中…"],
    ),
    (
        "explorer.unavailable",
        [
            "Files are unavailable.",
            "无法访问文件。",
            "ファイルにアクセスできません。",
        ],
    ),
    (
        "explorer.empty",
        ["No entries", "没有条目", "項目がありません"],
    ),
    (
        "explorer.no_results",
        [
            "No matching files",
            "没有匹配的文件",
            "一致するファイルがありません",
        ],
    ),
    (
        "explorer.limited",
        [
            "Showing up to 64 entries. Use the filter to find a file.",
            "最多显示 64 项。使用筛选查找文件。",
            "最大 64 件を表示しています。絞り込みでファイルを探せます。",
        ],
    ),
    (
        "sidebar.new_session",
        ["New session", "新建会话", "新規セッション"],
    ),
    (
        "sidebar.search",
        ["Search sessions", "搜索会话", "セッションを検索"],
    ),
    (
        "sidebar.clear_search",
        ["Clear search", "清除搜索", "検索をクリア"],
    ),
    (
        "sidebar.no_sessions",
        ["No sessions yet", "暂无会话", "セッションはまだありません"],
    ),
    (
        "sidebar.no_matches",
        [
            "No sessions match",
            "没有匹配的会话",
            "一致するセッションはありません",
        ],
    ),
    ("sidebar.running", ["Running", "运行中", "実行中"]),
    (
        "sidebar.attention",
        [
            "{count} waiting for you",
            "{count} 项待您处理",
            "{count} 件の対応待ち",
        ],
    ),
    (
        "sidebar.background",
        [
            "{count} in background",
            "{count} 个后台轮次",
            "バックグラウンドで {count} 件",
        ],
    ),
    (
        "sidebar.attached",
        [
            "Open in {count} windows",
            "已在 {count} 个窗口中打开",
            "{count} 個のウインドウで表示中",
        ],
    ),
    (
        "sidebar.untitled",
        ["Untitled session", "未命名会话", "無題のセッション"],
    ),
    (
        "sidebar.child",
        [
            "Subagent session",
            "子智能体会话",
            "サブエージェントのセッション",
        ],
    ),
    ("sidebar.online", ["Online", "在线", "オンライン"]),
    ("sidebar.offline", ["Offline", "离线", "オフライン"]),
    // Remote machines: why this machine is unreachable from the account (views/sidebar.rs).
    ("sidebar.removed", ["Removed", "已移除", "削除済み"]),
    (
        "sidebar.remote_off",
        ["Remote off", "远程已关闭", "リモートオフ"],
    ),
    (
        "sidebar.signed_out",
        ["Signed out", "未登录", "サインアウト中"],
    ),
    (
        "sidebar.collapse",
        ["Collapse sidebar", "收起侧边栏", "サイドバーを折りたたむ"],
    ),
    (
        "sidebar.expand",
        ["Expand sidebar", "展开侧边栏", "サイドバーを展開"],
    ),
    // Session tabs.
    ("tabs.new", ["New tab", "新建标签页", "新規タブ"]),
    ("tabs.close", ["Close tab", "关闭标签页", "タブを閉じる"]),
    (
        "tabs.close_others",
        ["Close other tabs", "关闭其他标签页", "ほかのタブを閉じる"],
    ),
    (
        "tabs.empty",
        [
            "What shall we work on?",
            "今天想做点什么？",
            "今日は何に取り組みますか？",
        ],
    ),
    (
        "tabs.empty_hint",
        [
            "Start a new session or pick up where you left off.",
            "新建会话，或继续上次的工作。",
            "新しいセッションを始めるか、前回の続きを進めましょう。",
        ],
    ),
    // Session management.
    ("session.new", ["New session", "新建会话", "新規セッション"]),
    ("session.resume", ["Resume", "恢复", "再開"]),
    ("session.rename", ["Rename", "重命名", "名前を変更"]),
    ("session.remove", ["Remove", "删除", "削除"]),
    (
        "sidebar.demo_busy",
        [
            "The session is busy. Try again when the current turn finishes.",
            "会话正忙。请在当前轮次结束后重试。",
            "セッションは処理中です。現在のターンが終わってから再試行してください。",
        ],
    ),
    (
        "session.remove_title",
        [
            "Delete this session?",
            "删除此会话？",
            "このセッションを削除しますか？",
        ],
    ),
    (
        "session.starts_in",
        [
            "Starts in {folder}",
            "将在 {folder} 中开始",
            "{folder} で開始します",
        ],
    ),
    (
        "session.remove_detail",
        [
            "Its history is deleted from this machine. Workspace files are not touched.",
            "此会话的历史记录将从本机删除，工作区文件不受影响。",
            "このマシンから履歴が削除されます。ワークスペースのファイルは変更されません。",
        ],
    ),
    ("session.fork", ["Fork", "分叉", "分岐"]),
    (
        "session.fork_here",
        ["Fork from here", "从此处分叉", "ここから分岐"],
    ),
    (
        "session.tree",
        ["Session tree", "会话树", "セッションツリー"],
    ),
    ("session.model", ["Model", "模型", "モデル"]),
    (
        "session.workspace",
        ["Workspace", "工作区", "ワークスペース"],
    ),
    (
        "session.created",
        ["Created {time}", "创建于 {time}", "{time} に作成"],
    ),
    (
        "session.updated",
        ["Updated {time}", "更新于 {time}", "{time} に更新"],
    ),
    (
        "session.closed",
        [
            "This session was closed: {reason}",
            "此会话已关闭：{reason}",
            "このセッションは閉じられました: {reason}",
        ],
    ),
    (
        "session.loading",
        [
            "Loading session…",
            "正在加载会话…",
            "セッションを読み込んでいます…",
        ],
    ),
    ("session.permission_mode", ["Permissions", "权限", "権限"]),
    (
        "session.create",
        ["Create session", "创建会话", "セッションを作成"],
    ),
    (
        "session.recent_workspaces",
        ["Recent workspaces", "最近的工作区", "最近のワークスペース"],
    ),
    (
        "session.remote_workspace_hint",
        [
            "Path on the remote machine",
            "远程机器上的路径",
            "リモートマシン上のパス",
        ],
    ),
    (
        "session.open_window",
        [
            "Open in new window",
            "在新窗口中打开",
            "新しいウインドウで開く",
        ],
    ),
    // Sessions slice: sidebar rows, workspace sections and their menus.
    (
        "session.branch_history",
        ["Branch history", "分支历史", "分岐の履歴"],
    ),
    ("session.delete", ["Delete…", "删除…", "削除…"]),
    ("sidebar.saving", ["Saving…", "正在保存…", "保存中…"]),
    (
        "sidebar.session_actions",
        ["Session actions", "会话操作", "セッションの操作"],
    ),
    (
        "sidebar.workspace_actions",
        ["Workspace actions", "工作区操作", "ワークスペースの操作"],
    ),
    (
        "sidebar.new_session_here",
        ["New session here", "在此新建会话", "ここで新規セッション"],
    ),
    ("sidebar.expand_section", ["Expand", "展开", "展開"]),
    (
        "sidebar.collapse_section",
        ["Collapse", "收起", "折りたたむ"],
    ),
    (
        "sidebar.copy_path",
        ["Copy path", "复制路径", "パスをコピー"],
    ),
    (
        "sidebar.empty_hint",
        [
            "Choose a folder to work in, or start in the current one.",
            "选择一个工作文件夹，或在当前文件夹中开始。",
            "作業するフォルダを選ぶか、現在のフォルダで始めましょう。",
        ],
    ),
    // Session tree.
    ("tree.title", ["Session tree", "会话树", "セッションツリー"]),
    (
        "tree.empty",
        [
            "This session has no history yet",
            "此会话还没有历史记录",
            "このセッションにはまだ履歴がありません",
        ],
    ),
    ("tree.current", ["Current", "当前", "現在"]),
    (
        "tree.select",
        ["Continue from here", "从此处继续", "ここから続ける"],
    ),
    ("tree.label", ["Label", "标签", "ラベル"]),
    ("tree.add_label", ["Add label", "添加标签", "ラベルを追加"]),
    ("tree.unlabel", ["Remove label", "移除标签", "ラベルを削除"]),
    (
        "tree.label_placeholder",
        ["Label text", "标签文字", "ラベルのテキスト"],
    ),
    (
        "tree.checkpoint",
        [
            "Workspace checkpoint",
            "工作区检查点",
            "ワークスペースのチェックポイント",
        ],
    ),
    (
        "tree.restore",
        ["Restore workspace", "还原工作区", "ワークスペースを復元"],
    ),
    (
        "tree.restore_title",
        [
            "Restore workspace files?",
            "还原工作区文件？",
            "ワークスペースのファイルを復元しますか？",
        ],
    ),
    (
        "tree.restore_detail",
        [
            "Files go back to how they were at this point. A durable backup of the current files is kept.",
            "文件将还原到此时的状态，当前文件会保留一份持久备份。",
            "ファイルをこの時点の状態に戻します。現在のファイルは永続バックアップとして保持されます。",
        ],
    ),
    ("tree.backups", ["Backups", "备份", "バックアップ"]),
    ("tree.recover", ["Recover", "恢复备份", "復旧"]),
    ("tree.backup_incomplete", ["Incomplete", "未完成", "未完了"]),
    ("tree.backup_completed", ["Completed", "已完成", "完了"]),
    ("tree.backup_recovered", ["Recovered", "已恢复", "復旧済み"]),
    ("tree.kind_user", ["You", "你", "あなた"]),
    ("tree.kind_assistant", ["Reirin", "Reirin", "Reirin"]),
    (
        "tree.no_text",
        ["(no text)", "（无文本）", "（テキストなし）"],
    ),
    (
        "tree.restore_files",
        ["Restore files…", "还原文件…", "ファイルを復元…"],
    ),
    (
        "tree.restore_impact",
        [
            "Workspace files go back to this point, undoing the file changes of {count} later replies on this branch. The conversation stays as it is.",
            "工作区文件将回到此时的状态，撤销此分支上之后 {count} 条回复所做的文件更改。对话保持不变。",
            "ワークスペースのファイルをこの時点に戻し、このブランチの後続 {count} 件の返答によるファイル変更を取り消します。会話はそのまま残ります。",
        ],
    ),
    (
        "tree.restore_impact_none",
        [
            "Workspace files go back to how they were at this point. No later reply on this branch is undone.",
            "工作区文件将回到此时的状态。此分支上没有之后的回复会被撤销。",
            "ワークスペースのファイルをこの時点の状態に戻します。このブランチの後続の返答は取り消されません。",
        ],
    ),
    (
        "tree.recovered_by",
        [
            "Recovered by {backup}",
            "已由 {backup} 恢复",
            "{backup} で復旧済み",
        ],
    ),
    // Workspaces.
    (
        "workspace.title",
        ["Workspaces", "工作区", "ワークスペース"],
    ),
    ("workspace.primary", ["Primary", "主工作区", "メイン"]),
    (
        "workspace.add_placeholder",
        ["Folder path", "文件夹路径", "フォルダのパス"],
    ),
    (
        "workspace.choose",
        ["Choose folder…", "选择文件夹…", "フォルダを選択…"],
    ),
    ("workspace.remove", ["Remove", "移除", "削除"]),
    (
        "workspace.none",
        [
            "No extra workspaces",
            "没有附加工作区",
            "追加のワークスペースはありません",
        ],
    ),
    ("folders.title", ["Folders", "文件夹", "フォルダ"]),
    ("folders.menu", ["Folders…", "文件夹…", "フォルダ…"]),
    (
        "folders.workspace",
        ["Workspace", "工作区", "ワークスペース"],
    ),
    (
        "folders.additional",
        [
            "Additional accessible folders",
            "附加可访问文件夹",
            "追加でアクセスできるフォルダ",
        ],
    ),
    (
        "folders.intro",
        [
            "The session works in its workspace. It can also read and edit files in the folders below.",
            "会话在其工作区中工作，也可以读取和编辑下列文件夹中的文件。",
            "セッションはワークスペースで作業し、下のフォルダのファイルも読み書きできます。",
        ],
    ),
    (
        "folders.add",
        ["Add folder", "添加文件夹", "フォルダを追加"],
    ),
    (
        "folders.add_local",
        ["Add folder…", "添加文件夹…", "フォルダを追加…"],
    ),
    ("folders.unavailable", ["Unavailable", "不可用", "利用不可"]),
    (
        "folders.remove_confirm",
        [
            "Stop access to this folder?",
            "停止访问此文件夹？",
            "このフォルダへのアクセスをやめますか？",
        ],
    ),
    // Composer.
    (
        "composer.already_sent",
        [
            "Another window already sent this draft",
            "另一个窗口已发送此草稿",
            "この下書きは別のウインドウから送信済みです",
        ],
    ),
    (
        "composer.placeholder",
        [
            "Ask Reirin anything",
            "向 Reirin 提问或布置任务",
            "Reirin に質問や作業を依頼",
        ],
    ),
    (
        "composer.placeholder_running",
        [
            "Steer this turn, or Ctrl+Q to queue a follow-up",
            "引导当前轮次，或按 Ctrl+Q 排队后续消息",
            "このターンに指示するか、Ctrl+Q で追加メッセージを予約",
        ],
    ),
    ("composer.send", ["Send", "发送", "送信"]),
    ("composer.steer", ["Steer", "引导", "指示"]),
    (
        "composer.follow_up",
        ["Queue follow-up", "排队后续消息", "追加メッセージを予約"],
    ),
    (
        "composer.background",
        ["Move to background", "转入后台", "バックグラウンドへ移動"],
    ),
    ("composer.interrupt", ["Interrupt", "中断", "中断"]),
    (
        "composer.interrupt_hint",
        [
            "Press Esc again to interrupt",
            "再按一次 Esc 中断",
            "もう一度 Esc を押すと中断します",
        ],
    ),
    (
        "composer.restore_hint",
        [
            "Press Esc again to restore your last prompt",
            "再按一次 Esc 恢复上一条提示",
            "もう一度 Esc を押すと直前のプロンプトを戻します",
        ],
    ),
    (
        "composer.attach",
        ["Attach files", "附加文件", "ファイルを添付"],
    ),
    (
        "composer.attach_image",
        ["Attach image", "附加图片", "画像を添付"],
    ),
    (
        "composer.paste_image",
        ["Paste image", "粘贴图片", "画像をペースト"],
    ),
    (
        "composer.images",
        ["{count} images", "{count} 张图片", "画像 {count} 枚"],
    ),
    (
        "composer.remove_attachment",
        ["Remove attachment", "移除附件", "添付を削除"],
    ),
    (
        "composer.attachment_unavailable",
        [
            "Unavailable: {reason}",
            "无法读取：{reason}",
            "読み込めません：{reason}",
        ],
    ),
    (
        "composer.uploading",
        [
            "Uploading {name}…",
            "正在上传 {name}…",
            "{name} をアップロードしています…",
        ],
    ),
    (
        "composer.upload_failed",
        [
            "Could not upload {name}: {error}",
            "无法上传 {name}：{error}",
            "{name} をアップロードできませんでした: {error}",
        ],
    ),
    (
        "composer.no_clipboard_image",
        [
            "The clipboard has no image",
            "剪贴板中没有图片",
            "クリップボードに画像がありません",
        ],
    ),
    ("composer.skills", ["Skills", "技能", "スキル"]),
    (
        "composer.skill_forbidden",
        ["Forbidden skill", "已禁用的技能", "禁止したスキル"],
    ),
    (
        "composer.remove_skill",
        ["Remove skill", "移除技能", "スキルを削除"],
    ),
    ("composer.files", ["Files", "文件", "ファイル"]),
    ("composer.commands", ["Commands", "命令", "コマンド"]),
    (
        "composer.no_completions",
        ["No matches", "没有匹配项", "一致する項目はありません"],
    ),
    (
        "composer.ghost_accept",
        ["Tab to accept", "按 Tab 接受", "Tab で確定"],
    ),
    (
        "composer.contextual",
        ["Contextual completion", "上下文补全", "文脈に沿った補完"],
    ),
    (
        "composer.contextual_empty",
        [
            "No suggestion right now",
            "暂时没有建议",
            "現在の提案はありません",
        ],
    ),
    (
        "composer.history",
        ["Prompt history", "提示历史", "プロンプト履歴"],
    ),
    (
        "composer.queued_steer",
        ["Queued steer", "已排队的引导", "予約済みの指示"],
    ),
    (
        "composer.queued_follow_up",
        [
            "Queued follow-up",
            "已排队的后续消息",
            "予約済みの追加メッセージ",
        ],
    ),
    (
        "composer.draft_conflict",
        [
            "Another window changed this draft; showing its latest version.",
            "另一个窗口修改了此草稿，已显示最新版本。",
            "別のウインドウでこの下書きが変更されたため、最新の内容を表示しています。",
        ],
    ),
    (
        "composer.drop_files",
        ["Drop files to attach", "拖放文件以附加", "ドロップして添付"],
    ),
    (
        "composer.shortcuts",
        [
            "Enter send · Shift+Enter new line · Ctrl+Q follow-up · Ctrl+B background",
            "Enter 发送 · Shift+Enter 换行 · Ctrl+Q 后续消息 · Ctrl+B 后台",
            "Enter 送信 · Shift+Enter 改行 · Ctrl+Q 追加 · Ctrl+B バックグラウンド",
        ],
    ),
    (
        "composer.editor",
        ["Message composer", "消息编辑器", "メッセージ入力"],
    ),
    (
        "composer.running_shortcuts",
        [
            "Enter steer · Shift+Enter new line · Ctrl+Q follow-up · Ctrl+B background · Esc Esc interrupt and restore",
            "Enter 引导 · Shift+Enter 换行 · Ctrl+Q 后续消息 · Ctrl+B 后台 · 连按两次 Esc 中断并恢复草稿",
            "Enter で指示 · Shift+Enter で改行 · Ctrl+Q で追加を予約 · Ctrl+B でバックグラウンドへ · Esc 2回で中断して復元",
        ],
    ),
    (
        "composer.idle_shortcuts",
        [
            "Enter send · Shift+Enter new line · ↑↓ history · Ctrl+R suggestion",
            "Enter 发送 · Shift+Enter 换行 · ↑↓ 历史 · Ctrl+R 上下文建议",
            "Enter で送信 · Shift+Enter で改行 · ↑↓ 履歴 · Ctrl+R で提案",
        ],
    ),
    (
        "composer.completions",
        ["Completions", "补全候选", "補完候補"],
    ),
    (
        "composer.completion_hint",
        [
            "↑↓ choose · Tab or Enter insert · Esc close",
            "↑↓ 选择 · Tab 或 Enter 插入 · Esc 关闭",
            "↑↓ で選択 · Tab または Enter で挿入 · Esc で閉じる",
        ],
    ),
    (
        "composer.ghost_hint",
        [
            "Tab or → edit · Enter send",
            "Tab 或 → 接受后编辑 · Enter 发送",
            "Tab または → で編集 · Enter で送信",
        ],
    ),
    (
        "composer.attachments",
        ["Attachments", "附件", "添付ファイル"],
    ),
    (
        "composer.upload_count",
        [
            "Uploading {count} attachments…",
            "正在上传 {count} 个附件…",
            "添付ファイル {count} 件をアップロード中…",
        ],
    ),
    (
        "composer.model_chip",
        [
            "Model, effort and speed",
            "模型、推理强度与速度",
            "モデル・推論の強度・速度",
        ],
    ),
    (
        "composer.permission_ask",
        ["Ask first", "先询问", "事前に確認"],
    ),
    (
        "composer.permission_auto",
        ["Auto-review", "自动审查", "自動審査"],
    ),
    (
        "composer.permission_full",
        ["Full access", "完全访问", "フルアクセス"],
    ),
    ("models.effort_default", ["Default", "默认", "既定"]),
    (
        "models.effort_default_hint",
        [
            "The model's own level",
            "使用模型自身的档位",
            "モデル既定の強度",
        ],
    ),
    (
        "models.effort_hint",
        [
            "How much the model reasons before it answers. Higher is slower and costs more.",
            "模型回答前推理的程度。越高越慢，费用也越高。",
            "回答前にモデルが推論する量です。高いほど遅く、料金も高くなります。",
        ],
    ),
    ("models.effort_none", ["None", "不推理", "推論なし"]),
    ("models.effort_minimal", ["Minimal", "最低", "最小"]),
    ("models.effort_low", ["Low", "低", "低"]),
    ("models.effort_medium", ["Medium", "中", "中"]),
    ("models.effort_high", ["High", "高", "高"]),
    ("models.effort_xhigh", ["Extra high", "极高", "最高"]),
    ("models.effort_max", ["Max", "最大", "最大"]),
    // Transcript blocks.
    ("transcript.you", ["You", "你", "あなた"]),
    ("transcript.assistant", ["Reirin", "Reirin", "Reirin"]),
    ("transcript.thinking", ["Thinking", "思考中", "思考中"]),
    ("transcript.thought", ["Thoughts", "思考过程", "思考の過程"]),
    (
        "transcript.show_thinking",
        ["Show thinking", "显示思考过程", "思考の過程を表示"],
    ),
    (
        "transcript.hide_thinking",
        ["Hide thinking", "隐藏思考过程", "思考の過程を隠す"],
    ),
    ("transcript.steering", ["Steering", "引导", "指示"]),
    (
        "transcript.queued_steer",
        ["Queued as steer", "已排队为引导", "指示として予約済み"],
    ),
    (
        "transcript.queued_follow_up",
        [
            "Queued as follow-up",
            "已排队为后续消息",
            "追加メッセージとして予約済み",
        ],
    ),
    (
        "transcript.images",
        ["{count} images", "{count} 张图片", "画像 {count} 枚"],
    ),
    ("transcript.tool_pending", ["Pending", "等待中", "待機中"]),
    (
        "transcript.tool_in_progress",
        ["Running", "运行中", "実行中"],
    ),
    ("transcript.tool_completed", ["Done", "已完成", "完了"]),
    ("transcript.tool_failed", ["Failed", "失败", "失敗"]),
    (
        "transcript.tool_held",
        ["Held for review", "已暂缓，待审核", "確認のため保留"],
    ),
    ("transcript.kind_read", ["Read", "读取", "読み取り"]),
    ("transcript.kind_search", ["Search", "搜索", "検索"]),
    ("transcript.kind_fetch", ["Fetch", "获取", "取得"]),
    ("transcript.kind_think", ["Think", "思考", "思考"]),
    ("transcript.kind_edit", ["Edit", "编辑", "編集"]),
    ("transcript.kind_execute", ["Run", "执行", "実行"]),
    ("transcript.kind_other", ["Tool", "工具", "ツール"]),
    ("transcript.expand", ["Expand", "展开", "展開"]),
    ("transcript.collapse", ["Collapse", "收起", "折りたたむ"]),
    ("transcript.output", ["Output", "输出", "出力"]),
    ("transcript.no_output", ["No output", "无输出", "出力なし"]),
    (
        "transcript.output_elided",
        [
            "… {bytes} earlier output bytes omitted",
            "… 已省略前面的 {bytes} 字节输出",
            "… 先行する出力 {bytes} バイトを省略",
        ],
    ),
    (
        "transcript.output_truncated",
        ["Truncated", "已截断", "省略されました"],
    ),
    (
        "transcript.exit_code",
        ["Exit {code}", "退出码 {code}", "終了コード {code}"],
    ),
    ("transcript.command", ["Command", "命令", "コマンド"]),
    (
        "transcript.cwd",
        ["In {path}", "位于 {path}", "{path} で実行"],
    ),
    ("transcript.diff_split", ["Split", "并排", "左右"]),
    ("transcript.diff_unified", ["Unified", "合并", "統合"]),
    ("transcript.diff_added", ["Added", "新增", "追加"]),
    ("transcript.diff_modified", ["Modified", "已修改", "変更"]),
    ("transcript.diff_deleted", ["Deleted", "已删除", "削除"]),
    (
        "transcript.diff_renamed",
        [
            "Renamed from {path}",
            "由 {path} 重命名",
            "{path} から名前を変更",
        ],
    ),
    (
        "transcript.subagent",
        ["Subagent", "子智能体", "サブエージェント"],
    ),
    ("transcript.subagent_open", ["Open", "打开", "開く"]),
    (
        "transcript.turn_summary",
        [
            "Turn finished in {duration}",
            "本轮用时 {duration}",
            "ターン完了（{duration}）",
        ],
    ),
    ("composer.plan", ["Plan", "计划", "計画"]),
    (
        "composer.plan_progress",
        [
            "{done} of {total} done",
            "已完成 {done} 项，共 {total} 项",
            "{total} 件中 {done} 件完了",
        ],
    ),
    (
        "transcript.summary_tokens",
        ["{count} tokens", "{count} 令牌", "{count} トークン"],
    ),
    (
        "transcript.summary_token_one",
        ["{count} token", "{count} 令牌", "{count} トークン"],
    ),
    (
        "transcript.summary_cost",
        ["${amount}", "US${amount}", "${amount}"],
    ),
    (
        "transcript.summary_files",
        [
            "{count} files changed",
            "更改了 {count} 个文件",
            "{count} 件のファイルを変更",
        ],
    ),
    (
        "transcript.summary_file_one",
        [
            "{count} file changed",
            "更改了 {count} 个文件",
            "{count} 件のファイルを変更",
        ],
    ),
    ("transcript.evidence", ["Evidence", "依据", "根拠"]),
    (
        "transcript.evidence_commands",
        ["Commands run", "已运行的命令", "実行したコマンド"],
    ),
    (
        "transcript.evidence_files",
        ["Files changed", "已更改的文件", "変更したファイル"],
    ),
    (
        "transcript.evidence_unverified",
        ["Not verified", "未验证", "未検証"],
    ),
    (
        "transcript.exit_signal",
        ["Signal {code}", "信号 {code}", "シグナル {code}"],
    ),
    (
        "transcript.exit_timeout",
        ["Timed out", "已超时", "タイムアウト"],
    ),
    (
        "transcript.exit_unknown",
        ["Exit unknown", "退出状态未知", "終了状態不明"],
    ),
    (
        "transcript.checklist",
        ["Checklist", "清单", "チェックリスト"],
    ),
    ("transcript.context", ["Context", "上下文", "コンテキスト"]),
    (
        "transcript.context_compacted",
        [
            "Context compacted",
            "上下文已压缩",
            "コンテキストを圧縮しました",
        ],
    ),
    (
        "transcript.review_correction",
        ["Review correction", "审查更正", "レビューによる訂正"],
    ),
    (
        "transcript.prompt_correction",
        ["Prompt correction", "提示词更正", "プロンプトの修正"],
    ),
    (
        "transcript.original_prompt",
        ["Original prompt", "原始提示词", "元のプロンプト"],
    ),
    (
        "transcript.correction_edits",
        ["Corrections", "更正内容", "修正内容"],
    ),
    (
        "transcript.welcome",
        ["Welcome to Reirin", "欢迎使用 Reirin", "Reirin へようこそ"],
    ),
    (
        "transcript.welcome_version",
        [
            "Version {version}",
            "版本 {version}",
            "バージョン {version}",
        ],
    ),
    // Final polish: the welcome block's pointer to the palette in place of the TUI's `/help`.
    (
        "transcript.welcome_palette",
        [
            "Press {keys} to find actions and commands.",
            "按 {keys} 查找操作和命令。",
            "{keys} で操作とコマンドを探せます。",
        ],
    ),
    ("transcript.tips", ["Tips", "提示", "ヒント"]),
    (
        "transcript.question_resolution",
        ["Questions answered", "已回答的问题", "回答済みの質問"],
    ),
    (
        "transcript.question_cancelled",
        ["Cancelled", "已取消", "キャンセル済み"],
    ),
    (
        "transcript.question_unanswered",
        ["No answer", "未回答", "未回答"],
    ),
    (
        "transcript.code_action",
        ["Code action", "代码操作", "コードアクション"],
    ),
    ("transcript.code_source", ["Source", "源代码", "ソース"]),
    (
        "transcript.unknown_block",
        [
            "Unrecognized block",
            "无法识别的内容块",
            "認識できないブロック",
        ],
    ),
    ("transcript.streaming", ["Writing…", "正在输出…", "出力中…"]),
    (
        "transcript.jump_latest",
        ["Jump to latest", "跳到最新", "最新へ移動"],
    ),
    (
        "transcript.empty",
        [
            "Send a message to start",
            "发送消息以开始",
            "メッセージを送信して開始",
        ],
    ),
    ("transcript.list", ["Transcript", "对话记录", "会話履歴"]),
    ("transcript.details", ["Details", "详情", "詳細"]),
    ("transcript.copy", ["Copy", "复制", "コピー"]),
    (
        "transcript.copy_code",
        ["Copy code", "复制代码", "コードをコピー"],
    ),
    ("transcript.copied", ["Copied", "已复制", "コピーしました"]),
    ("transcript.diagram", ["Diagram", "图表", "図"]),
    (
        "transcript.diagram_source",
        ["Show source", "显示源码", "ソースを表示"],
    ),
    (
        "transcript.drag_file",
        ["Drag file out", "拖出文件", "ファイルをドラッグ"],
    ),
    (
        "transcript.evidence_after_edit",
        ["After last edit", "最后一次编辑后", "最後の編集後"],
    ),
    (
        "transcript.evidence_before_edit",
        ["Before last edit", "最后一次编辑前", "最後の編集前"],
    ),
    (
        "transcript.evidence_done",
        ["Completion condition", "完成条件", "完了条件"],
    ),
    (
        "transcript.evidence_evidenced",
        ["Verified by evidence", "已有依据验证", "根拠により確認済み"],
    ),
    (
        "transcript.evidence_failed",
        ["Verification failed", "验证失败", "検証失敗"],
    ),
    (
        "transcript.evidence_decisions",
        ["Decisions", "决策", "判断"],
    ),
    ("transcript.evidence_reason", ["Reason", "原因", "理由"]),
    (
        "transcript.decision_default",
        ["Default choice", "默认选择", "既定の選択"],
    ),
    (
        "transcript.decision_scope_cut",
        ["Scope reduction", "范围缩减", "範囲の縮小"],
    ),
    (
        "transcript.decision_reading",
        ["Interpretation", "理解方式", "解釈"],
    ),
    (
        "transcript.decision_conflict",
        ["Conflict resolution", "冲突处理", "競合の解決"],
    ),
    ("transcript.image", ["Image", "图片", "画像"]),
    (
        "transcript.image_unavailable",
        ["Image unavailable", "图片不可用", "画像を表示できません"],
    ),
    ("transcript.model", ["Model", "模型", "モデル"]),
    ("transcript.notice_info", ["Information", "信息", "情報"]),
    ("transcript.notice_warning", ["Warning", "警告", "警告"]),
    ("transcript.notice_error", ["Error", "错误", "エラー"]),
    (
        "transcript.notice_cancel",
        ["Cancelled", "已取消", "キャンセル済み"],
    ),
    ("transcript.state_done", ["Done", "已完成", "完了"]),
    ("transcript.state_active", ["Active", "进行中", "進行中"]),
    ("transcript.state_pending", ["Pending", "待处理", "待機中"]),
    ("transcript.state_failed", ["Failed", "失败", "失敗"]),
    (
        "transcript.state_blocked",
        ["Blocked", "受阻", "ブロック中"],
    ),
    // Full detail view (Ctrl+O equivalent).
    ("detail.title", ["Details", "详情", "詳細"]),
    (
        "detail.loading",
        [
            "Loading details…",
            "正在加载详情…",
            "詳細を読み込んでいます…",
        ],
    ),
    ("detail.output", ["Output", "输出", "出力"]),
    ("detail.raw_input", ["Input", "输入", "入力"]),
    ("detail.raw_result", ["Result", "结果", "結果"]),
    (
        "detail.none",
        [
            "No details for this block",
            "此内容块没有详情",
            "このブロックの詳細はありません",
        ],
    ),
    (
        "detail.children",
        ["Subagents", "子智能体", "サブエージェント"],
    ),
    (
        "detail.background",
        ["Background turns", "后台轮次", "バックグラウンドのターン"],
    ),
    ("detail.open", ["Open", "打开", "開く"]),
    (
        "detail.cancel_child",
        ["Stop subagent", "停止子智能体", "サブエージェントを停止"],
    ),
    (
        "detail.cancel_background",
        [
            "Stop background turn",
            "停止后台轮次",
            "バックグラウンドのターンを停止",
        ],
    ),
    (
        "detail.back",
        ["Back to transcript", "返回对话", "会話に戻る"],
    ),
    (
        "detail.conversation",
        ["Live conversation", "实时对话", "ライブ会話"],
    ),
    // Live status row.
    ("status.idle", ["Ready", "就绪", "待機中"]),
    ("status.planning", ["Planning", "规划中", "計画中"]),
    ("status.thinking", ["Thinking", "思考中", "思考中"]),
    ("status.answering", ["Answering", "回答中", "回答中"]),
    (
        "status.running_tool",
        ["Running tool", "正在运行工具", "ツールを実行中"],
    ),
    (
        "status.compacting",
        [
            "Compacting context",
            "正在压缩上下文",
            "コンテキストを圧縮中",
        ],
    ),
    (
        "status.waiting",
        ["Waiting for you", "等待您处理", "あなたの対応待ち"],
    ),
    (
        "status.cancelling",
        ["Cancelling…", "正在取消…", "キャンセル中…"],
    ),
    (
        "status.full_access_title",
        [
            "Full access is on",
            "已开启完全访问",
            "フルアクセスが有効です",
        ],
    ),
    (
        "status.full_access_body",
        [
            "Reirin runs tools without permission prompts and ignores the configured sandbox in this session.",
            "此会话中，Reirin 运行工具时不再请求权限，并忽略已配置的沙箱。",
            "このセッションでは、Reirin は権限の確認なしでツールを実行し、設定済みのサンドボックスを無視します。",
        ],
    ),
    (
        "status.sound_error",
        [
            "Could not play notification sound: {detail}",
            "无法播放通知音：{detail}",
            "通知音を再生できませんでした: {detail}",
        ],
    ),
    (
        "status.trace_copied",
        [
            "Copied the trace report to the clipboard",
            "已将追踪报告复制到剪贴板",
            "トレースレポートをクリップボードにコピーしました",
        ],
    ),
    (
        "status.trace_copy_failed",
        [
            "Could not copy the trace report: {detail}",
            "无法复制追踪报告：{detail}",
            "トレースレポートをコピーできませんでした: {detail}",
        ],
    ),
    // Inspector.
    ("inspector.title", ["Inspector", "检查器", "インスペクタ"]),
    ("inspector.more_tabs", ["More", "更多", "その他"]),
    ("inspector.stop", ["Stop", "停止", "停止"]),
    ("inspector.progress", ["Progress", "进度", "進捗"]),
    ("inspector.activity", ["Activity", "活动", "アクティビティ"]),
    (
        "inspector.children",
        ["Subagents", "子智能体", "サブエージェント"],
    ),
    (
        "inspector.background",
        ["Background", "后台", "バックグラウンド"],
    ),
    ("inspector.diff", ["Changes", "变更", "変更"]),
    (
        "inspector.empty_progress",
        ["No plan yet", "暂无计划", "計画はまだありません"],
    ),
    (
        "inspector.empty_activity",
        [
            "Nothing running",
            "没有正在运行的任务",
            "実行中の処理はありません",
        ],
    ),
    (
        "inspector.empty_children",
        [
            "No subagents",
            "没有子智能体",
            "サブエージェントはありません",
        ],
    ),
    (
        "inspector.empty_background",
        [
            "No background turns",
            "没有后台轮次",
            "バックグラウンドのターンはありません",
        ],
    ),
    (
        "inspector.empty_diff",
        [
            "No file changes",
            "没有文件变更",
            "ファイルの変更はありません",
        ],
    ),
    ("inspector.state_done", ["Done", "已完成", "完了"]),
    (
        "inspector.state_active",
        ["In progress", "进行中", "進行中"],
    ),
    ("inspector.state_pending", ["Pending", "待处理", "未着手"]),
    ("inspector.state_failed", ["Failed", "失败", "失敗"]),
    ("inspector.state_blocked", ["Blocked", "受阻", "停止中"]),
    (
        "inspector.tokens",
        ["{count} tokens", "{count} 个令牌", "{count} トークン"],
    ),
    (
        "inspector.steps",
        ["{count} steps", "{count} 步", "{count} ステップ"],
    ),
    (
        "inspector.started",
        ["Started {time}", "开始于 {time}", "{time} に開始"],
    ),
    (
        "inspector.state_cancelled",
        ["Cancelled", "已取消", "キャンセル済み"],
    ),
    (
        "inspector.state_waiting",
        ["Waiting", "等待处理", "対応待ち"],
    ),
    (
        "inspector.confirm_cancel",
        [
            "Stop this work?",
            "停止此任务？",
            "この作業を停止しますか？",
        ],
    ),
    (
        "inspector.services",
        ["Reviews and reflection", "审查与回顾", "レビューと振り返り"],
    ),
    ("inspector.elapsed", ["Elapsed", "已用时间", "経過時間"]),
    // Usage and context meter.
    ("usage.title", ["Usage", "用量", "利用状況"]),
    ("usage.input", ["Input", "输入", "入力"]),
    ("usage.output", ["Output", "输出", "出力"]),
    (
        "usage.cache_read",
        ["Cache read", "缓存读取", "キャッシュ読み取り"],
    ),
    (
        "usage.cache_write",
        ["Cache write", "缓存写入", "キャッシュ書き込み"],
    ),
    ("usage.reasoning", ["Reasoning", "推理", "推論"]),
    ("usage.context", ["Context", "上下文", "コンテキスト"]),
    (
        "usage.context_meter",
        ["{used} of {size}", "{used} / {size}", "{used} / {size}"],
    ),
    ("usage.cost", ["Cost", "费用", "コスト"]),
    ("usage.unknown", ["Unknown", "未知", "不明"]),
    ("usage.models", ["By model", "按模型", "モデル別"]),
    (
        "usage.origins",
        ["Side agents", "辅助智能体", "サイドエージェント"],
    ),
    (
        "usage.total_tokens",
        ["Total tokens", "总令牌数", "総トークン数"],
    ),
    ("usage.requests", ["Requests", "请求数", "リクエスト数"]),
    ("usage.turns", ["Turns", "轮次", "ターン数"]),
    ("usage.coverage", ["Coverage", "覆盖范围", "集計範囲"]),
    ("usage.complete", ["Complete", "完整", "完全"]),
    ("usage.incomplete", ["Incomplete", "不完整", "不完全"]),
    ("usage.estimated", ["Estimated", "估算", "推定"]),
    ("usage.scope", ["Scope", "范围", "範囲"]),
    (
        "usage.origin_architecture",
        ["Architecture", "架构顾问", "設計アドバイザー"],
    ),
    ("usage.origin_planner", ["Planner", "规划器", "プランナー"]),
    ("usage.origin_review", ["Review", "审查", "レビュー"]),
    ("usage.origin_retro", ["Retrospective", "回顾", "振り返り"]),
    // Surfaces: inspector and usage.
    (
        "inspector.keep_running",
        ["Keep running", "继续运行", "続行"],
    ),
    ("inspector.run", ["Run", "运行", "実行"]),
    (
        "inspector.service_idle",
        ["Not running", "未在运行", "実行されていません"],
    ),
    // Typed transports (views/inspector.rs, views/extensions.rs): Run pending, MCP environment.
    (
        "inspector.service_starting",
        ["Starting…", "正在启动…", "開始中…"],
    ),
    ("mcp.env", ["Environment variables", "环境变量", "環境変数"]),
    ("mcp.env_name", ["Name", "名称", "名前"]),
    ("mcp.env_value", ["Value", "值", "値"]),
    ("mcp.env_add", ["Add variable", "添加变量", "変数を追加"]),
    (
        "mcp.env_remove",
        ["Remove variable", "移除变量", "変数を削除"],
    ),
    (
        "mcp.env_hint",
        [
            "Optional. Set for this server only, such as an API token.",
            "可选。仅为此服务器设置，例如 API 令牌。",
            "任意。このサーバーだけに設定します（API トークンなど）。",
        ],
    ),
    (
        "mcp.error_env_name",
        [
            "Start with a letter or _, then use letters, digits and _.",
            "以字母或 _ 开头，之后只用字母、数字和 _。",
            "英字か _ で始め、英数字と _ のみ使用してください。",
        ],
    ),
    (
        "mcp.error_env_duplicate",
        [
            "This name is already set above.",
            "上方已设置此名称。",
            "この名前は上で設定済みです。",
        ],
    ),
    ("usage.breakdown", ["Tokens", "令牌明细", "トークン内訳"]),
    ("usage.tokens_unit", ["tokens", "令牌", "トークン"]),
    (
        "usage.incomplete_note",
        [
            "Some usage in this window wasn't recorded, so totals may be low.",
            "此时间段内有部分用量未记录，总计可能偏低。",
            "この期間の一部の利用は記録されていないため、合計は少なめの可能性があります。",
        ],
    ),
    (
        "usage.scope_session",
        ["This session", "本会话", "このセッション"],
    ),
    ("usage.scope_day", ["24 hours", "24 小时", "24 時間"]),
    ("usage.scope_week", ["7 days", "7 天", "7 日間"]),
    ("usage.scope_month", ["30 days", "30 天", "30 日間"]),
    ("usage.session_short", ["Session", "会话", "セッション"]),
    ("usage.24h_short", ["24 h", "24 小时", "24 時間"]),
    ("usage.7d_short", ["7 d", "7 天", "7 日"]),
    ("usage.30d_short", ["30 d", "30 天", "30 日"]),
    (
        "usage.estimated_cost",
        ["Estimated cost", "估算费用", "推定コスト"],
    ),
    (
        "usage.uncached_input",
        ["Uncached input", "未缓存输入", "未キャッシュの入力"],
    ),
    (
        "usage.non_reasoning_output",
        ["Other output", "其他输出", "その他の出力"],
    ),
    ("usage.other", ["Other", "其他", "その他"]),
    (
        "usage.recorded_share",
        [
            "Share within this breakdown",
            "占本项明细的比例",
            "この内訳での割合",
        ],
    ),
    (
        "usage.no_data",
        [
            "No usage recorded for this period.",
            "此时段没有用量记录。",
            "この期間の利用記録はありません。",
        ],
    ),
    (
        "usage.awaiting_report",
        [
            "Awaiting usage report…",
            "正在等待用量报告…",
            "利用レポートを待っています…",
        ],
    ),
    (
        "usage.session_activity",
        ["Session activity", "会话活动", "セッションの活動"],
    ),
    ("usage.api_time", ["API time", "API 耗时", "API 時間"]),
    ("usage.wall_time", ["Wall time", "实际耗时", "実経過時間"]),
    ("usage.lines_added", ["Lines added", "新增行数", "追加行数"]),
    (
        "usage.lines_removed",
        ["Lines removed", "删除行数", "削除行数"],
    ),
    ("usage.origin_plan", ["Plan", "计划", "計画"]),
    ("usage.origin_comic", ["Comic", "漫画", "漫画"]),
    (
        "detail.session_id",
        ["Session ID", "会话 ID", "セッション ID"],
    ),
    ("detail.turn_id", ["Turn ID", "轮次 ID", "ターン ID"]),
    ("detail.block_id", ["Block ID", "块 ID", "ブロック ID"]),
    (
        "detail.tool_call_id",
        ["Tool call ID", "工具调用 ID", "ツール呼び出し ID"],
    ),
    (
        "detail.cwd",
        ["Working directory", "工作目录", "作業ディレクトリ"],
    ),
    ("detail.started", ["Started", "开始时间", "開始時刻"]),
    (
        "detail.copy_value",
        ["Copy {name}", "复制{name}", "{name}をコピー"],
    ),
    ("time.milliseconds", ["{n} ms", "{n} 毫秒", "{n} ミリ秒"]),
    // Status line segments.
    (
        "statusline.workspace",
        ["Workspace", "工作区", "ワークスペース"],
    ),
    // Interactions.
    (
        "interaction.permission",
        ["Permission needed", "需要权限", "許可が必要です"],
    ),
    ("interaction.action", ["Action", "操作", "操作"]),
    ("interaction.targets", ["Targets", "目标", "対象"]),
    (
        "interaction.risk",
        [
            "Why this needs review",
            "需要审核的原因",
            "確認が必要な理由",
        ],
    ),
    (
        "interaction.scope_once",
        ["Allow once", "允许一次", "今回のみ許可"],
    ),
    (
        "interaction.scope_always",
        ["Always allow", "始终允许", "常に許可"],
    ),
    ("interaction.scope_deny", ["Deny", "拒绝", "拒否"]),
    (
        "interaction.scope_deny_always",
        ["Always deny", "始终拒绝", "常に拒否"],
    ),
    (
        "interaction.feedback",
        [
            "Tell Reirin what to do instead (optional)",
            "告诉 Reirin 应改为怎么做（可选）",
            "代わりにどうするか Reirin に伝える（任意）",
        ],
    ),
    ("interaction.question", ["Question", "问题", "質問"]),
    ("interaction.other", ["Other", "其他", "その他"]),
    (
        "interaction.other_placeholder",
        ["Your answer", "您的回答", "回答を入力"],
    ),
    (
        "interaction.select_any",
        [
            "Select any that apply",
            "可多选",
            "当てはまるものをすべて選択",
        ],
    ),
    ("interaction.submit", ["Submit", "提交", "送信"]),
    (
        "interaction.secret",
        ["Secret required", "需要密钥", "シークレットが必要です"],
    ),
    (
        "interaction.secret_hint",
        [
            "Sent only to the Reirin daemon and never shown again.",
            "仅发送给 Reirin 守护进程，之后不会再次显示。",
            "Reirin デーモンにのみ送信され、再表示されることはありません。",
        ],
    ),
    ("interaction.show_secret", ["Show", "显示", "表示"]),
    ("interaction.hide_secret", ["Hide", "隐藏", "隠す"]),
    ("interaction.confirm", ["Confirm", "确认", "確認"]),
    (
        "interaction.typed_confirmation",
        [
            "Type {word} to confirm",
            "输入 {word} 以确认",
            "確認のため {word} と入力してください",
        ],
    ),
    ("interaction.required", ["Required", "必填", "必須"]),
    ("interaction.form", ["Form", "表单", "フォーム"]),
    (
        "interaction.form_incomplete",
        [
            "Fill in the required fields",
            "请填写必填项",
            "必須項目を入力してください",
        ],
    ),
    ("interaction.choose", ["Choose", "请选择", "選択"]),
    (
        "interaction.elicitation",
        [
            "MCP server request",
            "MCP 服务器请求",
            "MCP サーバーからのリクエスト",
        ],
    ),
    ("interaction.accept", ["Accept", "接受", "承諾"]),
    ("interaction.decline", ["Decline", "拒绝", "辞退"]),
    ("interaction.cancel", ["Cancel", "取消", "キャンセル"]),
    (
        "interaction.answered_elsewhere",
        [
            "Answered in another window",
            "已在其他窗口中答复",
            "別のウインドウで回答済み",
        ],
    ),
    (
        "interaction.cancelled",
        ["Cancelled", "已取消", "キャンセルしました"],
    ),
    ("interaction.expired", ["Expired", "已过期", "期限切れ"]),
    (
        "interaction.origin_root",
        ["This session", "当前会话", "このセッション"],
    ),
    (
        "interaction.origin_background",
        ["Background turn", "后台轮次", "バックグラウンドのターン"],
    ),
    (
        "interaction.origin_child",
        [
            "Subagent {label}",
            "子智能体 {label}",
            "サブエージェント {label}",
        ],
    ),
    (
        "interaction.pending",
        ["{count} waiting", "{count} 项待处理", "{count} 件待ち"],
    ),
    (
        "interaction.remember_allow",
        ["Remember allow", "记住允许", "許可を記憶"],
    ),
    (
        "interaction.remember_deny",
        ["Remember deny", "记住拒绝", "拒否を記憶"],
    ),
    (
        "interaction.revoke_rule",
        ["Revoke rule", "撤销规则", "ルールを取り消す"],
    ),
    (
        "interaction.always_desktop_fallback",
        [
            "Always allow stops asking for this desktop app.",
            "始终允许后，此桌面应用不再询问。",
            "常に許可すると、このデスクトップアプリは今後確認しません。",
        ],
    ),
    ("interaction.command", ["Command", "命令", "コマンド"]),
    ("interaction.arguments", ["Arguments", "参数", "引数"]),
    (
        "interaction.desktop_app",
        ["Desktop app", "桌面应用", "デスクトップアプリ"],
    ),
    (
        "interaction.desktop_observe",
        [
            "Reads the screen, windows, or cursor of this app",
            "读取此应用的屏幕、窗口或光标",
            "このアプリの画面、ウィンドウ、カーソルを読み取ります",
        ],
    ),
    (
        "interaction.desktop_input",
        [
            "Sends clicks, keystrokes, or other input to this app",
            "向此应用发送点击、按键或其他输入",
            "このアプリにクリック、キー入力などの入力を送ります",
        ],
    ),
    ("interaction.file_write", ["Write", "写入", "書き込み"]),
    ("interaction.file_edit", ["Edit", "编辑", "編集"]),
    ("interaction.file_check", ["Check", "检查", "確認"]),
    (
        "interaction.file_loading",
        [
            "Loading the full change…",
            "正在加载完整更改…",
            "変更全体を読み込んでいます…",
        ],
    ),
    (
        "interaction.file_unavailable",
        [
            "The full change could not be loaded: {detail}",
            "无法加载完整更改：{detail}",
            "変更全体を読み込めませんでした：{detail}",
        ],
    ),
    (
        "interaction.file_review_first",
        [
            "Review the full change before allowing it",
            "请先查看完整更改再允许",
            "許可する前に変更全体を確認してください",
        ],
    ),
    (
        "interaction.file_omitted_both",
        [
            "⋯ +{added} −{removed} omitted",
            "⋯ 已省略 +{added} −{removed}",
            "⋯ +{added} −{removed} を省略",
        ],
    ),
    (
        "interaction.file_omitted_added",
        [
            "⋯ +{added} omitted",
            "⋯ 已省略 +{added}",
            "⋯ +{added} を省略",
        ],
    ),
    (
        "interaction.file_omitted_removed",
        [
            "⋯ −{removed} omitted",
            "⋯ 已省略 −{removed}",
            "⋯ −{removed} を省略",
        ],
    ),
    (
        "interaction.file_unchanged",
        [
            "{count} unchanged lines ⋯",
            "{count} 行未更改 ⋯",
            "未変更の {count} 行 ⋯",
        ],
    ),
    (
        "interaction.file_no_changes",
        ["No changes", "无更改", "変更なし"],
    ),
    (
        "interaction.file_no_content_changes",
        ["No content changes", "内容未更改", "内容に変更はありません"],
    ),
    (
        "interaction.always_command",
        [
            "Always allow stops asking for this exact command.",
            "始终允许后，完全相同的命令不再询问。",
            "常に許可すると、まったく同じコマンドは今後確認しません。",
        ],
    ),
    (
        "interaction.always_mcp_tool",
        [
            "Always allow stops asking for this MCP tool.",
            "始终允许后，此 MCP 工具不再询问。",
            "常に許可すると、この MCP ツールは今後確認しません。",
        ],
    ),
    (
        "interaction.always_workspace_files",
        [
            "Always allow stops asking for changes to files in this workspace.",
            "始终允许后，此工作区内的文件更改不再询问。",
            "常に許可すると、このワークスペース内のファイル変更は今後確認しません。",
        ],
    ),
    (
        "interaction.always_external_tree",
        [
            "Always allow stops asking for files under {tail}.",
            "始终允许后，{tail} 下的文件不再询问。",
            "常に許可すると、{tail} 以下のファイルは今後確認しません。",
        ],
    ),
    (
        "interaction.always_request",
        [
            "Always allow stops asking for this kind of request.",
            "始终允许后，此类请求不再询问。",
            "常に許可すると、この種類のリクエストは今後確認しません。",
        ],
    ),
    // Surfaces: interaction cards.
    (
        "interaction.always_desktop_input",
        [
            "Always allow lets Reirin send input to {target} without asking.",
            "始终允许后，Reirin 向 {target} 发送输入时不再询问。",
            "常に許可すると、Reirin は確認せずに {target} へ入力を送ります。",
        ],
    ),
    (
        "interaction.always_desktop_observe",
        [
            "Always allow lets Reirin read {target} without asking.",
            "始终允许后，Reirin 读取 {target} 时不再询问。",
            "常に許可すると、Reirin は確認せずに {target} を読み取ります。",
        ],
    ),
    (
        "interaction.queue",
        [
            "{count} requests waiting",
            "{count} 个请求等待处理",
            "{count} 件のリクエストが待機中",
        ],
    ),
    ("interaction.review", ["Review", "查看", "確認"]),
    ("interaction.unknown", ["Request", "请求", "リクエスト"]),
    (
        "interaction.unsupported",
        [
            "This version of Reirin can't show this request. Cancel it, or answer it from the terminal.",
            "此版本的 Reirin 无法显示此请求。可以取消，或在终端中回应。",
            "このバージョンの Reirin ではこのリクエストを表示できません。キャンセルするか、ターミナルで応答してください。",
        ],
    ),
    (
        "interaction.cancel_request",
        ["Cancel request", "取消请求", "リクエストをキャンセル"],
    ),
    ("interaction.details", ["Details", "详细信息", "詳細"]),
    (
        "interaction.for_request",
        ["For your request", "针对你的请求", "あなたのリクエスト"],
    ),
    (
        "interaction.risk_workspace_write",
        [
            "changes files in this workspace",
            "会更改此工作区中的文件",
            "このワークスペースのファイルを変更します",
        ],
    ),
    (
        "interaction.risk_network",
        ["uses the network", "会访问网络", "ネットワークを使用します"],
    ),
    (
        "interaction.risk_outside",
        [
            "reaches outside this workspace",
            "会访问此工作区以外的位置",
            "このワークスペースの外にアクセスします",
        ],
    ),
    (
        "interaction.diff_more",
        [
            "Show full change ({count} lines)",
            "显示完整更改（{count} 行）",
            "変更全体を表示（{count} 行）",
        ],
    ),
    ("interaction.diff_less", ["Show less", "收起", "折りたたむ"]),
    // Command output.
    ("commands.title", ["Commands", "命令", "コマンド"]),
    ("commands.run", ["Run", "运行", "実行"]),
    (
        "commands.running",
        [
            "Running {name}…",
            "正在运行 {name}…",
            "{name} を実行しています…",
        ],
    ),
    // Palette slice: the Cmd/Ctrl+K action palette (views/palette.rs).
    (
        "palette.search",
        [
            "Search actions and commands",
            "搜索操作和命令",
            "アクションとコマンドを検索",
        ],
    ),
    ("palette.group_actions", ["Actions", "操作", "アクション"]),
    ("palette.group_go", ["Go to", "前往", "移動"]),
    ("palette.group_commands", ["Commands", "命令", "コマンド"]),
    (
        "palette.new_session_hint",
        [
            "Start a conversation in a folder",
            "在文件夹中开始新对话",
            "フォルダで会話を始める",
        ],
    ),
    (
        "palette.toggle_sidebar",
        [
            "Toggle sidebar",
            "显示或隐藏侧边栏",
            "サイドバーの表示を切り替え",
        ],
    ),
    (
        "palette.toggle_sidebar_hint",
        [
            "Show or hide sessions and folders",
            "显示或隐藏会话和文件夹",
            "セッションとフォルダの表示を切り替え",
        ],
    ),
    (
        "palette.toggle_inspector",
        [
            "Toggle inspector",
            "显示或隐藏检查器",
            "インスペクタの表示を切り替え",
        ],
    ),
    (
        "palette.toggle_inspector_hint",
        [
            "Show or hide activity, files and usage",
            "显示或隐藏活动、文件和用量",
            "アクティビティ、ファイル、利用状況の表示を切り替え",
        ],
    ),
    (
        "palette.settings_hint",
        [
            "Appearance, agent behaviour and notifications",
            "外观、智能体行为和通知",
            "外観、エージェントの動作、通知",
        ],
    ),
    (
        "palette.models_hint",
        [
            "Choose a model or add a provider",
            "选择模型或添加提供方",
            "モデルを選ぶ、またはプロバイダーを追加",
        ],
    ),
    (
        "palette.permissions_hint",
        [
            "Choose what reirin may do without asking",
            "选择 reirin 无需询问即可执行的操作",
            "確認なしで reirin に許可することを選ぶ",
        ],
    ),
    (
        "palette.mcp_hint",
        [
            "Connect tools and data sources",
            "连接工具和数据源",
            "ツールとデータソースを接続",
        ],
    ),
    (
        "palette.skills_hint",
        [
            "Browse and manage skills",
            "浏览和管理技能",
            "スキルを閲覧・管理",
        ],
    ),
    (
        "palette.remote",
        ["Remote machines", "远程机器", "リモートマシン"],
    ),
    (
        "palette.remote_hint",
        [
            "Connect to your other signed-in computers",
            "连接到你已登录的其他电脑",
            "サインイン済みのほかのコンピュータに接続",
        ],
    ),
    (
        "palette.crew_hint",
        [
            "Watch your digital employees work",
            "查看数字员工的工作",
            "デジタル社員の仕事を見る",
        ],
    ),
    (
        "palette.usage_hint",
        [
            "Tokens, models and spend",
            "令牌、模型和花费",
            "トークン、モデル、費用",
        ],
    ),
    (
        "palette.tree_hint",
        [
            "Browse branches and restore a conversation",
            "浏览分支并恢复对话",
            "分岐を閲覧して会話を復元",
        ],
    ),
    (
        "palette.folders_hint",
        [
            "Folders this session can work in",
            "此会话可使用的文件夹",
            "このセッションが作業できるフォルダ",
        ],
    ),
    (
        "palette.empty",
        [
            "No actions or commands match",
            "没有匹配的操作或命令",
            "一致するアクションやコマンドはありません",
        ],
    ),
    (
        "palette.loading",
        [
            "Loading commands…",
            "正在加载命令…",
            "コマンドを読み込んでいます…",
        ],
    ),
    ("palette.arguments", ["Arguments", "参数", "引数"]),
    ("palette.optional", ["Optional", "可选", "省略可"]),
    ("palette.arg_skill", ["Skill", "技能", "スキル"]),
    ("palette.arg_goal", ["Goal", "目标", "目標"]),
    ("palette.arg_name", ["Name", "名称", "名前"]),
    ("palette.arg_title", ["Title", "标题", "タイトル"]),
    ("palette.arg_path", ["Path", "路径", "パス"]),
    ("palette.arg_focus", ["Focus", "关注点", "注目点"]),
    ("palette.arg_entry", ["Entry", "条目", "エントリ"]),
    ("palette.arg_model", ["Model", "模型", "モデル"]),
    (
        "palette.send_literal",
        [
            "Send “{text}” as a message",
            "将“{text}”作为消息发送",
            "「{text}」をメッセージとして送信",
        ],
    ),
    (
        "palette.raw",
        [
            "Run as raw command…",
            "作为原始命令运行…",
            "生のコマンドとして実行…",
        ],
    ),
    (
        "palette.raw_hint",
        [
            "Type a command line to run it as is",
            "输入命令行以原样运行",
            "コマンドラインを入力してそのまま実行",
        ],
    ),
    // Settings.
    ("settings.title", ["Settings", "设置", "設定"]),
    (
        "settings.search",
        ["Search settings", "搜索设置", "設定を検索"],
    ),
    (
        "settings.no_results",
        [
            "No settings match",
            "没有匹配的设置",
            "一致する設定はありません",
        ],
    ),
    ("settings.profile", ["Profile", "个人配置", "プロファイル"]),
    ("settings.project", ["Project", "项目", "プロジェクト"]),
    ("settings.desktop", ["Desktop", "桌面端", "デスクトップ"]),
    ("settings.gated", ["Unavailable", "不可用", "利用不可"]),
    ("settings.unset", ["Unset", "取消设置", "設定を解除"]),
    ("settings.saved", ["Saved", "已保存", "保存しました"]),
    (
        "settings.reirin_path",
        ["Reirin path", "Reirin 路径", "Reirin のパス"],
    ),
    (
        "settings.reirin_path_hint",
        [
            "Takes precedence over a reirin binary next to the desktop app or on PATH.",
            "此路径优先于桌面应用同目录或 PATH 中的 reirin 可执行文件。",
            "デスクトップアプリと同じフォルダーや PATH にある reirin 実行ファイルより優先されます。",
        ],
    ),
    (
        "settings.reirin_path_invalid",
        [
            "Use an absolute path to an existing executable file: {path}",
            "请输入现有可执行文件的绝对路径：{path}",
            "実在する実行可能ファイルの絶対パスを指定してください: {path}",
        ],
    ),
    (
        "settings.global_shortcut",
        ["Summon shortcut", "唤起快捷键", "呼び出しショートカット"],
    ),
    (
        "settings.global_shortcut_hint",
        [
            "Shows Reirin from anywhere",
            "在任何位置显示 Reirin",
            "どこからでも Reirin を表示します",
        ],
    ),
    (
        "settings.record_shortcut",
        ["Record shortcut", "录制快捷键", "ショートカットを記録"],
    ),
    ("settings.notifications", ["Notifications", "通知", "通知"]),
    (
        "settings.notify_attention",
        [
            "When a session needs attention",
            "会话需要处理时",
            "セッションで対応が必要なとき",
        ],
    ),
    (
        "settings.notify_turn_finished",
        ["When a turn finishes", "一轮完成时", "ターンが完了したとき"],
    ),
    ("settings.appearance", ["Appearance", "外观", "外観"]),
    ("settings.appearance_system", ["System", "系统", "システム"]),
    ("settings.appearance_light", ["Light", "浅色", "ライト"]),
    ("settings.appearance_dark", ["Dark", "深色", "ダーク"]),
    (
        "settings.autostart",
        [
            "Start the daemon at login",
            "登录时启动守护进程",
            "ログイン時にデーモンを起動",
        ],
    ),
    (
        "settings.autostart_hint",
        [
            "Keeps this machine reachable for remote control after a restart.",
            "重启后本机仍可被远程控制。",
            "再起動後もこのマシンをリモート操作できるようにします。",
        ],
    ),
    ("settings.all", ["All", "全部", "すべて"]),
    (
        "settings.interface",
        ["Interface", "界面", "インターフェイス"],
    ),
    ("settings.agent", ["Agent", "智能体", "エージェント"]),
    ("settings.advanced", ["Advanced", "高级", "詳細"]),
    ("settings.remote", ["Remote", "远程", "リモート"]),
    (
        "settings.sidebar_width",
        ["Sidebar width", "侧边栏宽度", "サイドバーの幅"],
    ),
    (
        "settings.sidebar_width_hint",
        [
            "Width in points (180–400)",
            "宽度（180 至 400 点）",
            "幅（180〜400 ポイント）",
        ],
    ),
    ("settings.apply", ["Apply", "应用", "適用"]),
    (
        "settings.parent_gate",
        [
            "Requires {parent}",
            "需要先启用 {parent}",
            "{parent} の有効化が必要です",
        ],
    ),
    (
        "settings.rejected",
        [
            "Change was not saved: {reason}",
            "更改未保存：{reason}",
            "変更を保存できませんでした: {reason}",
        ],
    ),
    (
        "settings.workspace",
        ["Workspace", "工作区", "ワークスペース"],
    ),
    (
        "settings.no_workspace",
        [
            "Open a session to edit project settings.",
            "请先打开会话，再编辑项目设置。",
            "プロジェクト設定を編集するにはセッションを開いてください。",
        ],
    ),
    (
        "settings.loading",
        ["Loading settings…", "正在加载设置…", "設定を読み込み中…"],
    ),
    (
        "settings.press_shortcut",
        [
            "Press a shortcut…",
            "请按下快捷键…",
            "ショートカットを押してください…",
        ],
    ),
    (
        "settings.shortcut_recording_hint",
        [
            "Escape cancels; Backspace clears.",
            "按 Esc 取消，按退格键清除。",
            "Escape でキャンセル、Backspace で解除します。",
        ],
    ),
    (
        "settings.shortcut_invalid",
        [
            "Use Ctrl, Alt, Command or Super with a key.",
            "请使用 Ctrl、Alt、Command 或 Super 加按键的组合。",
            "Ctrl、Alt、Command、Super のいずれかとキーを組み合わせてください。",
        ],
    ),
    // Models.
    ("models.title", ["Models", "模型", "モデル"]),
    (
        "models.scope_short",
        [
            "Your default for every session.",
            "所有会话的默认值。",
            "すべてのセッションの既定値。",
        ],
    ),
    (
        "models.search",
        ["Search models", "搜索模型", "モデルを検索"],
    ),
    (
        "models.empty",
        [
            "No models match",
            "没有匹配的模型",
            "一致するモデルはありません",
        ],
    ),
    ("models.current", ["Current", "当前", "現在"]),
    (
        "models.effort",
        ["Reasoning effort", "推理强度", "推論の強度"],
    ),
    ("models.fast", ["Fast mode", "快速模式", "高速モード"]),
    ("models.fast_on", ["On", "开启", "オン"]),
    ("models.fast_off", ["Off", "关闭", "オフ"]),
    ("models.provider", ["Provider", "提供方", "プロバイダー"]),
    (
        "models.provider_add",
        ["Add provider", "添加提供方", "プロバイダーを追加"],
    ),
    ("models.fast_short", ["Fast", "快速", "高速"]),
    (
        "models.all_providers",
        ["All providers", "全部提供方", "すべてのプロバイダー"],
    ),
    (
        "models.effort_unavailable",
        [
            "This model has no reasoning effort settings.",
            "该模型没有推理强度设置。",
            "このモデルには推論の強度の設定がありません。",
        ],
    ),
    (
        "models.fast_hint",
        [
            "Faster responses at a higher price.",
            "响应更快，价格更高。",
            "応答が速くなり、料金が高くなります。",
        ],
    ),
    (
        "models.provider_needs_key",
        ["Needs an API key", "需要 API 密钥", "API キーが必要です"],
    ),
    (
        "models.scope",
        [
            "Saved as your default; every open session uses it from its next turn.",
            "保存为默认值；每个打开的会话从下一轮开始使用。",
            "既定値として保存され、開いているすべてのセッションが次のターンから使います。",
        ],
    ),
    ("permissions.allowed", ["Allowed", "已允许", "許可"]),
    ("permissions.denied", ["Denied", "已拒绝", "拒否"]),
    (
        "permissions.details",
        ["Technical details", "技术详情", "技術的な詳細"],
    ),
    (
        "permissions.full_confirm",
        ["Allow full access", "允许完全访问", "フルアクセスを許可"],
    ),
    (
        "permissions.full_warning",
        [
            "Full access runs every tool without asking, including commands that change or delete files.",
            "完全访问会不经询问运行所有工具，包括修改或删除文件的命令。",
            "フルアクセスでは、ファイルを変更・削除するコマンドを含むすべてのツールを確認なしで実行します。",
        ],
    ),
    (
        "permissions.no_rules",
        [
            "No saved rules yet.",
            "还没有保存的规则。",
            "保存されたルールはまだありません。",
        ],
    ),
    (
        "permissions.rules",
        ["Saved rules", "已保存的规则", "保存されたルール"],
    ),
    (
        "permissions.rules_hint",
        [
            "Rules you saved while answering permission requests. Revoking one asks again next time.",
            "回答权限请求时保存的规则。撤销后下次会再次询问。",
            "許可リクエストへの回答時に保存したルールです。取り消すと次回また確認します。",
        ],
    ),
    (
        "permissions.scope",
        [
            "Saved as your default for every session.",
            "保存为所有会话的默认值。",
            "すべてのセッションの既定値として保存されます。",
        ],
    ),
    ("providers.api_key", ["API key", "API 密钥", "API キー"]),
    (
        "providers.api_key_placeholder",
        ["Paste the key", "粘贴密钥", "キーを貼り付け"],
    ),
    ("providers.auth", ["Authentication", "认证方式", "認証"]),
    ("providers.base_url", ["Base URL", "基础 URL", "ベース URL"]),
    (
        "providers.key_note",
        [
            "Stored in reirin's private key store on this machine, never in settings files.",
            "保存在本机 reirin 的私有密钥库中，不会写入设置文件。",
            "このマシンの reirin 専用キーストアに保存され、設定ファイルには書き込まれません。",
        ],
    ),
    ("providers.auth_bearer", ["Bearer", "Bearer", "Bearer"]),
    (
        "providers.auth_header",
        ["x-api-key", "x-api-key", "x-api-key"],
    ),
    ("providers.auth_none", ["No key", "无需密钥", "キー不要"]),
    (
        "permissions.ask_hint",
        [
            "Asks before running commands or changing files.",
            "运行命令或修改文件前先询问。",
            "コマンド実行やファイル変更の前に確認します。",
        ],
    ),
    (
        "permissions.auto_hint",
        [
            "Runs safe actions automatically; asks for risky ones.",
            "自动运行安全操作，危险操作仍会询问。",
            "安全な操作は自動で実行し、危険な操作は確認します。",
        ],
    ),
    (
        "permissions.full_hint",
        [
            "Runs everything without asking.",
            "所有操作都不经询问直接运行。",
            "すべてを確認なしで実行します。",
        ],
    ),
    (
        "providers.discovering",
        [
            "Checking models…",
            "正在检查模型…",
            "モデルを確認しています…",
        ],
    ),
    (
        "providers.discover_note",
        [
            "reirin checks the model list and chooses a default when you save.",
            "保存时，reirin 会检查模型列表并选择默认模型。",
            "保存時に reirin がモデル一覧を確認し、既定のモデルを選びます。",
        ],
    ),
    ("providers.name", ["Name", "名称", "名前"]),
    (
        "providers.name_placeholder",
        ["e.g. work", "例如 work", "例: work"],
    ),
    ("providers.protocol", ["Protocol", "协议", "プロトコル"]),
    (
        "providers.protocol_chat",
        ["OpenAI Chat", "OpenAI Chat", "OpenAI Chat"],
    ),
    (
        "providers.protocol_responses",
        ["OpenAI Responses", "OpenAI Responses", "OpenAI Responses"],
    ),
    (
        "providers.protocol_anthropic",
        ["Anthropic", "Anthropic", "Anthropic"],
    ),
    (
        "providers.rekey",
        ["Re-enter key", "重新输入密钥", "キーを再入力"],
    ),
    (
        "providers.rekey_title",
        ["Re-enter API key", "重新输入 API 密钥", "API キーを再入力"],
    ),
    (
        "providers.saving",
        ["Saving…", "正在保存…", "保存しています…"],
    ),
    (
        "settings.default_model",
        ["Default model", "默认模型", "既定のモデル"],
    ),
    (
        "settings.models",
        ["Models & providers", "模型与提供方", "モデルとプロバイダー"],
    ),
    (
        "settings.no_model",
        ["No model chosen", "未选择模型", "モデル未選択"],
    ),
    ("settings.provider_active", ["In use", "使用中", "使用中"]),
    (
        "settings.provider_missing",
        ["Key missing", "缺少密钥", "キーがありません"],
    ),
    ("settings.provider_ready", ["Ready", "就绪", "準備完了"]),
    ("settings.provider_use", ["Use", "使用", "使う"]),
    (
        "settings.providers",
        ["Providers", "提供方", "プロバイダー"],
    ),
    (
        "settings.providers_empty",
        [
            "No providers yet. Add one to choose its models.",
            "还没有提供方。添加一个即可选择它的模型。",
            "プロバイダーがまだありません。追加するとそのモデルを選べます。",
        ],
    ),
    (
        "models.provider_switch",
        ["Switch provider", "切换提供方", "プロバイダーを切り替え"],
    ),
    (
        "models.context",
        ["{size} context", "{size} 上下文", "コンテキスト {size}"],
    ),
    // Pickers (models, sessions, tree, commands, permissions).
    (
        "pickers.private_models",
        [
            "Private provider models are hidden until a provider is selected.",
            "选择提供方后才能查看其私有模型。",
            "プロバイダーを選択すると、その非公開モデルが表示されます。",
        ],
    ),
    (
        "pickers.fast_unknown",
        [
            "Fast capability metadata is unavailable for this model.",
            "此模型暂未提供快速模式支持信息。",
            "このモデルの高速モード対応情報は取得できません。",
        ],
    ),
    (
        "pickers.fast_unsupported",
        [
            "This model does not support Fast mode.",
            "此模型不支持快速模式。",
            "このモデルは高速モードに対応していません。",
        ],
    ),
    ("pickers.effort_default", ["Default", "默认", "デフォルト"]),
    ("pickers.effort_none", ["None", "无", "なし"]),
    ("pickers.effort_minimal", ["Minimal", "最低", "最小"]),
    ("pickers.effort_low", ["Low", "低", "低"]),
    ("pickers.effort_medium", ["Medium", "中", "中"]),
    ("pickers.effort_high", ["High", "高", "高"]),
    ("pickers.effort_xhigh", ["Extra high", "极高", "非常に高い"]),
    ("pickers.effort_max", ["Maximum", "最高", "最大"]),
    (
        "pickers.selected_path",
        ["Selected branch", "当前分支", "選択中の分岐"],
    ),
    ("pickers.permission_ask", ["Ask", "询问", "確認"]),
    ("pickers.permission_auto", ["Auto", "自动", "自動"]),
    (
        "pickers.permission_full",
        ["Full access", "完全访问", "フルアクセス"],
    ),
    ("pickers.details", ["Details", "详情", "詳細"]),
    (
        "pickers.history_turns",
        ["Conversation turns", "对话轮次", "会話ターン数"],
    ),
    ("pickers.name", ["Name", "名称", "名前"]),
    ("pickers.description", ["Description", "描述", "説明"]),
    ("pickers.rules", ["Rules", "规则", "ルール"]),
    (
        "pickers.grants",
        ["Session approvals", "会话授权", "セッションの許可"],
    ),
    (
        "pickers.rules_view",
        ["Rule source", "规则来源", "ルールの参照元"],
    ),
    (
        "pickers.shadowed",
        [
            "User rules overridden by project rules",
            "用户规则被项目规则覆盖",
            "ユーザールールはプロジェクトルールで上書きされています",
        ],
    ),
    (
        "pickers.total_tokens",
        ["Total tokens", "总词元数", "合計トークン数"],
    ),
    (
        "pickers.request_count",
        ["Requests", "请求数", "リクエスト数"],
    ),
    ("pickers.period", ["Period", "统计周期", "集計期間"]),
    ("pickers.coverage", ["Coverage", "覆盖范围", "対象範囲"]),
    ("pickers.completeness", ["Completeness", "完整性", "完全性"]),
    ("pickers.totals", ["Totals", "总计", "合計"]),
    ("pickers.origin", ["Origin", "来源", "起点"]),
    ("pickers.complete", ["Complete", "完整", "完全"]),
    (
        "pickers.spend_estimated",
        ["Estimated cost", "估算费用", "推定コスト"],
    ),
    (
        "pickers.snapshot_time",
        ["Snapshot time", "快照时间", "スナップショット時刻"],
    ),
    (
        "pickers.window_start",
        ["Period start", "周期开始时间", "期間開始時刻"],
    ),
    ("pickers.started_at", ["Started at", "开始时间", "開始時刻"]),
    (
        "pickers.full_window",
        ["Full period covered", "已覆盖完整周期", "全期間をカバー"],
    ),
    (
        "pickers.grant_count",
        ["Approval count", "授权数量", "許可数"],
    ),
    (
        "pickers.grant_scope",
        ["Approval scope", "授权范围", "許可の範囲"],
    ),
    (
        "pickers.runtime_grants",
        [
            "Session approvals available",
            "会话授权可用",
            "セッションの許可が利用可能",
        ],
    ),
    (
        "pickers.rules_scope",
        ["Rule scope", "规则范围", "ルールの範囲"],
    ),
    ("pickers.decision", ["Decision", "决定", "判断"]),
    ("pickers.identity", ["Target", "目标", "対象"]),
    ("pickers.generation", ["Generation", "版本序号", "世代"]),
    ("pickers.tool_name", ["Tool", "工具", "ツール"]),
    ("pickers.target_path", ["Path", "路径", "パス"]),
    (
        "pickers.model_source",
        ["Model provider", "模型提供方", "モデルのプロバイダー"],
    ),
    (
        "pickers.endpoint",
        [
            "Provider endpoint",
            "提供方端点",
            "プロバイダーのエンドポイント",
        ],
    ),
    (
        "pickers.build_revision",
        ["Build revision", "构建版本", "ビルドリビジョン"],
    ),
    ("pickers.auth", ["Authentication", "身份认证", "認証"]),
    (
        "pickers.connected_providers",
        [
            "Connected providers",
            "已连接的提供方",
            "接続済みプロバイダー",
        ],
    ),
    (
        "pickers.auth_help",
        ["Sign-in guidance", "登录指引", "サインインの案内"],
    ),
    (
        "pickers.step_limit",
        ["Step limit", "步骤上限", "ステップ上限"],
    ),
    ("pickers.machine_id", ["Machine ID", "机器 ID", "マシン ID"]),
    ("pickers.platform", ["Platform", "平台", "プラットフォーム"]),
    ("pickers.online", ["Online", "在线", "オンライン"]),
    ("pickers.last_seen", ["Last seen", "上次在线", "最終接続"]),
    ("pickers.revoked", ["Revoked", "已撤销", "失効済み"]),
    ("pickers.gateway", ["Gateway", "网关", "ゲートウェイ"]),
    (
        "pickers.probed",
        ["Connection tested", "已检测连接", "接続確認済み"],
    ),
    (
        "pickers.saved_suppressed",
        [
            "Saved workspaces disabled",
            "已禁用已保存的工作区",
            "保存済みワークスペースが無効",
        ],
    ),
    (
        "pickers.max_output",
        [
            "Maximum output tokens",
            "最大输出词元数",
            "最大出力トークン数",
        ],
    ),
    // Command surfaces.
    ("surface.help", ["Help", "帮助", "ヘルプ"]),
    (
        "surface.whiteboard",
        ["Whiteboard", "白板", "ホワイトボード"],
    ),
    (
        "whiteboard.title",
        ["Prototype", "原型白板", "プロトタイプ"],
    ),
    (
        "palette.whiteboard_hint",
        [
            "Sketch wireframes by voice and pointer, then render a live prototype",
            "边语音指点边画原型，实时长出可交互界面",
            "音声とポインタでワイヤーフレームからライブプロトタイプを作成",
        ],
    ),
    ("whiteboard.mode_sketch", ["Sketch", "草图", "スケッチ"]),
    (
        "whiteboard.mode_proto",
        ["Prototype", "交互预览", "プレビュー"],
    ),
    (
        "whiteboard.device_desktop",
        ["Desktop", "桌面", "デスクトップ"],
    ),
    ("whiteboard.device_mobile", ["Mobile", "手机", "モバイル"]),
    (
        "whiteboard.live_badge",
        ["Interactive", "可交互预览", "インタラクティブ"],
    ),
    (
        "whiteboard.sketch_badge",
        ["Live Sketch", "实时草图", "ライブスケッチ"],
    ),
    ("whiteboard.tool_select", ["Select", "选择", "選択"]),
    ("whiteboard.tool_box", ["Box", "画框", "枠"]),
    ("whiteboard.tool_pen", ["Pen", "画笔", "ペン"]),
    ("whiteboard.tool_laser", ["Pointer", "指针", "ポインタ"]),
    (
        "whiteboard.clear_strokes",
        ["Clear Ink", "清笔迹", "線を消去"],
    ),
    (
        "whiteboard.as_wireframe",
        ["Wireframe", "退回草图", "枠に戻す"],
    ),
    ("whiteboard.as_ui", ["UI View", "转为界面", "UI表示"]),
    (
        "whiteboard.render_proto",
        ["Full Render", "完整呈现", "全体レンダリング"],
    ),
    (
        "whiteboard.rendering_proto",
        ["Rendering...", "呈现中...", "生成中..."],
    ),
    ("whiteboard.add_box", ["+ Box", "+ 新建框", "+ ボックス"]),
    ("whiteboard.redo", ["Redo", "重做", "やり直し"]),
    (
        "whiteboard.asr_connected",
        ["ASR Ready", "语音已连", "ASR接続済"],
    ),
    ("whiteboard.asr_setup", ["Set ASR", "配置语音", "ASR設定"]),
    (
        "whiteboard.asr_label",
        ["ASR Endpoint", "语音识别服务地址", "音声認識URL"],
    ),
    (
        "whiteboard.implement",
        ["Build Code", "落地代码", "コード生成"],
    ),
    (
        "whiteboard.implementing",
        ["Launching...", "提交中...", "送信中..."],
    ),
    (
        "whiteboard.empty_title",
        [
            "Sketch rough boxes, speak what it should become",
            "先随便画几个方框，边说边长出真实界面",
            "ラフな枠を描き、音声でUIを形にする",
        ],
    ),
    (
        "whiteboard.empty_hint",
        [
            "Draw boxes (R), circle with Pen (D), point with Pointer (P), then click Full Render",
            "拖画方框 (R)、红笔圈注 (D)、激光指针 (P) 边指边说，最后点「完整呈现」或「落地代码」",
            "Rで枠を描画、Dで手書き、Pで指しながら音声入力し「全体レンダリング」",
        ],
    ),
    (
        "whiteboard.inspector_title",
        ["Box Inspector", "组件属性", "ボックス設定"],
    ),
    ("whiteboard.pin", ["Pin", "锁定", "固定"]),
    ("whiteboard.pinned", ["Pinned", "已锁定", "固定済"]),
    ("whiteboard.field_title", ["Title", "标题", "タイトル"]),
    ("whiteboard.field_kind", ["Kind", "类型", "種別"]),
    (
        "whiteboard.field_repo_ref",
        ["Repo File", "关联仓库文件", "リポジトリファイル"],
    ),
    ("whiteboard.field_notes", ["Notes", "说明备注", "メモ"]),
    (
        "whiteboard.notes_placeholder",
        [
            "Responsibilities, API, constraints...",
            "职责、接口、约束条件...",
            "責務・API・制約...",
        ],
    ),
    ("whiteboard.delete_box", ["Delete", "删除", "削除"]),
    (
        "whiteboard.voice_notes",
        ["Bound Voice Notes", "绑定的语音备注", "紐付け音声メモ"],
    ),
    ("whiteboard.speak", ["Speak", "语音输入", "音声入力"]),
    (
        "whiteboard.stop_voice",
        ["Stop & Send", "停止并发送", "停止して送信"],
    ),
    (
        "whiteboard.transcribing",
        ["Transcribing...", "识别中...", "文字起こし中..."],
    ),
    (
        "whiteboard.prompt_placeholder",
        [
            "Speak or tell Reirin what to build here (e.g. 'Turn #5 into an AI insights chat card')...",
            "语音或输入告诉 Reirin 怎么画（如：把 #5 草图框画成 AI 洞察对话卡片，或给顶栏加个日期筛选）...",
            "音声またはテキストでUIの変更を指示（例：#5 をAIチャットカードにする）...",
        ],
    ),
    ("whiteboard.codraw", ["Co-Draw", "协同绘制", "共同描画"]),
    (
        "whiteboard.codrawing",
        ["Drawing...", "绘制中...", "描画中..."],
    ),
    ("surface.usage", ["Usage", "用量", "利用状況"]),
    (
        "usage.session_turns",
        ["Session turns", "会话轮次", "セッションのターン数"],
    ),
    ("surface.status", ["Status", "状态", "ステータス"]),
    ("surface.mcp", ["MCP servers", "MCP 服务器", "MCP サーバー"]),
    (
        "surface.mcp_add",
        ["Add MCP server", "添加 MCP 服务器", "MCP サーバーを追加"],
    ),
    (
        "surface.mcp_tools",
        ["{count} tools", "{count} 个工具", "ツール {count} 個"],
    ),
    ("surface.skills", ["Skills", "技能", "スキル"]),
    ("surface.allowlist", ["Allowlist", "允许列表", "許可リスト"]),
    ("surface.permissions", ["Permissions", "权限", "権限"]),
    (
        "surface.saved_rules",
        ["Saved rules", "已保存的规则", "保存済みのルール"],
    ),
    (
        "surface.computer",
        ["Computer use", "电脑操作", "コンピューター操作"],
    ),
    ("surface.login", ["Sign in", "登录", "サインイン"]),
    ("surface.review", ["Review", "审查", "レビュー"]),
    ("surface.retro", ["Retrospective", "回顾", "振り返り"]),
    (
        "surface.compact",
        ["Compact context", "压缩上下文", "コンテキストを圧縮"],
    ),
    ("surface.undo", ["Undo", "撤销", "取り消し"]),
    (
        "surface.copy",
        ["Copy last reply", "复制上一条回复", "直前の応答をコピー"],
    ),
    (
        "surface.copied",
        [
            "Copied the last reply",
            "已复制上一条回复",
            "直前の応答をコピーしました",
        ],
    ),
    (
        "surface.nothing_to_copy",
        [
            "Nothing to copy yet",
            "暂无可复制的内容",
            "コピーできる内容はまだありません",
        ],
    ),
    ("surface.trace", ["Trace", "追踪", "トレース"]),
    ("surface.sound", ["Sound", "声音", "サウンド"]),
    ("surface.alias", ["Aliases", "别名", "エイリアス"]),
    ("surface.version", ["Version", "版本", "バージョン"]),
    (
        "surface.empty",
        [
            "Nothing to show",
            "没有可显示的内容",
            "表示する内容はありません",
        ],
    ),
    // Crew (fortress pages).
    ("crew.title", ["Crew", "团队", "クルー"]),
    ("crew.fortress", ["Fortress", "堡垒", "要塞"]),
    ("crew.party", ["Party", "队伍", "パーティー"]),
    ("crew.quests", ["Quests", "任务", "クエスト"]),
    ("crew.hall", ["Hall", "大厅", "広間"]),
    ("crew.cemetery", ["Cemetery", "墓园", "墓地"]),
    (
        "crew.empty",
        [
            "No crew activity yet",
            "暂无团队活动",
            "クルーの活動はまだありません",
        ],
    ),
    (
        "crew.level",
        ["Level {level}", "等级 {level}", "レベル {level}"],
    ),
    (
        "crew.xp",
        [
            "{xp} XP · next level {next}",
            "{xp} 经验 · 下一级 {next}",
            "{xp} XP · 次のレベル {next}",
        ],
    ),
    (
        "crew.max_level",
        ["Maximum level", "已达最高等级", "最高レベル"],
    ),
    // Surfaces: crew overview.
    ("crew.overview", ["Overview", "概览", "概要"]),
    ("crew.filter", ["Show", "显示", "表示"]),
    ("crew.filter_all", ["All", "全部", "すべて"]),
    ("crew.filter_working", ["Working", "工作中", "作業中"]),
    ("crew.filter_waiting", ["Waiting", "等待中", "待機中"]),
    ("crew.filter_idle", ["Idle", "空闲", "待機"]),
    (
        "crew.role_main",
        ["Main agent", "主智能体", "メインエージェント"],
    ),
    ("crew.role_planner", ["Planner", "规划器", "プランナー"]),
    (
        "crew.role_subagent",
        ["Subagent", "子智能体", "サブエージェント"],
    ),
    (
        "crew.follow",
        ["Follow selected", "跟随所选成员", "選択中のメンバーを追跡"],
    ),
    (
        "crew.next_working",
        ["Next working", "下一位工作中成员", "次の作業中メンバー"],
    ),
    (
        "crew.help",
        [
            "1–5 / Tab pages · arrows / hjkl select · n next working · WASD pan · f follow · Enter details · q close",
            "1–5 / Tab 切页 · 方向键 / hjkl 选择 · n 下一位工作中成员 · WASD 平移 · f 跟随 · Enter 详情 · q 关闭",
            "1–5 / Tab ページ · 矢印 / hjkl 選択 · n 次の作業中メンバー · WASD 移動 · f 追跡 · Enter 詳細 · q 閉じる",
        ],
    ),
    (
        "crew.main",
        ["Main agent", "主智能体", "メインエージェント"],
    ),
    ("crew.knight", ["Knight", "骑士", "騎士"]),
    ("crew.mercenary", ["Mercenary", "佣兵", "傭兵"]),
    ("crew.strategist", ["Strategist", "军师", "軍師"]),
    ("crew.herald", ["Herald", "传令官", "伝令官"]),
    ("crew.archive", ["Archive", "档案馆", "書庫"]),
    ("crew.forge", ["Forge", "锻造坊", "鍛冶場"]),
    ("crew.alchemy", ["Alchemy Lab", "炼金室", "錬金術研究室"]),
    ("crew.gatehouse", ["Gatehouse", "门楼", "門楼"]),
    ("crew.war_room", ["War Room", "作战室", "作戦室"]),
    ("crew.barracks", ["Barracks", "兵营", "兵舎"]),
    ("crew.idle", ["Idle", "空闲", "待機中"]),
    ("crew.thinking", ["Thinking", "思考中", "思考中"]),
    ("crew.tool", ["Working", "工作中", "作業中"]),
    ("crew.awaiting", ["Awaiting input", "等待输入", "入力待ち"]),
    ("crew.failed", ["Failed", "失败", "失敗"]),
    ("crew.done", ["Completed", "已完成", "完了"]),
    ("crew.off", ["Off duty", "未启用", "非番"]),
    ("crew.queued", ["Queued", "排队中", "待機列"]),
    ("crew.cancelled", ["Cancelled", "已取消", "キャンセル済み"]),
    ("crew.interrupted", ["Interrupted", "已中断", "中断"]),
    ("crew.task", ["Task", "任务", "タスク"]),
    ("crew.activity", ["Activity", "当前活动", "現在の作業"]),
    ("crew.latest", ["Latest output", "最新输出", "最新の出力"]),
    (
        "crew.metrics",
        [
            "{elapsed} · {steps} steps · {tokens} tokens",
            "{elapsed} · {steps} 步 · {tokens} token",
            "{elapsed} · {steps} ステップ · {tokens} トークン",
        ],
    ),
    ("crew.goal", ["Mission", "使命", "ミッション"]),
    ("crew.done_when", ["Done when", "完成条件", "完了条件"]),
    ("crew.assumptions", ["Assumptions", "前提假设", "前提"]),
    ("crew.unverified", ["Unverified", "尚未验证", "未検証"]),
    (
        "crew.changed",
        ["Goal changed", "目标已更改", "目標が変更されました"],
    ),
    ("crew.deeds", ["Recent deeds", "近期功绩", "最近の功績"]),
    ("crew.lifetime", ["Lifetime facts", "累计事实", "累積実績"]),
    (
        "crew.tests_fixed",
        ["Tests fixed", "修复的测试", "修正したテスト"],
    ),
    (
        "crew.stages_cleared",
        ["Stages cleared", "完成的阶段", "達成した段階"],
    ),
    (
        "crew.files_committed",
        [
            "Files committed",
            "已提交的文件修改",
            "確定したファイル変更",
        ],
    ),
    (
        "crew.turns_completed",
        ["Turns completed", "完成的轮次", "完了したターン"],
    ),
    (
        "crew.approvals_granted",
        ["Approvals granted", "已批准的请求", "承認したリクエスト"],
    ),
    (
        "crew.streak",
        ["Success streak", "连续成功次数", "連続成功回数"],
    ),
    ("crew.achievements", ["Achievements", "成就", "実績"]),
    ("crew.locked", ["Locked", "未解锁", "未解除"]),
    ("crew.unlocked", ["Unlocked", "已解锁", "解除済み"]),
    (
        "crew.unlocks",
        ["Fortress unlocks", "堡垒解锁项目", "要塞の解放要素"],
    ),
    (
        "crew.cemetery_unavailable",
        ["Cemetery unavailable", "墓园不可用", "墓地を利用できません"],
    ),
    (
        "crew.cemetery_incomplete",
        [
            "Cemetery incomplete: {error}",
            "墓园记录不完整：{error}",
            "墓地の記録が不完全です：{error}",
        ],
    ),
    (
        "crew.cemetery_empty",
        [
            "No retired agents yet",
            "暂无退役智能体",
            "引退したエージェントはいません",
        ],
    ),
    (
        "crew.host_outcome",
        [
            "Host-recorded outcome",
            "主机记录的结果",
            "ホストが記録した結果",
        ],
    ),
    (
        "crew.self_report",
        [
            "Agent self-report, not verified",
            "智能体自述，未经验证",
            "エージェントの自己申告（未検証）",
        ],
    ),
    (
        "crew.no_report",
        [
            "No self-report left",
            "未留下自述",
            "自己申告は残されていません",
        ],
    ),
    (
        "crew.cause",
        ["Reported cause", "自述原因", "申告された理由"],
    ),
    ("crew.bio", ["Biography", "生平", "略歴"]),
    ("crew.last_words", ["Last words", "最后的话", "最後の言葉"]),
    ("crew.detail", ["Details", "详情", "詳細"]),
    (
        "crew.more",
        [
            "{count} more employees",
            "另有 {count} 位成员",
            "ほか {count} 人",
        ],
    ),
    (
        "crew.mission_facts",
        ["Mission facts", "本次使命的事实", "今回のミッションの実績"],
    ),
    (
        "crew.tool_calls",
        ["Tool calls", "工具调用", "ツール呼び出し"],
    ),
    (
        "crew.failed_tools",
        ["Failed tools", "失败的工具调用", "失敗したツール呼び出し"],
    ),
    ("crew.award_xp", ["+{xp} XP", "+{xp} 经验", "+{xp} XP"]),
    (
        "crew.unlock_1",
        [
            "Palisade and six facilities",
            "木栅栏与六座设施",
            "木柵と6つの施設",
        ],
    ),
    (
        "crew.unlock_2",
        ["Gatehouse banners", "门楼旗帜", "門楼の旗"],
    ),
    ("crew.unlock_3", ["Road lanterns", "道路灯笼", "道の灯籠"]),
    (
        "crew.unlock_4",
        ["West watchtower", "西瞭望塔", "西の見張り塔"],
    ),
    ("crew.unlock_5", ["Stone walls", "石墙", "石壁"]),
    ("crew.unlock_6", ["Herb garden", "药草园", "薬草園"]),
    (
        "crew.unlock_7",
        ["Plaza fountain", "广场喷泉", "広場の噴水"],
    ),
    ("crew.unlock_8", ["Market stalls", "集市摊位", "市場の屋台"]),
    (
        "crew.unlock_9",
        ["East watchtower", "东瞭望塔", "東の見張り塔"],
    ),
    ("crew.unlock_10", ["Golden spire", "金色尖塔", "黄金の尖塔"]),
    (
        "crew.ach_first_green",
        ["First Green", "初见绿灯", "初めての成功"],
    ),
    (
        "crew.ach_bug_squasher",
        ["Bug Squasher", "缺陷克星", "バグ退治"],
    ),
    (
        "crew.ach_steady_hands",
        ["Steady Hands", "稳如磐石", "確かな手腕"],
    ),
    ("crew.ach_flawless", ["Flawless", "毫无差错", "完全無欠"]),
    (
        "crew.ach_full_clear",
        ["Full Clear", "全数完成", "全項目達成"],
    ),
    ("crew.ach_trusted", ["Trusted", "值得信赖", "信頼の証"]),
    ("crew.ach_promotion", ["Promotion", "晋升", "昇格"]),
    (
        "crew.ach_condition_first_green",
        [
            "Fix the first failing test",
            "修复首个失败的测试",
            "失敗したテストを初めて修正",
        ],
    ),
    (
        "crew.ach_condition_bug_squasher",
        [
            "Fix 5 failing tests",
            "修复 5 个失败的测试",
            "失敗したテストを5つ修正",
        ],
    ),
    (
        "crew.ach_condition_steady_hands",
        [
            "Complete 10 consecutive tool calls without failure",
            "连续完成 10 次无失败的工具调用",
            "ツール呼び出しを10回連続で成功させる",
        ],
    ),
    (
        "crew.ach_condition_flawless",
        [
            "Complete a turn with at least 3 tools and no failures",
            "在至少调用 3 次工具且无失败的情况下完成一轮",
            "ツールを3回以上使い失敗なくターンを完了",
        ],
    ),
    (
        "crew.ach_condition_full_clear",
        [
            "Complete a checklist with at least 3 stages",
            "完成至少包含 3 个阶段的全部清单",
            "3段階以上のチェックリストをすべて完了",
        ],
    ),
    (
        "crew.ach_condition_trusted",
        [
            "Receive 10 approvals",
            "累计获得 10 次批准",
            "承認を10回受ける",
        ],
    ),
    (
        "crew.ach_condition_promotion",
        [
            "Reach project level 5",
            "项目等级达到 5",
            "プロジェクトレベル5に到達",
        ],
    ),
    // Remote machines: the account's machine list (views/remote.rs).
    (
        "remote.title",
        ["Remote machines", "远程机器", "リモートマシン"],
    ),
    (
        "remote.subtitle",
        [
            "Every computer signed in to your account with Reirin running shows up here.",
            "所有登录了你的账户并运行 Reirin 的电脑都会显示在这里。",
            "あなたのアカウントでサインインし Reirin を実行しているコンピュータがここに表示されます。",
        ],
    ),
    (
        "remote.none",
        [
            "No other machines yet. Sign in with the same account on another computer and it appears here.",
            "还没有其他机器。在另一台电脑上使用同一账户登录后，它会显示在这里。",
            "ほかのマシンはまだありません。別のコンピュータで同じアカウントにサインインすると、ここに表示されます。",
        ],
    ),
    ("remote.platform_linux", ["Linux", "Linux", "Linux"]),
    ("remote.platform_macos", ["macOS", "macOS", "macOS"]),
    ("remote.platform_windows", ["Windows", "Windows", "Windows"]),
    ("remote.online", ["Online", "在线", "オンライン"]),
    ("remote.offline", ["Offline", "离线", "オフライン"]),
    (
        "remote.this_machine",
        ["This machine", "本机", "このマシン"],
    ),
    (
        "remote.last_seen",
        ["Last seen {time}", "上次在线 {time}", "最終接続 {time}"],
    ),
    (
        "remote.last_seen_unknown",
        [
            "Never seen online",
            "从未在线",
            "オンラインになったことはありません",
        ],
    ),
    (
        "remote.more_actions",
        ["Actions for {name}", "{name} 的操作", "{name} の操作"],
    ),
    ("remote.connect", ["Connect", "连接", "接続"]),
    (
        "remote.connect_hint",
        [
            "Opens a new window with this machine's sessions",
            "打开一个显示该机器会话的新窗口",
            "このマシンのセッションを新しいウィンドウで開きます",
        ],
    ),
    ("remote.forget", ["Forget", "移除", "削除"]),
    (
        "remote.forget_title",
        [
            "Forget {name}?",
            "从账户中移除 {name}？",
            "{name} をアカウントから削除しますか？",
        ],
    ),
    (
        "remote.forget_detail",
        [
            "It leaves your account and its open connections close. It rejoins when remote access is turned on there again.",
            "它将离开你的账户，现有连接会关闭。在该机器上重新开启远程访问后，它会重新加入。",
            "アカウントから外れ、開いている接続は閉じられます。そのマシンでリモートアクセスを再びオンにすると戻ります。",
        ],
    ),
    ("remote.sign_in", ["Sign in", "登录", "サインイン"]),
    (
        "remote.signed_out_title",
        [
            "Sign in to see your machines",
            "登录以查看你的机器",
            "サインインしてマシンを表示",
        ],
    ),
    (
        "remote.signed_out_body",
        [
            "Computers signed in to the same account find each other automatically. There is nothing to pair.",
            "登录同一账户的电脑会自动互相发现，无需配对。",
            "同じアカウントでサインインしたコンピュータは自動的に互いを見つけます。ペアリングは不要です。",
        ],
    ),
    (
        "remote.access_off_title",
        [
            "Remote access is off",
            "远程访问已关闭",
            "リモートアクセスはオフです",
        ],
    ),
    (
        "remote.access_off_body",
        [
            "Your other devices can't control this machine.",
            "你的其他设备无法控制本机。",
            "ほかのデバイスからこのマシンを操作できません。",
        ],
    ),
    (
        "remote.access_switch",
        [
            "Let my other signed-in devices control this machine",
            "允许我已登录的其他设备控制本机",
            "サインイン済みのほかのデバイスからこのマシンを操作できるようにする",
        ],
    ),
    (
        "remote.forgotten_title",
        [
            "{name} was removed from your account",
            "{name} 已从你的账户中移除",
            "{name} はアカウントから削除されました",
        ],
    ),
    (
        "remote.forgotten_body",
        [
            "Add it back to control it from your other devices and connect from here.",
            "将它加回后，即可从其他设备控制它，并从这里连接其他机器。",
            "戻すと、ほかのデバイスから操作でき、ここからも接続できます。",
        ],
    ),
    ("remote.add_back", ["Add back", "重新加入", "戻す"]),
    (
        "remote.gateway_unreachable",
        [
            "Gateway unreachable",
            "无法连接网关",
            "ゲートウェイに接続できません",
        ],
    ),
    (
        "remote.guide_offline",
        [
            "The machine is not reachable through the gateway. Make sure its Reirin daemon is running and online (enable daemon autostart there), then retry.",
            "无法通过网关连接该机器。请确认其 Reirin 守护进程正在运行且在线（可在该机器上启用守护进程自动启动），然后重试。",
            "ゲートウェイ経由でそのマシンに接続できません。そのマシンで Reirin デーモンが起動しオンラインであること（デーモンの自動起動を有効にできます）を確認してから再試行してください。",
        ],
    ),
    (
        "remote.guide_auth",
        [
            "The gateway rejected this machine's credentials or the machine's key did not match your account. Sign in again.",
            "网关拒绝了本机的凭据，或该机器的密钥与你的账户不匹配。请重新登录。",
            "ゲートウェイがこのマシンの資格情報を拒否したか、マシンの鍵がアカウントと一致しませんでした。再度サインインしてください。",
        ],
    ),
    (
        "remote.guide_signed_out",
        [
            "Remote machines come from your account. Sign in to see and connect to them.",
            "远程机器来自你的账户。请登录以查看并连接它们。",
            "リモートマシンはアカウントから取得されます。サインインして表示・接続してください。",
        ],
    ),
    (
        "remote.guide_forbidden",
        [
            "A remote controller cannot stop that machine's daemon, change its autostart or remote access, or forget machines. Do this on that machine.",
            "远程控制端不能停止该机器的守护进程、更改其自动启动或远程访问，也不能移除机器。请在该机器上操作。",
            "リモートの操作元からは、そのマシンのデーモンの停止、自動起動やリモートアクセスの変更、マシンの削除はできません。そのマシン上で操作してください。",
        ],
    ),
    // Protocol error codes (`error.data.code`).
    (
        "error.daemon_version_mismatch",
        [
            "The daemon runs a different protocol version",
            "守护进程的协议版本不同",
            "デーモンのプロトコルバージョンが異なります",
        ],
    ),
    (
        "error.daemon_busy",
        [
            "The daemon is busy with running turns or pending questions",
            "守护进程正在运行轮次或有待处理事项",
            "デーモンはターンの実行中か、確認事項が保留中です",
        ],
    ),
    (
        "error.session_not_found",
        [
            "That session no longer exists",
            "该会话已不存在",
            "そのセッションは存在しません",
        ],
    ),
    (
        "error.session_busy",
        [
            "Another Reirin process holds this session",
            "另一个 Reirin 进程正在使用此会话",
            "別の Reirin プロセスがこのセッションを使用しています",
        ],
    ),
    (
        "error.draft_conflict",
        [
            "The draft changed in another window",
            "草稿已在其他窗口中更改",
            "下書きが別のウインドウで変更されました",
        ],
    ),
    (
        "error.interaction_closed",
        [
            "Already answered elsewhere",
            "已在其他位置答复",
            "すでに別の場所で回答済みです",
        ],
    ),
    (
        "error.turn_not_running",
        [
            "No turn is running",
            "当前没有运行中的轮次",
            "実行中のターンはありません",
        ],
    ),
    (
        "error.invalid_params",
        [
            "The request was not valid",
            "请求无效",
            "リクエストが無効です",
        ],
    ),
    (
        "error.permission_denied",
        ["Permission denied", "权限被拒绝", "権限がありません"],
    ),
    (
        "error.remote_signed_out",
        [
            "Sign in to use remote machines",
            "请登录以使用远程机器",
            "リモートマシンを使うにはサインインしてください",
        ],
    ),
    // Desktop-only: a remote window's tunnel closed because this machine left the account.
    (
        "error.remote_forgotten",
        [
            "This machine was removed from your account. Open Remote machines in the main window to add it back.",
            "本机已从你的账户中移除。请在主窗口打开“远程机器”将其重新加入。",
            "このマシンはアカウントから削除されました。メインウィンドウでリモートマシンを開いて戻してください。",
        ],
    ),
    (
        "error.remote_forbidden",
        [
            "Not allowed from a remote controller",
            "远程控制端不允许执行此操作",
            "リモートの操作元からは実行できません",
        ],
    ),
    (
        "error.remote_offline",
        [
            "That machine is offline",
            "该机器处于离线状态",
            "そのマシンはオフラインです",
        ],
    ),
    (
        "error.remote_auth",
        [
            "The remote machine could not be authenticated",
            "无法验证远程机器",
            "リモートマシンを認証できませんでした",
        ],
    ),
    (
        "error.blob_too_large",
        [
            "The file is too large to send",
            "文件过大，无法发送",
            "ファイルが大きすぎて送信できません",
        ],
    ),
    (
        "error.not_supported",
        [
            "Not supported by this daemon",
            "此守护进程不支持该操作",
            "このデーモンではサポートされていません",
        ],
    ),
    (
        "error.unknown",
        [
            "Something went wrong: {message}",
            "出现问题：{message}",
            "問題が発生しました: {message}",
        ],
    ),
    // Drag and drop.
    (
        "drag.drop_here",
        [
            "Drop to attach",
            "拖放到此处以附加",
            "ここにドロップして添付",
        ],
    ),
    (
        "drag.drag_out",
        [
            "Drag to copy {name}",
            "拖动以复制 {name}",
            "ドラッグして {name} をコピー",
        ],
    ),
    (
        "drag.attached",
        [
            "Attached {count} files",
            "已附加 {count} 个文件",
            "ファイルを {count} 個添付しました",
        ],
    ),
    // Shared controls.
    ("common.ok", ["OK", "确定", "OK"]),
    ("common.cancel", ["Cancel", "取消", "キャンセル"]),
    ("common.close", ["Close", "关闭", "閉じる"]),
    ("common.save", ["Save", "保存", "保存"]),
    ("common.apply", ["Apply", "应用", "適用"]),
    ("common.retry", ["Retry", "重试", "再試行"]),
    ("common.open", ["Open", "打开", "開く"]),
    ("common.edit", ["Edit", "编辑", "編集"]),
    ("common.delete", ["Delete", "删除", "削除"]),
    ("common.refresh", ["Refresh", "刷新", "更新"]),
    ("common.search", ["Search", "搜索", "検索"]),
    (
        "common.loading",
        ["Loading…", "正在加载…", "読み込んでいます…"],
    ),
    (
        "common.empty",
        ["Nothing here yet", "暂无内容", "まだ何もありません"],
    ),
    ("common.back", ["Back", "返回", "戻る"]),
    ("common.next", ["Next", "下一页", "次へ"]),
    ("common.previous", ["Previous", "上一页", "前へ"]),
    ("common.done", ["Done", "完成", "完了"]),
    ("common.yes", ["Yes", "是", "はい"]),
    ("common.no", ["No", "否", "いいえ"]),
    ("common.on", ["On", "开启", "オン"]),
    ("common.off", ["Off", "关闭", "オフ"]),
    ("common.show_more", ["Show more", "显示更多", "さらに表示"]),
    ("common.show_less", ["Show less", "收起", "表示を減らす"]),
    ("common.dismiss", ["Dismiss", "关闭提示", "閉じる"]),
    ("common.copy", ["Copy", "复制", "コピー"]),
    ("common.copied", ["Copied", "已复制", "コピーしました"]),
    ("common.more", ["More actions", "更多操作", "その他の操作"]),
    // Durations and relative times.
    ("time.just_now", ["Just now", "刚刚", "たった今"]),
    ("time.seconds", ["{n}s", "{n} 秒", "{n} 秒"]),
    (
        "time.minutes",
        ["{m}m {s}s", "{m} 分 {s} 秒", "{m} 分 {s} 秒"],
    ),
    (
        "time.hours",
        ["{h}h {m}m", "{h} 小时 {m} 分", "{h} 時間 {m} 分"],
    ),
    (
        "time.minutes_ago",
        ["{n} min ago", "{n} 分钟前", "{n} 分前"],
    ),
    ("time.hours_ago", ["{n} h ago", "{n} 小时前", "{n} 時間前"]),
    ("time.days_ago", ["{n} d ago", "{n} 天前", "{n} 日前"]),
    ("time.minutes_short", ["{n}m", "{n} 分前", "{n} 分前"]),
    ("time.hours_short", ["{n}h", "{n} 小时前", "{n} 時間前"]),
    ("time.days_short", ["{n}d", "{n} 天前", "{n} 日前"]),
    // MCP servers, skills and first-run onboarding (views/extensions.rs, views/onboarding.rs).
    ("mcp.servers", ["Servers", "服务器", "サーバー"]),
    ("mcp.add", ["Add server", "添加服务器", "サーバーを追加"]),
    ("mcp.adding", ["Adding…", "正在添加…", "追加中…"]),
    (
        "mcp.add_failed",
        [
            "The server could not be saved.",
            "无法保存该服务器。",
            "サーバーを保存できませんでした。",
        ],
    ),
    (
        "mcp.all_servers",
        ["All servers", "全部服务器", "すべてのサーバー"],
    ),
    ("mcp.kind", ["Server type", "服务器类型", "サーバーの種類"]),
    (
        "mcp.local",
        ["Local command", "本地命令", "ローカルコマンド"],
    ),
    ("mcp.remote", ["HTTP URL", "HTTP 地址", "HTTP URL"]),
    ("mcp.name", ["Name", "名称", "名前"]),
    (
        "mcp.name_placeholder",
        ["e.g. files", "例如 files", "例: files"],
    ),
    (
        "mcp.name_hint",
        [
            "Letters, digits, - and _. Tools appear under this name.",
            "字母、数字、- 和 _。工具会以此名称显示。",
            "英数字、- と _。ツールはこの名前で表示されます。",
        ],
    ),
    (
        "mcp.name_replaces",
        [
            "A server with this name exists; adding replaces it.",
            "已有同名服务器；添加会替换它。",
            "同じ名前のサーバーがあります。追加すると置き換えます。",
        ],
    ),
    ("mcp.command", ["Command", "命令", "コマンド"]),
    (
        "mcp.command_hint",
        [
            "The program to start, such as npx or a full path.",
            "要启动的程序，例如 npx 或完整路径。",
            "起動するプログラム（npx やフルパスなど）。",
        ],
    ),
    ("mcp.arguments", ["Arguments", "参数", "引数"]),
    (
        "mcp.arguments_hint",
        [
            "Optional, separated by spaces.",
            "可选，以空格分隔。",
            "任意。スペースで区切ります。",
        ],
    ),
    ("mcp.url", ["Server URL", "服务器地址", "サーバー URL"]),
    (
        "mcp.url_hint",
        [
            "HTTPS, or HTTP to this machine with a port.",
            "使用 HTTPS，或带端口的本机 HTTP 地址。",
            "HTTPS、またはポート付きのこのマシンへの HTTP。",
        ],
    ),
    ("mcp.error_required", ["Required", "必填", "必須"]),
    (
        "mcp.error_name",
        [
            "Use only letters, digits, - and _.",
            "只能使用字母、数字、- 和 _。",
            "英数字、- と _ のみ使用できます。",
        ],
    ),
    (
        "mcp.error_command",
        [
            "Enter the program only; put its arguments below.",
            "只填写程序；参数请填在下方。",
            "プログラムのみを入力し、引数は下に入力してください。",
        ],
    ),
    (
        "mcp.error_url",
        [
            "Enter a full URL starting with https://.",
            "请输入以 https:// 开头的完整地址。",
            "https:// で始まる完全な URL を入力してください。",
        ],
    ),
    (
        "mcp.error_insecure",
        [
            "Use HTTPS. Plain HTTP works only for this machine with a port.",
            "请使用 HTTPS。普通 HTTP 仅适用于带端口的本机地址。",
            "HTTPS を使用してください。HTTP はポート付きのこのマシンのみ使用できます。",
        ],
    ),
    ("mcp.connected", ["Connected", "已连接", "接続済み"]),
    ("mcp.starting", ["Starting", "正在启动", "起動中"]),
    ("mcp.failed", ["Failed", "失败", "失敗"]),
    (
        "mcp.needs_auth",
        ["Needs sign-in", "需要登录", "サインインが必要"],
    ),
    (
        "mcp.needs_approval",
        ["Needs approval", "待批准", "承認待ち"],
    ),
    ("mcp.rejected", ["Blocked", "已阻止", "ブロック済み"]),
    ("mcp.off", ["Off", "已关闭", "オフ"]),
    ("mcp.disconnected", ["Not connected", "未连接", "未接続"]),
    (
        "mcp.source_profile",
        ["Your profile", "你的配置", "あなたのプロファイル"],
    ),
    (
        "mcp.source_workspace",
        ["This workspace", "此工作区", "このワークスペース"],
    ),
    ("mcp.source_editor", ["Editor", "编辑器", "エディター"]),
    ("mcp.one_tool", ["1 tool", "1 个工具", "ツール 1 個"]),
    (
        "mcp.resources_count",
        ["{count} resources", "{count} 个资源", "リソース {count} 個"],
    ),
    (
        "mcp.one_resource",
        ["1 resource", "1 个资源", "リソース 1 個"],
    ),
    (
        "mcp.prompts_count",
        [
            "{count} prompts",
            "{count} 个提示词",
            "プロンプト {count} 個",
        ],
    ),
    (
        "mcp.one_prompt",
        ["1 prompt", "1 个提示词", "プロンプト 1 個"],
    ),
    (
        "mcp.more_actions",
        [
            "More actions for {name}",
            "{name} 的更多操作",
            "{name} のその他の操作",
        ],
    ),
    (
        "mcp.show_details",
        ["Show details", "查看详情", "詳細を表示"],
    ),
    ("mcp.approve", ["Approve", "批准", "承認"]),
    ("mcp.approve_all", ["Approve all", "全部批准", "すべて承認"]),
    ("mcp.reject", ["Block", "阻止", "ブロック"]),
    ("mcp.sign_in", ["Sign in", "登录", "サインイン"]),
    ("mcp.sign_out", ["Sign out", "退出登录", "サインアウト"]),
    ("mcp.remove", ["Remove", "移除", "削除"]),
    ("mcp.reset", ["Reset", "重置", "リセット"]),
    (
        "mcp.restart_all",
        ["Restart all", "全部重启", "すべて再起動"],
    ),
    ("mcp.restarting", ["Restarting…", "正在重启…", "再起動中…"]),
    (
        "mcp.remove_title",
        ["Remove {name}?", "移除 {name}？", "{name} を削除しますか？"],
    ),
    (
        "mcp.remove_detail",
        [
            "It is removed from your profile and its tools stop being available.",
            "它会从你的配置中移除，其工具将不再可用。",
            "プロファイルから削除され、そのツールは使えなくなります。",
        ],
    ),
    (
        "mcp.sign_out_title",
        [
            "Sign out of {name}?",
            "退出 {name} 的登录？",
            "{name} からサインアウトしますか？",
        ],
    ),
    (
        "mcp.sign_out_detail",
        [
            "Its saved credentials are deleted. You can sign in again later.",
            "已保存的凭据会被删除。之后可以重新登录。",
            "保存された認証情報が削除されます。後で再度サインインできます。",
        ],
    ),
    (
        "mcp.reject_title",
        [
            "Block {name}?",
            "阻止 {name}？",
            "{name} をブロックしますか？",
        ],
    ),
    (
        "mcp.reject_detail",
        [
            "This workspace's server will not start until you reset your choices.",
            "在重置选择前，此工作区的服务器不会启动。",
            "選択をリセットするまで、このワークスペースのサーバーは起動しません。",
        ],
    ),
    (
        "mcp.approve_all_title",
        [
            "Approve every waiting server?",
            "批准所有待批准的服务器？",
            "承認待ちのサーバーをすべて承認しますか？",
        ],
    ),
    (
        "mcp.approve_all_detail",
        [
            "Servers this workspace defines can run commands on this machine.",
            "此工作区定义的服务器可以在本机运行命令。",
            "このワークスペースが定義するサーバーは、このマシンでコマンドを実行できます。",
        ],
    ),
    (
        "mcp.reset_title",
        [
            "Reset workspace choices?",
            "重置工作区选择？",
            "ワークスペースの選択をリセットしますか？",
        ],
    ),
    (
        "mcp.reset_detail",
        [
            "Every workspace server asks for approval again.",
            "所有工作区服务器都会重新请求批准。",
            "すべてのワークスペースサーバーが再び承認を求めます。",
        ],
    ),
    (
        "mcp.confirm_title",
        ["Confirm {name}", "确认 {name}", "{name} を確認"],
    ),
    (
        "mcp.confirm_detail",
        [
            "This change cannot be undone.",
            "此更改无法撤销。",
            "この変更は元に戻せません。",
        ],
    ),
    (
        "mcp.empty",
        [
            "No MCP servers yet",
            "还没有 MCP 服务器",
            "MCP サーバーはまだありません",
        ],
    ),
    (
        "mcp.empty_hint",
        [
            "Add one to give the agent tools such as a browser, files or an issue tracker.",
            "添加服务器，为智能体提供浏览器、文件或问题追踪等工具。",
            "サーバーを追加すると、ブラウザー、ファイル、課題管理などのツールをエージェントに提供できます。",
        ],
    ),
    (
        "mcp.no_session",
        [
            "MCP servers and skills belong to a session. Start one to see them.",
            "MCP 服务器和技能属于会话。开始一个会话即可查看。",
            "MCP サーバーとスキルはセッションに属します。表示するにはセッションを開始してください。",
        ],
    ),
    ("mcp.tools", ["Tools", "工具", "ツール"]),
    ("mcp.resources", ["Resources", "资源", "リソース"]),
    ("mcp.prompts", ["Prompts", "提示词", "プロンプト"]),
    ("mcp.none", ["None", "无", "なし"]),
    (
        "mcp.prompt_arguments",
        ["Takes {names}", "参数：{names}", "引数: {names}"],
    ),
    (
        "mcp.protocol_version",
        [
            "Protocol {version}",
            "协议 {version}",
            "プロトコル {version}",
        ],
    ),
    (
        "skills.search",
        ["Search skills", "搜索技能", "スキルを検索"],
    ),
    ("skills.use", ["Use", "使用", "使う"]),
    (
        "skills.use_help",
        [
            "Add {name} to the prompt",
            "将 {name} 加入提示",
            "{name} をプロンプトに追加",
        ],
    ),
    ("skills.shared", ["Shared", "共享", "共有"]),
    (
        "skills.empty",
        ["No skills found", "没有找到技能", "スキルが見つかりません"],
    ),
    (
        "skills.empty_hint",
        [
            "Skills are folders with a SKILL.md file in this workspace or your profile.",
            "技能是此工作区或你的配置中包含 SKILL.md 文件的文件夹。",
            "スキルは、このワークスペースまたはプロファイル内の SKILL.md を含むフォルダーです。",
        ],
    ),
    (
        "skills.no_match",
        [
            "No skills match",
            "没有匹配的技能",
            "一致するスキルはありません",
        ],
    ),
    ("onboarding.title", ["Get started", "开始使用", "はじめに"]),
    (
        "onboarding.count",
        ["{done} of {total}", "{done}/{total}", "{done}/{total}"],
    ),
    ("onboarding.done", ["Done", "已完成", "完了"]),
    ("onboarding.todo", ["To do", "待完成", "未完了"]),
    (
        "onboarding.workspace",
        ["Choose a workspace", "选择工作区", "ワークスペースを選ぶ"],
    ),
    (
        "onboarding.workspace_detail",
        [
            "The folder the agent reads and edits.",
            "智能体读取和编辑的文件夹。",
            "エージェントが読み書きするフォルダー。",
        ],
    ),
    (
        "onboarding.provider",
        [
            "Connect a model provider",
            "连接模型服务商",
            "モデルプロバイダーを接続",
        ],
    ),
    (
        "onboarding.provider_detail",
        [
            "Add an API key or a local endpoint so the agent can answer.",
            "添加 API 密钥或本地端点，智能体才能回答。",
            "エージェントが応答できるよう、API キーまたはローカルエンドポイントを追加します。",
        ],
    ),
    (
        "onboarding.provider_ready",
        [
            "A provider is ready to use.",
            "已有可用的服务商。",
            "使用できるプロバイダーがあります。",
        ],
    ),
    (
        "onboarding.add_provider",
        ["Add provider", "添加服务商", "プロバイダーを追加"],
    ),
    (
        "onboarding.manage_providers",
        ["Manage providers", "管理服务商", "プロバイダーを管理"],
    ),
    (
        "onboarding.prompt",
        [
            "Send a first prompt",
            "发送第一条提示",
            "最初のプロンプトを送る",
        ],
    ),
    (
        "onboarding.prompt_detail",
        [
            "Start a session in the workspace and ask for something.",
            "在工作区中开始会话并提出请求。",
            "ワークスペースでセッションを開始して、依頼してみましょう。",
        ],
    ),
    (
        "onboarding.start",
        ["Start a session", "开始会话", "セッションを開始"],
    ),
    // Running turn quiet (views/transcript.rs work summaries, status line).
    (
        "transcript.work_read",
        [
            "read {count} files",
            "读取了 {count} 个文件",
            "{count} 個のファイルを読み取り",
        ],
    ),
    (
        "transcript.work_read_one",
        ["read a file", "读取了 1 个文件", "ファイルを 1 個読み取り"],
    ),
    (
        "transcript.work_search",
        [
            "searched {count} times",
            "搜索了 {count} 次",
            "{count} 回検索",
        ],
    ),
    (
        "transcript.work_search_one",
        ["searched once", "搜索了 1 次", "1 回検索"],
    ),
    (
        "transcript.work_run",
        [
            "ran {count} commands",
            "运行了 {count} 条命令",
            "{count} 個のコマンドを実行",
        ],
    ),
    (
        "transcript.work_run_one",
        ["ran a command", "运行了 1 条命令", "コマンドを 1 個実行"],
    ),
    (
        "transcript.work_other",
        [
            "used {count} tools",
            "使用了 {count} 个工具",
            "{count} 個のツールを使用",
        ],
    ),
    (
        "transcript.work_other_one",
        ["used a tool", "使用了 1 个工具", "ツールを 1 個使用"],
    ),
    ("transcript.work_separator", [", ", "，", "、"]),
    (
        "status.reconnecting",
        ["Reconnecting…", "正在重新连接…", "再接続中…"],
    ),
    // App-scoped flows: the Sign-in sheet, Settings › Account, the update row and app notices
    // (views/account.rs, views/update.rs, interactions.rs).
    ("account.title", ["Account", "账户", "アカウント"]),
    ("account.sign_in", ["Sign in", "登录", "サインイン"]),
    (
        "account.sign_in_title",
        ["Sign in to Reirin", "登录 Reirin", "Reirin にサインイン"],
    ),
    (
        "account.register_title",
        [
            "Create a Reirin account",
            "创建 Reirin 账户",
            "Reirin アカウントを作成",
        ],
    ),
    (
        "account.sign_in_body",
        [
            "Your account connects this machine to your other machines and the gateway.",
            "账户会把这台机器与你的其他机器和网关连接起来。",
            "アカウントで、このマシンをほかのマシンやゲートウェイとつなぎます。",
        ],
    ),
    ("account.account", ["Account", "账户", "アカウント"]),
    ("account.password", ["Password", "密码", "パスワード"]),
    ("account.device", ["Device name", "设备名称", "デバイス名"]),
    ("account.invite", ["Invite code", "邀请码", "招待コード"]),
    (
        "account.create",
        ["Create account", "创建账户", "アカウントを作成"],
    ),
    (
        "account.signing_in",
        ["Signing in…", "正在登录…", "サインインしています…"],
    ),
    (
        "account.creating",
        [
            "Creating account…",
            "正在创建账户…",
            "アカウントを作成しています…",
        ],
    ),
    ("account.sign_out", ["Sign out", "退出登录", "サインアウト"]),
    (
        "account.signed_out",
        ["Not signed in", "未登录", "サインインしていません"],
    ),
    (
        "account.signed_out_body",
        [
            "Sign in to reach your other machines.",
            "登录后即可访问你的其他机器。",
            "サインインすると、ほかのマシンにアクセスできます。",
        ],
    ),
    (
        "account.managed",
        [
            "Managed by the environment",
            "由环境变量管理",
            "環境変数で管理されています",
        ],
    ),
    (
        "account.invalid_credentials",
        [
            "That account and password don’t match.",
            "账户或密码不正确。",
            "アカウントまたはパスワードが正しくありません。",
        ],
    ),
    (
        "account.invite_invalid",
        [
            "That invite code isn’t valid.",
            "邀请码无效。",
            "招待コードが無効です。",
        ],
    ),
    (
        "account.gateway_unreachable",
        [
            "Can’t reach the gateway. Check your connection and try again.",
            "无法连接网关。请检查网络后重试。",
            "ゲートウェイに接続できません。接続を確認してもう一度お試しください。",
        ],
    ),
    (
        "account.gateway_not_configured",
        [
            "No gateway is set up for this machine.",
            "这台机器尚未配置网关。",
            "このマシンにはゲートウェイが設定されていません。",
        ],
    ),
    (
        "account.remote_forbidden",
        [
            "Sign in on that machine.",
            "请在那台机器上登录。",
            "そのマシンでサインインしてください。",
        ],
    ),
    (
        "palette.sign_in_hint",
        [
            "Connect this machine to your account",
            "将这台机器连接到你的账户",
            "このマシンをアカウントにつなぐ",
        ],
    ),
    (
        "update.available",
        ["Update available", "有可用更新", "アップデートあり"],
    ),
    (
        "update.installing",
        ["Updating…", "正在更新…", "アップデート中…"],
    ),
    (
        "update.installed",
        [
            "Update installed",
            "更新已安装",
            "アップデートをインストールしました",
        ],
    ),
    (
        "update.failed",
        ["Update failed", "更新失败", "アップデートに失敗しました"],
    ),
    (
        "update.version",
        [
            "Version {version}",
            "版本 {version}",
            "バージョン {version}",
        ],
    ),
    (
        "update.install",
        ["Update now", "立即更新", "今すぐアップデート"],
    ),
    ("update.later", ["Later", "稍后", "あとで"]),
    (
        "update.skip",
        [
            "Skip this version",
            "跳过此版本",
            "このバージョンをスキップ",
        ],
    ),
    (
        "app_notice.workspace_restored",
        [
            "Workspace restored",
            "工作区已恢复",
            "ワークスペースを復元しました",
        ],
    ),
    (
        "app_notice.workspace_restore_failed",
        [
            "Workspace not restored",
            "工作区未恢复",
            "ワークスペースを復元できませんでした",
        ],
    ),
    (
        "app_notice.error",
        ["Something went wrong", "出现问题", "問題が発生しました"],
    ),
    (
        "app_notice.warning",
        ["Check this", "请注意", "確認してください"],
    ),
    ("app_notice.done", ["Done", "完成", "完了"]),
    ("interaction.mcp_server", ["Server", "服务器", "サーバー"]),
    // Visuals (views/visual.rs).
    ("inspector.visual", ["Visuals", "可视化", "ビジュアル"]),
    ("visual.pin", ["Pin", "固定", "固定"]),
    ("visual.unpin", ["Unpin", "取消固定", "固定を解除"]),
    ("visual.pinned", ["Pinned", "已固定", "固定中"]),
    ("visual.fullscreen", ["Full screen", "全屏", "全画面"]),
    ("visual.zoom_in", ["Zoom in", "放大", "拡大"]),
    ("visual.zoom_out", ["Zoom out", "缩小", "縮小"]),
    ("visual.zoom", ["Zoom", "缩放", "ズーム"]),
    (
        "visual.zoom_reset",
        ["Reset zoom", "重置缩放", "ズームをリセット"],
    ),
    (
        "visual.unavailable",
        ["Visual unavailable", "无法显示内容", "表示できません"],
    ),
    (
        "visual.no_scene",
        [
            "Nothing to show yet",
            "暂无内容",
            "まだ表示するものがありません",
        ],
    ),
    (
        "visual.unsupported_node",
        [
            "Unsupported element: {type}",
            "不支持的元素：{type}",
            "未対応の要素: {type}",
        ],
    ),
    (
        "visual.waiting",
        ["Waiting for you", "等待您处理", "あなたの対応待ち"],
    ),
    (
        "visual.empty_inspector",
        [
            "No visuals in this session yet",
            "此会话还没有可视化",
            "このセッションにはまだビジュアルがありません",
        ],
    ),
    ("visual.tabs", ["Views", "视图", "ビュー"]),
    ("visual.filter", ["Filter rows", "筛选行", "行を絞り込む"]),
    (
        "visual.sort",
        [
            "Sort by {column}",
            "按 {column} 排序",
            "{column} で並べ替え",
        ],
    ),
    ("visual.no_rows", ["No rows", "没有行", "行がありません"]),
    (
        "visual.rows",
        [
            "{from}–{to} / {total}",
            "{from}–{to} / {total}",
            "{from}–{to} / {total}",
        ],
    ),
    ("visual.all_levels", ["All", "全部", "すべて"]),
    (
        "visual.show_fields",
        ["Show fields", "显示字段", "フィールドを表示"],
    ),
    (
        "visual.toggle",
        ["Expand or collapse", "展开或折叠", "展開または折りたたみ"],
    ),
    ("visual.graph", ["Graph", "关系图", "グラフ"]),
    ("visual.chart", ["Chart", "图表", "チャート"]),
    ("visual.canvas", ["Canvas", "画布", "キャンバス"]),
    (
        "visual.neighbours",
        [
            "{up} upstream, {down} downstream",
            "上游 {up} 个，下游 {down} 个",
            "上流 {up} 件、下流 {down} 件",
        ],
    ),
    ("visual.apply", ["Apply", "应用", "適用"]),
    (
        "visual.step_previous",
        ["Previous step", "上一步", "前のステップ"],
    ),
    ("visual.step_next", ["Next step", "下一步", "次のステップ"]),
    ("visual.reset", ["Reset", "重置", "リセット"]),
    ("visual.play", ["Play", "播放", "再生"]),
    ("visual.pause", ["Pause", "暂停", "一時停止"]),
    (
        "visual.step",
        ["{step}/{total}", "{step}/{total}", "{step}/{total}"],
    ),
    (
        "visual.step_open",
        ["Step {step}", "第 {step} 步", "ステップ {step}"],
    ),
];

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeSet;
    use std::path::Path;

    fn placeholders(s: &str) -> BTreeSet<&str> {
        let mut out = BTreeSet::new();
        let mut rest = s;
        while let Some(open) = rest.find('{') {
            let after = &rest[open + 1..];
            let Some(close) = after.find('}') else { break };
            out.insert(&after[..close]);
            rest = &after[close + 1..];
        }
        out
    }

    #[test]
    fn every_key_is_unique_and_complete_in_all_locales() {
        assert_eq!(INDEX.len(), CATALOG.len(), "duplicate catalog key");
        for (key, row) in CATALOG {
            let (area, item) = key.split_once('.').expect("keys are area.item");
            assert!(!area.is_empty() && !item.is_empty(), "{key}");
            for text in row {
                assert!(!text.trim().is_empty(), "{key} has an empty translation");
            }
            let en = placeholders(row[0]);
            assert_eq!(placeholders(row[1]), en, "{key} zh placeholders differ");
            assert_eq!(placeholders(row[2]), en, "{key} ja placeholders differ");
        }
    }

    #[test]
    fn looks_up_each_locale_and_falls_back_to_the_key() {
        assert_eq!(tr("en", "app.quit"), "Quit Reirin");
        assert_eq!(tr("zh", "app.quit"), "退出 Reirin");
        assert_eq!(tr("ja", "app.quit"), "Reirin を終了");
        assert_eq!(tr("fr", "app.quit"), "Quit Reirin");
        let missing = String::from("nowhere") + ".key";
        assert_eq!(tr("en", &missing), "nowhere.key");
    }

    #[test]
    fn fills_named_placeholders() {
        assert_eq!(
            trf("en", "sidebar.attention", &[("count", "3")]),
            "3 waiting for you"
        );
        assert_eq!(
            trf("ja", "remote.forget_title", &[("name", "studio")]),
            "studio をアカウントから削除しますか？"
        );
        assert_eq!(fill("{a} and {b}", &[("a", "x")]), "x and {b}");
        assert_eq!(fill("open { brace", &[]), "open { brace");
    }

    #[test]
    fn maps_locale_tags_to_chrome_languages() {
        assert_eq!(Locale::from_tag("zh-Hans"), Some(Locale::Zh));
        assert_eq!(Locale::from_tag("ja_JP.UTF-8"), Some(Locale::Ja));
        assert_eq!(Locale::from_tag("de"), None);
        assert_eq!(Locale::Zh.text_language(), "zh-Hans");
        assert_eq!(Locale::Ja.tag(), "ja");
    }

    /// String literals inside a `tr(...)` or `trf(...)` call that look like catalog keys.
    fn keys_in(source: &str) -> Vec<String> {
        let bytes = source.as_bytes();
        let mut keys = Vec::new();
        let mut i = 0;
        while i < bytes.len() {
            let call = ["trf(", "tr("]
                .iter()
                .find(|name| bytes[i..].starts_with(name.as_bytes()));
            let starts_word =
                i == 0 || !(bytes[i - 1].is_ascii_alphanumeric() || bytes[i - 1] == b'_');
            let Some(name) = call.filter(|_| starts_word) else {
                i += 1;
                continue;
            };
            let mut j = i + name.len();
            let mut depth = 1;
            while j < bytes.len() && depth > 0 {
                match bytes[j] {
                    b'(' => depth += 1,
                    b')' => depth -= 1,
                    b'"' => {
                        let start = j + 1;
                        j = start;
                        while j < bytes.len() && bytes[j] != b'"' {
                            j += if bytes[j] == b'\\' { 2 } else { 1 };
                        }
                        let literal =
                            std::str::from_utf8(&bytes[start..j.min(bytes.len())]).unwrap_or("");
                        let shaped = literal.split_once('.').is_some_and(|(area, item)| {
                            !area.is_empty()
                                && !item.is_empty()
                                && literal.bytes().all(|b| {
                                    b.is_ascii_lowercase()
                                        || b.is_ascii_digit()
                                        || b == b'_'
                                        || b == b'.'
                                })
                        });
                        if shaped {
                            keys.push(literal.to_owned());
                        }
                    }
                    _ => {}
                }
                j += 1;
            }
            i = j;
        }
        keys
    }

    /// Every Rust source under `dir` except this catalog, whose tests name keys on purpose.
    fn sources(dir: &Path, out: &mut Vec<(String, String)>) {
        for entry in std::fs::read_dir(dir).expect("read src") {
            let path = entry.expect("dir entry").path();
            if path.is_dir() {
                sources(&path, out);
            } else if path.extension().is_some_and(|ext| ext == "rs")
                && path.file_name().is_none_or(|name| name != "i18n.rs")
            {
                out.push((
                    path.display().to_string(),
                    std::fs::read_to_string(&path).expect("read source"),
                ));
            }
        }
    }

    /// Every `"area.item"` literal in `source` (lowercase, digits, `_` and `.`), wherever it
    /// stands: inside a call, in a key table, or passed to a helper.
    fn key_literals(source: &str) -> Vec<&str> {
        let mut out = Vec::new();
        for (at, _) in source.match_indices('"') {
            let rest = &source[at + 1..];
            let len = rest
                .bytes()
                .take_while(|b| {
                    b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'_' || *b == b'.'
                })
                .count();
            let literal = &rest[..len];
            let shaped = literal
                .split_once('.')
                .is_some_and(|(area, item)| !area.is_empty() && !item.is_empty());
            if shaped && rest[len..].starts_with('"') {
                out.push(literal);
            }
        }
        out
    }

    #[test]
    fn every_key_used_in_the_crate_is_cataloged() {
        let mut files = Vec::new();
        sources(
            &Path::new(env!("CARGO_MANIFEST_DIR")).join("src"),
            &mut files,
        );
        assert!(
            files.iter().any(|(path, _)| Path::new(path)
                .parent()
                .is_some_and(|dir| dir.ends_with("views"))),
            "the audit must reach src/views"
        );
        let areas: BTreeSet<&str> = CATALOG
            .iter()
            .filter_map(|(key, _)| key.split_once('.').map(|(area, _)| area))
            .collect();
        let mut missing = BTreeSet::new();
        for (path, source) in &files {
            let in_calls = keys_in(source);
            let in_tables = key_literals(source)
                .into_iter()
                .filter(|key| {
                    key.split_once('.')
                        .is_some_and(|(area, _)| areas.contains(area))
                })
                .map(str::to_owned);
            for key in in_calls.into_iter().chain(in_tables) {
                if !INDEX.contains_key(key.as_str()) {
                    missing.insert(format!("{path}: {key}"));
                }
            }
        }
        assert!(
            missing.is_empty(),
            "uncataloged chrome keys:\n{}",
            missing.into_iter().collect::<Vec<_>>().join("\n")
        );
    }

    #[test]
    fn finds_keys_in_calls_and_tables() {
        let source = "s.tr(\"app.quit\"); i18n::trf(&l, \"remote.forget_title\", &[(\"name\", n)]); f(\"x.y\"); attr(\"a.b\");";
        assert_eq!(keys_in(source), vec!["app.quit", "remote.forget_title"]);
        let table = "[(\"tool_calls\", \"crew.tool_calls\"), (\"a b\", \"c\")]; page(s, \"common.previous\", \"crew:prev\")";
        assert_eq!(
            key_literals(table),
            vec!["crew.tool_calls", "common.previous"]
        );
    }
}
