const catalog = @import("../catalog.zig");
const Translation = catalog.Translation;

/// Approval panel, file review, and command review chrome. Request labels,
/// risk annotations, and auto-permission explanations come from shared
/// permission contracts and stay untranslated.
pub const Messages = catalog.Catalog(.{
    .title = Translation{ .en = "Permission needed", .zh = "需要权限", .ja = "許可が必要です" },
    .title_subagent = Translation{ .en = "{s} needs permission", .zh = "{s} 需要权限", .ja = "{s} が許可を求めています" },
    .request_owner = Translation{ .en = "Turn {d} / Request {d}", .zh = "轮次 {d} / 请求 {d}", .ja = "ターン {d} / リクエスト {d}" },
    .question_cancelled = Translation{ .en = " Cancelled", .zh = " 已取消", .ja = " キャンセルしました" },
    .question_other = Translation{ .en = "Other", .zh = "其他", .ja = "その他" },
    .question_submit_value = Translation{ .en = "Submit value", .zh = "提交值", .ja = "値を送信" },

    .kind_permission_rule = Translation{ .en = "Permission rule", .zh = "权限规则", .ja = "権限ルール" },
    .kind_mcp_tool = Translation{ .en = "MCP tool", .zh = "MCP 工具", .ja = "MCP ツール" },
    .kind_desktop = Translation{ .en = "Desktop", .zh = "桌面", .ja = "デスクトップ" },
    .kind_command = Translation{ .en = "Command", .zh = "命令", .ja = "コマンド" },
    .kind_write_file = Translation{ .en = "Write file", .zh = "写入文件", .ja = "ファイル書き込み" },
    .kind_edit_file = Translation{ .en = "Edit file", .zh = "编辑文件", .ja = "ファイル編集" },
    .kind_subagent = Translation{ .en = "Subagent", .zh = "子智能体", .ja = "サブエージェント" },
    .kind_skill = Translation{ .en = "Skill", .zh = "技能", .ja = "スキル" },
    .kind_tool = Translation{ .en = "Tool", .zh = "工具", .ja = "ツール" },

    .question_remember_allow = Translation{ .en = "Remember allow for this saved session?", .zh = "在此已保存会话中记住“允许”？", .ja = "この保存済みセッションで「許可」を記憶しますか？" },
    .question_remember_deny = Translation{ .en = "Remember deny for this saved session?", .zh = "在此已保存会话中记住“拒绝”？", .ja = "この保存済みセッションで「拒否」を記憶しますか？" },
    .question_revoke_rule = Translation{ .en = "Revoke this saved-session permission rule?", .zh = "撤销此已保存会话的权限规则？", .ja = "この保存済みセッションの権限ルールを取り消しますか？" },
    .question_mcp_tool = Translation{ .en = "Allow this MCP tool call?", .zh = "允许此 MCP 工具调用？", .ja = "この MCP ツール呼び出しを許可しますか？" },
    .question_desktop_observe = Translation{ .en = "Allow reirin to observe this desktop app?", .zh = "允许 reirin 查看此桌面应用？", .ja = "reirin がこのデスクトップアプリを観察することを許可しますか？" },
    .question_desktop_input = Translation{ .en = "Allow reirin to control this desktop app?", .zh = "允许 reirin 操作此桌面应用？", .ja = "reirin がこのデスクトップアプリを操作することを許可しますか？" },
    .question_command = Translation{ .en = "Would you like to run the following command?", .zh = "要运行以下命令吗？", .ja = "次のコマンドを実行しますか？" },
    .question_write_file = Translation{ .en = "Would you like to create or update this file?", .zh = "要创建或更新此文件吗？", .ja = "このファイルを作成または更新しますか？" },
    .question_edit_file = Translation{ .en = "Would you like to edit this file?", .zh = "要编辑此文件吗？", .ja = "このファイルを編集しますか？" },
    .question_subagent = Translation{ .en = "Would you like to start this subagent task?", .zh = "要启动此子智能体任务吗？", .ja = "このサブエージェントタスクを開始しますか？" },
    .question_skill = Translation{ .en = "Would you like to run this skill?", .zh = "要运行此技能吗？", .ja = "このスキルを実行しますか？" },
    .question_generic = Translation{ .en = "Would you like to allow this action?", .zh = "要允许此操作吗？", .ja = "この操作を許可しますか？" },

    // The reason label leads the first reason row; its body wraps beneath it.
    .reason_label = Translation{ .en = "Reason: ", .zh = "原因：", .ja = "理由：" },
    .reason_mcp_tool = Translation{
        .en = "This MCP tool needs approval before reirin can send the request.",
        .zh = "此 MCP 工具需获批准，reirin 才能发送请求。",
        .ja = "reirin がリクエストを送信するには、この MCP ツールの承認が必要です。",
    },
    .reason_desktop_observe = Translation{
        .en = "This action reads the screen, windows, or cursor of a desktop app.",
        .zh = "此操作会读取桌面应用的屏幕、窗口或光标。",
        .ja = "この操作はデスクトップアプリの画面、ウィンドウ、またはカーソルを読み取ります。",
    },
    .reason_desktop_input = Translation{
        .en = "This action sends clicks, keystrokes, or other input to a desktop app.",
        .zh = "此操作会向桌面应用发送点击、按键或其他输入。",
        .ja = "この操作はデスクトップアプリにクリック、キー入力などの入力を送ります。",
    },
    .reason_network = Translation{
        .en = "This command may make a network request to {s}.",
        .zh = "此命令可能会向 {s} 发起网络请求。",
        .ja = "このコマンドは {s} へネットワークリクエストを送る可能性があります。",
    },
    .reason_file_change = Translation{
        .en = "This action changes files in your workspace.",
        .zh = "此操作会更改工作区中的文件。",
        .ja = "この操作はワークスペース内のファイルを変更します。",
    },
    .reason_generic = Translation{
        .en = "This action needs approval before reirin can continue.",
        .zh = "此操作需获批准，reirin 才能继续。",
        .ja = "reirin が続行するには、この操作の承認が必要です。",
    },
    .tool_arguments = Translation{ .en = "Arguments for this request: ", .zh = "本次请求的参数：", .ja = "このリクエストの引数：" },

    .choice_once = Translation{ .en = "1. Yes", .zh = "1. 是", .ja = "1. はい" },
    .choice_deny = Translation{ .en = "3. No", .zh = "3. 否", .ja = "3. いいえ" },
    .choice_confirm = Translation{ .en = "1. Confirm", .zh = "1. 确认", .ja = "1. 確定" },
    .choice_cancel = Translation{ .en = "2. Cancel", .zh = "2. 取消", .ja = "2. キャンセル" },
    .choice_always_mcp_tool = Translation{ .en = "2. Yes, and don't ask again for this MCP tool", .zh = "2. 是，此 MCP 工具不再询问", .ja = "2. はい、この MCP ツールは今後確認しない" },
    // `{s}` receives the exact session-grant permission, then its target.
    .choice_always_desktop = Translation{ .en = "2. Yes, and don't ask again for {s} on {s}", .zh = "2. 是，{s} 在 {s} 上不再询问", .ja = "2. はい、{s} は {s} で今後確認しない" },
    .choice_always_desktop_fallback = Translation{ .en = "2. Yes, and don't ask again for this desktop app", .zh = "2. 是，此桌面应用不再询问", .ja = "2. はい、このデスクトップアプリは今後確認しない" },
    .choice_always_command = Translation{ .en = "2. Yes, and don't ask again for this exact command", .zh = "2. 是，完全相同的命令不再询问", .ja = "2. はい、まったく同じコマンドは今後確認しない" },
    .choice_always_request = Translation{ .en = "2. Yes, and don't ask again for this request", .zh = "2. 是，此请求不再询问", .ja = "2. はい、このリクエストは今後確認しない" },
    // Choice prefixes plus placeholders spell the amendment labels; the
    // numbering stays ASCII so the "N. " prefix can be stripped bytewise.
    .choice_once_prefix = Translation{ .en = "1. Yes, ", .zh = "1. 是，", .ja = "1. はい、" },
    .choice_deny_prefix = Translation{ .en = "3. No, ", .zh = "3. 否，", .ja = "3. いいえ、" },
    .amend_once_placeholder = Translation{ .en = "and tell reirin what to do next", .zh = "并告诉 reirin 接下来做什么", .ja = "次にすることを reirin に伝える" },
    .amend_deny_placeholder = Translation{ .en = "and tell reirin what to do differently", .zh = "并告诉 reirin 换种做法", .ja = "別のやり方を reirin に伝える" },
    .amend_once_label = Translation{ .en = "1. Yes, and tell reirin what to do next", .zh = "1. 是，并告诉 reirin 接下来做什么", .ja = "1. はい、次にすることを reirin に伝える" },
    .amend_deny_label = Translation{ .en = "3. No, and tell reirin what to do differently", .zh = "3. 否，并告诉 reirin 换种做法", .ja = "3. いいえ、別のやり方を reirin に伝える" },

    .file_action_check = Translation{ .en = "Check", .zh = "检查", .ja = "確認" },
    .file_action_write = Translation{ .en = "Write", .zh = "写入", .ja = "書き込み" },
    .file_action_edit = Translation{ .en = "Edit", .zh = "编辑", .ja = "編集" },
    .file_question_reveal = Translation{ .en = "Reveal that this file already matches?", .zh = "告知此文件已经一致？", .ja = "このファイルが既に一致していることを伝えますか？" },
    .file_question_apply = Translation{ .en = "Apply this change?", .zh = "应用此更改？", .ja = "この変更を適用しますか？" },
    .file_choice_yes = Translation{ .en = "Yes", .zh = "是", .ja = "はい" },
    .file_choice_no = Translation{ .en = "No", .zh = "否", .ja = "いいえ" },
    // `{s}` receives one of the scope phrases below.
    .file_choice_always = Translation{ .en = "Yes, and don't ask again for {s}", .zh = "是，{s}不再询问", .ja = "はい、{s}は今後確認しない" },
    .file_scope_workspace = Translation{ .en = "workspace files", .zh = "工作区文件", .ja = "ワークスペースのファイル" },
    .file_scope_external = Translation{ .en = "files under {s}", .zh = "{s} 下的文件", .ja = "{s} 以下のファイル" },
    .file_hidden_preview_one = Translation{ .en = "⋯ {d} preview row hidden  resize to review", .zh = "⋯ 已隐藏 {d} 行预览  调整窗口大小以查看", .ja = "⋯ プレビュー {d} 行を非表示  サイズを変更して確認" },
    .file_hidden_preview_many = Translation{ .en = "⋯ {d} preview rows hidden  resize to review", .zh = "⋯ 已隐藏 {d} 行预览  调整窗口大小以查看", .ja = "⋯ プレビュー {d} 行を非表示  サイズを変更して確認" },
    .file_hidden_preview_fallback = Translation{ .en = "⋯ preview rows hidden  resize to review", .zh = "⋯ 已隐藏预览行  调整窗口大小以查看", .ja = "⋯ プレビュー行を非表示  サイズを変更して確認" },
    .file_resize_to_review = Translation{ .en = "  resize to review", .zh = "  调整窗口大小以查看", .ja = "  サイズを変更して確認" },
    .file_review_loading = Translation{ .en = "Loading full review…", .zh = "正在加载完整审阅…", .ja = "完全なレビューを読み込み中…" },
    .file_review_loading_hint = Translation{ .en = "  waiting for full review", .zh = "  等待完整审阅", .ja = "  完全なレビューを待機中" },

    // Hint ladders, widest first. Every rung keeps the enter/esc controls.
    .hint_options = Translation{
        .en = "1–3 choose now  ↑↓ or tab options  enter confirm  esc cancel",
        .zh = "1–3 立即选择  ↑↓ 或 tab 切换选项  enter 确认  esc 取消",
        .ja = "1–3 すぐ選択  ↑↓ か tab 選択肢  enter 確定  esc キャンセル",
    },
    .hint_amend = Translation{
        .en = "1–3 choose now  ↑↓ options  tab amend  enter confirm  esc cancel",
        .zh = "1–3 立即选择  ↑↓ 选项  tab 补充说明  enter 确认  esc 取消",
        .ja = "1–3 すぐ選択  ↑↓ 選択肢  tab 指示を追加  enter 確定  esc キャンセル",
    },
    .hint_compact = Translation{
        .en = "1–3 choose now  enter confirm  esc cancel",
        .zh = "1–3 立即选择  enter 确认  esc 取消",
        .ja = "1–3 すぐ選択  enter 確定  esc キャンセル",
    },
    .hint_minimal = Translation{ .en = "enter confirm  esc cancel", .zh = "enter 确认  esc 取消", .ja = "enter 確定  esc キャンセル" },
    // A scrollable review names its scroll keys on every rung; the wheel also
    // scrolls but is never the only way offered.
    .hint_scroll_options = Translation{
        .en = "1–3 choose now  ↑↓ or tab options  pgup/pgdn scroll  enter confirm  esc cancel",
        .zh = "1–3 立即选择  ↑↓ 或 tab 切换选项  pgup/pgdn 滚动  enter 确认  esc 取消",
        .ja = "1–3 すぐ選択  ↑↓ か tab 選択肢  pgup/pgdn スクロール  enter 確定  esc キャンセル",
    },
    .hint_scroll_amend = Translation{
        .en = "1–3 choose now  ↑↓ options  tab amend  pgup/pgdn scroll  enter confirm  esc cancel",
        .zh = "1–3 立即选择  ↑↓ 选项  tab 补充说明  pgup/pgdn 滚动  enter 确认  esc 取消",
        .ja = "1–3 すぐ選択  ↑↓ 選択肢  tab 指示を追加  pgup/pgdn スクロール  enter 確定  esc キャンセル",
    },
    .hint_scroll_navigation = Translation{
        .en = "1–3 choose now  ↑↓ options  pgup/pgdn scroll  enter confirm  esc cancel",
        .zh = "1–3 立即选择  ↑↓ 选项  pgup/pgdn 滚动  enter 确认  esc 取消",
        .ja = "1–3 すぐ選択  ↑↓ 選択肢  pgup/pgdn スクロール  enter 確定  esc キャンセル",
    },
    .hint_scroll_compact = Translation{
        .en = "1–3 choose  pgup/pgdn scroll  enter confirm  esc cancel",
        .zh = "1–3 选择  pgup/pgdn 滚动  enter 确认  esc 取消",
        .ja = "1–3 選択  pgup/pgdn スクロール  enter 確定  esc キャンセル",
    },
    .hint_scroll_short = Translation{
        .en = "pgup/pgdn scroll  enter confirm  esc",
        .zh = "pgup/pgdn 滚动  enter 确认  esc",
        .ja = "pgup/pgdn スクロール  enter 確定  esc",
    },
    .hint_scroll_minimal = Translation{ .en = "pgup/pgdn  enter  esc", .zh = "pgup/pgdn  enter  esc", .ja = "pgup/pgdn  enter  esc" },
    .hint_confirmation = Translation{
        .en = "1–2 choose  enter confirm  esc cancel",
        .zh = "1–2 选择  enter 确认  esc 取消",
        .ja = "1–2 選択  enter 確定  esc キャンセル",
    },
});

pub const Msg = Messages.Msg;
pub const text = Messages.text;
pub const format = Messages.format;
