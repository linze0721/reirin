const std = @import("std");
const catalog = @import("../catalog.zig");
const Locale = @import("../i18n.zig").Locale;
const Translation = catalog.Translation;
/// Status line, resume handoff, visual views, and the footer progress panel.
/// Key names, slash commands, and enum tags stay verbatim.
pub const Messages = blk: {
    @setEvalBranchQuota(100_000);
    break :blk catalog.Catalog(.{
        // Status line and session chrome (src/ui/render.zig).
        .ask_activity = Translation{ .en = "⏺ Asking", .zh = "⏺ 询问中", .ja = "⏺ 質問中" },
        .permission_ask = Translation{ .en = "ask", .zh = "询问", .ja = "確認" },
        .permission_auto = Translation{ .en = "auto", .zh = "自动", .ja = "自動" },
        .permission_full_access = Translation{ .en = "full access", .zh = "完全访问", .ja = "フルアクセス" },
        // Same verb and command as the transcript's no-provider notice.
        .connect_provider = Translation{ .en = "/provider to connect", .zh = "/provider 连接", .ja = "/provider で接続" },
        .resume_handoff = Translation{ .en = "Continue session with:", .zh = "继续会话：", .ja = "セッションを再開:" },
        // Human-only forecast and cache-rate status segments; never model input.
        .statusline_eta_step = Translation{ .en = "step", .zh = "本步", .ja = "ステップ" },
        .statusline_eta_all = Translation{ .en = "all", .zh = "全部", .ja = "全体" },
        .statusline_eta_estimating = Translation{ .en = "estimating…", .zh = "预估中…", .ja = "予測中…" },
        .statusline_cache = Translation{ .en = "cache", .zh = "缓存", .ja = "キャッシュ" },

        // Progress panel (src/ui/footer/progress_panel_presentation.zig).
        .progress_planning = Translation{ .en = "Planning…", .zh = "规划中…", .ja = "計画中…" },
        .progress_turn = Translation{ .en = "Turn", .zh = "本轮", .ja = "ターン" },
        .progress_more = Translation{ .en = "… +{d} more", .zh = "… 另有 {d} 项", .ja = "… ほか {d} 件" },
        .progress_expand_hint = Translation{ .en = "ctrl+g expand", .zh = "ctrl+g 展开", .ja = "ctrl+g 展開" },
        .progress_focus_hint = Translation{
            .en = "↑↓ scroll  enter expand  esc back",
            .zh = "↑↓ 滚动  enter 展开  esc 返回",
            .ja = "↑↓ スクロール  enter 展開  esc 戻る",
        },
        .progress_rows = Translation{ .en = "rows {d}-{d} of {d}", .zh = "第 {d}-{d} 行，共 {d} 行", .ja = "{d}-{d} 行目 / 全 {d} 行" },
        .progress_folded_one = Translation{ .en = "… {d} agent", .zh = "… {d} 个智能体", .ja = "… エージェント {d}" },
        .progress_folded_other = Translation{ .en = "… {d} agents", .zh = "… {d} 个智能体", .ja = "… エージェント {d}" },
        .progress_blocked_by = Translation{ .en = "blocked by: ", .zh = "被阻塞于：", .ja = "ブロック元: " },

        // Live status band (src/ui/footer/status_band_presentation.zig).
        .band_steps = Translation{ .en = "{d} step{s}", .zh = "{d} 步{s}", .ja = "{d} ステップ{s}" },
        // Visual inline card (src/ui/visual/inline_card.zig).
        .visual_card_open_hint = Translation{ .en = "Ctrl+T view", .zh = "Ctrl+T 查看", .ja = "Ctrl+T で表示" },
        .visual_card_closed = Translation{ .en = "closed", .zh = "已关闭", .ja = "閉じています" },
        .visual_card_large_view = Translation{ .en = "Large view", .zh = "大型视图", .ja = "大きなビュー" },
        .visual_card_empty = Translation{ .en = "Empty", .zh = "空", .ja = "空" },
        .visual_card_more = Translation{ .en = "+{d} more", .zh = "另有 {d} 行", .ja = "ほか {d} 行" },
        .visual_card_waiting_for_input = Translation{ .en = "waiting for input", .zh = "等待输入", .ja = "入力待ち" },
        .visual_card_streaming = Translation{ .en = "streaming", .zh = "流式生成中", .ja = "ストリーミング中" },

        // Visual full-screen viewer (src/ui/visual/viewer.zig).
        .visual_invalid_data = Translation{ .en = "Invalid view data", .zh = "视图数据无效", .ja = "ビューデータが無効です" },
        .visual_mode_image = Translation{ .en = "Image", .zh = "图像", .ja = "画像" },
        .visual_mode_text = Translation{ .en = "Text", .zh = "文本", .ja = "テキスト" },
        .visual_nothing_to_filter = Translation{ .en = "Nothing to filter", .zh = "没有可筛选的内容", .ja = "絞り込める項目がありません" },
        .visual_graphics_unavailable = Translation{ .en = "Graphics mode unavailable", .zh = "图形模式不可用", .ja = "グラフィックモードを利用できません" },
        .visual_read_only = Translation{ .en = "Read-only view", .zh = "只读视图", .ja = "読み取り専用ビュー" },
        .visual_no_submit_action = Translation{ .en = "No submit action", .zh = "没有可提交的操作", .ja = "送信アクションがありません" },
        .visual_confirm_submit = Translation{ .en = "Submit \"{s}\"? (Enter/s)", .zh = "确认提交“{s}”？（Enter/s）", .ja = "「{s}」を送信しますか？（Enter/s）" },
        .visual_unavailable_action = Translation{ .en = "Unavailable action", .zh = "操作不可用", .ja = "利用できないアクションです" },
        .visual_window_too_small = Translation{ .en = "Window too small", .zh = "窗口太小", .ja = "ウィンドウが小さすぎます" },
        .visual_filter_editing = Translation{ .en = "Filter: {s}_", .zh = "筛选：{s}_", .ja = "絞り込み: {s}_" },
        .visual_filter = Translation{ .en = "Filter: {s}", .zh = "筛选：{s}", .ja = "絞り込み: {s}" },
        .visual_editing = Translation{ .en = "Editing {s}", .zh = "正在编辑 {s}", .ja = "{s} を編集中" },
        .visual_enter_submits = Translation{ .en = "Enter submits ", .zh = "Enter 提交 ", .ja = "Enter で送信 " },
        .visual_hint_close = Translation{ .en = "esc/q close", .zh = "esc/q 关闭", .ja = "esc/q 閉じる" },
        .visual_hint_focus = Translation{ .en = "tab focus", .zh = "tab 焦点", .ja = "tab フォーカス" },
        .visual_hint_activate = Translation{ .en = "enter activate", .zh = "enter 激活", .ja = "enter 実行" },
        .visual_hint_move = Translation{ .en = "↑↓ move", .zh = "↑↓ 移动", .ja = "↑↓ 移動" },
        .visual_hint_adjust = Translation{ .en = "h/l adjust", .zh = "h/l 调整", .ja = "h/l 調整" },
        .visual_hint_filter = Translation{ .en = "/ filter", .zh = "/ 筛选", .ja = "/ 絞り込み" },
        .visual_hint_submit = Translation{ .en = "s submit", .zh = "s 提交", .ja = "s 送信" },
        .visual_hint_text = Translation{ .en = "g text", .zh = "g 文本", .ja = "g テキスト" },
        .visual_hint_image = Translation{ .en = "g image", .zh = "g 图像", .ja = "g 画像" },
        .visual_focus_tabs = Translation{ .en = "tabs", .zh = "标签页", .ja = "タブ" },
        .visual_focus_section = Translation{ .en = "section", .zh = "区块", .ja = "セクション" },
        .visual_focus_table = Translation{ .en = "table", .zh = "表格", .ja = "テーブル" },
        .visual_focus_log = Translation{ .en = "log", .zh = "日志", .ja = "ログ" },
        .visual_focus_tree = Translation{ .en = "tree", .zh = "树形列表", .ja = "ツリー" },
        .visual_focus_node = Translation{ .en = "node", .zh = "节点", .ja = "ノード" },
        .visual_focus_target = Translation{ .en = "target", .zh = "目标", .ja = "対象" },
        .visual_focus_control = Translation{ .en = "control", .zh = "控件", .ja = "コントロール" },
        .visual_submit_default = Translation{ .en = "Submit", .zh = "提交", .ja = "送信" },

        // TSP bridge labels (src/ui/tsp/app_bridge.zig).
        .tsp_compacting_context = Translation{ .en = "Compacting context", .zh = "正在压缩上下文", .ja = "コンテキストを圧縮中" },
        .tsp_waiting_for_subagent = Translation{ .en = "Waiting for subagent", .zh = "等待子代理", .ja = "サブエージェントを待機中" },
        .tsp_reconnecting = Translation{ .en = "Reconnecting…", .zh = "正在重新连接…", .ja = "再接続中…" },
        .tsp_bg_count = Translation{ .en = "{d} bg", .zh = "{d} 后台", .ja = "バックグラウンド {d}" },
        .tsp_visual = Translation{ .en = "Visual", .zh = "视图", .ja = "ビュー" },
        .tsp_ask_anything = Translation{ .en = "Ask anything", .zh = "随便问点什么", .ja = "何でも聞いてください" },
        .tsp_approval = Translation{ .en = "Approval", .zh = "审批", .ja = "承認" },
        .tsp_settings = Translation{ .en = "Settings", .zh = "设置", .ja = "設定" },
        .tsp_usage = Translation{ .en = "Usage", .zh = "用量", .ja = "使用量" },
        .tsp_workspace = Translation{ .en = "Workspace", .zh = "工作区", .ja = "ワークスペース" },
        .tsp_help = Translation{ .en = "Help", .zh = "帮助", .ja = "ヘルプ" },
        .tsp_sessions = Translation{ .en = "Sessions", .zh = "会话", .ja = "セッション" },
        .tsp_extensions = Translation{ .en = "Extensions", .zh = "扩展", .ja = "拡張機能" },
        .tsp_loading = Translation{ .en = "Loading…", .zh = "加载中…", .ja = "読み込み中…" },
        .tsp_approve_file_changes = Translation{ .en = "Approve file changes", .zh = "审批文件更改", .ja = "ファイル変更を承認" },
        .tsp_checking_request = Translation{ .en = "Checking request", .zh = "正在检查请求", .ja = "リクエストを確認中" },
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
