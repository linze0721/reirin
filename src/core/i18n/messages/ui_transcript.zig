const std = @import("std");
const catalog = @import("../catalog.zig");
const Locale = @import("../i18n.zig").Locale;
const Translation = catalog.Translation;

pub const Messages = catalog.Catalog(.{
    .follow_up = Translation{ .en = "  What can reirin do differently?", .zh = "  reirin 可以怎样改进？", .ja = "  reirin はどう改善できますか？" },
    .cancelled = Translation{ .en = "Cancelled", .zh = "已取消", .ja = "キャンセル済み" },
    .question_provided = Translation{ .en = "(provided)", .zh = "（已提供）", .ja = "（入力済み）" },
    .cancelling = Translation{ .en = "Cancelling", .zh = "正在取消", .ja = "キャンセル中" },
    .not_executed = Translation{ .en = "● Tool was not executed", .zh = "● 工具未执行", .ja = "● ツールは実行されませんでした" },
    .unreported = Translation{ .en = "● Tool completion was not reported", .zh = "● 未报告工具完成状态", .ja = "● ツールの完了が報告されませんでした" },
    .tool_cancelled = Translation{ .en = "Tool cancelled", .zh = "工具已取消", .ja = "ツールがキャンセルされました" },
    .tool_failed = Translation{ .en = "Tool failed", .zh = "工具失败", .ja = "ツールが失敗しました" },
    .preserved = Translation{ .en = "● Tool state preserved for recovery", .zh = "● 工具状态已保留，可用于恢复", .ja = "● 復旧のためにツールの状態を保持しました" },
    .interrupted = Translation{ .en = "Interrupted", .zh = "已中断", .ja = "中断されました" },
    .timed_out = Translation{ .en = "timed out", .zh = "已超时", .ja = "タイムアウト" },
    .capture_failed = Translation{ .en = "output capture failed", .zh = "输出捕获失败", .ja = "出力の取得に失敗" },
    .exit = Translation{ .en = "exit {d}", .zh = "退出码 {d}", .ja = "終了コード {d}" },
    .signal = Translation{ .en = "signal {d}", .zh = "信号 {d}", .ja = "シグナル {d}" },
    .saved_unavailable = Translation{ .en = "Full saved result unavailable.", .zh = "无法获取完整的已保存结果。", .ja = "保存された結果の全体を取得できません。" },
    .output_unavailable = Translation{ .en = " … full output unavailable", .zh = " … 无法获取完整输出", .ja = " … 出力全体を取得できません" },
    .output_pending = Translation{ .en = " … full output available when command finishes", .zh = " … 命令结束后可查看完整输出", .ja = " … コマンド終了後に出力全体を表示できます" },
    .output_elided = Translation{ .en = "│ … {d} earlier output bytes omitted\n", .zh = "│ … 已省略前面的 {d} 字节输出\n", .ja = "│ … 先行する出力 {d} バイトを省略\n" },
    .call_one = Translation{ .en = "{d} tool call", .zh = "{d} 次工具调用", .ja = "ツール呼び出し {d} 回" },
    .call_many = Translation{ .en = "{d} tool calls", .zh = "{d} 次工具调用", .ja = "ツール呼び出し {d} 回" },
    .shell = Translation{ .en = "shell", .zh = "终端", .ja = "シェル" },
    .read = Translation{ .en = "read", .zh = "读取", .ja = "読み取り" },
    .write = Translation{ .en = "write", .zh = "写入", .ja = "書き込み" },
    .edit = Translation{ .en = "edit", .zh = "编辑", .ja = "編集" },
    .list = Translation{ .en = "list", .zh = "列出", .ja = "一覧" },
    .search = Translation{ .en = "search", .zh = "搜索", .ja = "検索" },
    .system = Translation{ .en = "system", .zh = "系统", .ja = "システム" },
    .session = Translation{ .en = "session", .zh = "会话", .ja = "セッション" },
    .clipboard = Translation{ .en = "clipboard", .zh = "剪贴板", .ja = "クリップボード" },
    .context = Translation{ .en = "context", .zh = "上下文", .ja = "コンテキスト" },
    .model = Translation{ .en = "model", .zh = "模型", .ja = "モデル" },
    .auth = Translation{ .en = "auth", .zh = "认证", .ja = "認証" },
    .skills = Translation{ .en = "skills", .zh = "技能", .ja = "スキル" },
    .permissions = Translation{ .en = "permissions", .zh = "权限", .ja = "権限" },
    .error_topic = Translation{ .en = "error", .zh = "错误", .ja = "エラー" },
    .warning = Translation{ .en = "warning", .zh = "警告", .ja = "警告" },
    .provider = Translation{ .en = "provider", .zh = "提供商", .ja = "プロバイダー" },
    .workspace = Translation{ .en = "workspace", .zh = "工作区", .ja = "ワークスペース" },
    .memory = Translation{ .en = "memory", .zh = "记忆", .ja = "メモリ" },
    .history = Translation{ .en = "history", .zh = "历史", .ja = "履歴" },
    .transcript = Translation{ .en = "transcript", .zh = "记录", .ja = "記録" },
    .recording = Translation{ .en = "recording", .zh = "录制", .ja = "記録" },
    .recovery = Translation{ .en = "recovery", .zh = "恢复", .ja = "復旧" },
    .open = Translation{ .en = "open", .zh = "打开", .ja = "開く" },
    .visual = Translation{ .en = "visual", .zh = "可视化", .ja = "ビジュアル" },
    .command = Translation{ .en = "command", .zh = "命令", .ja = "コマンド" },
    .commands = Translation{ .en = "commands", .zh = "命令", .ja = "コマンド" },
    .subagent = Translation{ .en = "subagent", .zh = "子代理", .ja = "サブエージェント" },
    .browser = Translation{ .en = "browser", .zh = "浏览器", .ja = "ブラウザー" },
    .desktop = Translation{ .en = "desktop", .zh = "桌面", .ja = "デスクトップ" },
    .gateway = Translation{ .en = "gateway", .zh = "网关", .ja = "ゲートウェイ" },
    .update = Translation{ .en = "update", .zh = "更新", .ja = "更新" },
    .computer = Translation{ .en = "computer", .zh = "电脑", .ja = "コンピューター" },
    .outcome_unreported = Translation{ .en = "unreported", .zh = "未报告", .ja = "未報告" },
    .outcome_not_executed = Translation{ .en = "not executed", .zh = "未执行", .ja = "未実行" },
    .outcome_failed = Translation{ .en = "failed", .zh = "失败", .ja = "失敗" },
    .outcome_denied = Translation{ .en = "denied", .zh = "拒绝", .ja = "拒否" },
    .outcome_cancelled = Translation{ .en = "cancelled", .zh = "已取消", .ja = "キャンセル済み" },
    // Folded summary of one finished tool batch, e.g. "read 4 files, searched 2 times".
    .fold_separator = Translation{ .en = ", ", .zh = "，", .ja = "、" },
    .fold_read_one = Translation{ .en = "read {d} file", .zh = "读取 {d} 个文件", .ja = "ファイル {d} 件を読み取り" },
    .fold_read_many = Translation{ .en = "read {d} files", .zh = "读取 {d} 个文件", .ja = "ファイル {d} 件を読み取り" },
    .fold_search_one = Translation{ .en = "searched {d} time", .zh = "搜索 {d} 次", .ja = "{d} 回検索" },
    .fold_search_many = Translation{ .en = "searched {d} times", .zh = "搜索 {d} 次", .ja = "{d} 回検索" },
    .fold_edit_one = Translation{ .en = "edited {d} file", .zh = "修改 {d} 个文件", .ja = "ファイル {d} 件を編集" },
    .fold_edit_many = Translation{ .en = "edited {d} files", .zh = "修改 {d} 个文件", .ja = "ファイル {d} 件を編集" },
    .fold_run_one = Translation{ .en = "ran {d} command", .zh = "运行 {d} 条命令", .ja = "コマンド {d} 件を実行" },
    .fold_run_many = Translation{ .en = "ran {d} commands", .zh = "运行 {d} 条命令", .ja = "コマンド {d} 件を実行" },
    .fold_desktop_one = Translation{ .en = "controlled desktop", .zh = "已控制桌面", .ja = "デスクトップを操作" },
    .fold_desktop_many = Translation{ .en = "controlled desktop {d} times", .zh = "控制桌面 {d} 次", .ja = "デスクトップを {d} 回操作" },
    .fold_web_one = Translation{ .en = "made {d} web request", .zh = "访问网络 {d} 次", .ja = "Web に {d} 回アクセス" },
    .fold_web_many = Translation{ .en = "made {d} web requests", .zh = "访问网络 {d} 次", .ja = "Web に {d} 回アクセス" },
    .fold_visual_one = Translation{ .en = "rendered {d} visual", .zh = "绘制 {d} 个视图", .ja = "ビュー {d} 件を描画" },
    .fold_visual_many = Translation{ .en = "rendered {d} visuals", .zh = "绘制 {d} 个视图", .ja = "ビュー {d} 件を描画" },
    .fold_subagent_one = Translation{ .en = "delegated to {d} agent", .zh = "委派 {d} 个子代理", .ja = "サブエージェント {d} 件に委任" },
    .fold_subagent_many = Translation{ .en = "delegated to {d} agents", .zh = "委派 {d} 个子代理", .ja = "サブエージェント {d} 件に委任" },
    .fold_other_one = Translation{ .en = "used {d} other tool", .zh = "使用其他工具 {d} 次", .ja = "その他のツールを {d} 回使用" },
    .fold_other_many = Translation{ .en = "used {d} other tools", .zh = "使用其他工具 {d} 次", .ja = "その他のツールを {d} 回使用" },
    .reason_denied = Translation{ .en = "Denied", .zh = "已拒绝", .ja = "拒否されました" },
    .tool_activity = Translation{ .en = "tool activity", .zh = "工具活动", .ja = "ツールの動作" },
    .tool = Translation{ .en = "tool", .zh = "工具", .ja = "ツール" },
    .agent = Translation{ .en = "agent", .zh = "智能体", .ja = "エージェント" },
    .session_resumed = Translation{ .en = "session resumed", .zh = "会话已恢复", .ja = "セッションを再開" },
    .output_style = Translation{ .en = "output style", .zh = "输出风格", .ja = "出力スタイル" },
    .code_style = Translation{ .en = "code style", .zh = "代码风格", .ja = "コードスタイル" },
    .git_style = Translation{ .en = "git style", .zh = "Git 风格", .ja = "Git スタイル" },
    .tool_call_mode = Translation{ .en = "tool call mode", .zh = "工具调用模式", .ja = "ツール呼び出しモード" },
    .computer_use = Translation{ .en = "computer use", .zh = "电脑操作", .ja = "コンピューター操作" },
    .computer_virtual_desktop = Translation{ .en = "computer virtual desktop", .zh = "虚拟桌面", .ja = "仮想デスクトップ" },
    .computer_native_tools = Translation{ .en = "computer native tools", .zh = "使用模型自带工具", .ja = "モデル内蔵のコンピューター操作ツール" },
    .code_language = Translation{ .en = "code language", .zh = "代码语言", .ja = "コードの言語" },
    .action_denied_auto = Translation{ .en = "Denied by auto agent", .zh = "自动代理已拒绝", .ja = "自動エージェントが拒否" },
    .action_review_incomplete = Translation{ .en = "Review evidence incomplete", .zh = "评审证据不完整", .ja = "レビューの証拠が不完全" },
    .action_permission_required = Translation{ .en = "Permission required", .zh = "需要授权", .ja = "許可が必要" },
    .action_safety_caution = Translation{ .en = "Safety caution", .zh = "安全警示", .ja = "安全上の注意" },
    .action_review_unavailable = Translation{ .en = "Review unavailable", .zh = "评审不可用", .ja = "レビューを利用できません" },
    .action_timed_out = Translation{ .en = "Timed out", .zh = "已超时", .ja = "タイムアウト" },
    .config = Translation{ .en = "config", .zh = "配置", .ja = "設定" },
    .mcp = Translation{ .en = "mcp", .zh = "MCP", .ja = "MCP" },
    .stats = Translation{ .en = "stats", .zh = "统计", .ja = "統計" },
    .usage = Translation{ .en = "usage", .zh = "用量", .ja = "使用量" },
    .undo = Translation{ .en = "undo", .zh = "撤销", .ja = "取り消し" },
    .aliases = Translation{ .en = "aliases", .zh = "别名", .ja = "エイリアス" },
    .version = Translation{ .en = "version", .zh = "版本", .ja = "バージョン" },
    .statusline = Translation{ .en = "statusline", .zh = "状态栏", .ja = "ステータス行" },
    .sound = Translation{ .en = "sound", .zh = "声音", .ja = "サウンド" },
    .language = Translation{ .en = "language", .zh = "语言", .ja = "言語" },
    .compaction = Translation{ .en = "compaction", .zh = "压缩", .ja = "圧縮" },
    .snapcompact_overflow = Translation{ .en = "snapcompact_overflow", .zh = "快照压缩溢出", .ja = "スナップショット圧縮の超過" },
    .effort = Translation{ .en = "effort", .zh = "推理强度", .ja = "推論の強度" },
    .continue_topic = Translation{ .en = "continue", .zh = "继续", .ja = "続行" },
    .prompt = Translation{ .en = "prompt", .zh = "提示", .ja = "プロンプト" },
    .images = Translation{ .en = "images", .zh = "图像", .ja = "画像" },
    .input = Translation{ .en = "input", .zh = "输入", .ja = "入力" },
    .exit_code = Translation{ .en = "exit code {d}", .zh = "退出码 {d}", .ja = "終了コード {d}" },
    .folded_one = Translation{ .en = "│ … {d} line more (ctrl+o to view)", .zh = "│ … 另有 {d} 行（ctrl+o 查看）", .ja = "│ … ほか {d} 行（ctrl+o で表示）" },
    .folded_many = Translation{ .en = "│ … {d} lines more (ctrl+o to view)", .zh = "│ … 另有 {d} 行（ctrl+o 查看）", .ja = "│ … ほか {d} 行（ctrl+o で表示）" },
    .folded_short = Translation{ .en = "│ … {d} more (ctrl+o)", .zh = "│ … 另有 {d} 行（ctrl+o）", .ja = "│ … ほか {d} 行（ctrl+o）" },
    .folded_minimal = Translation{ .en = "│ … {d} more", .zh = "│ … 另有 {d} 行", .ja = "│ … ほか {d} 行" },
    .command_exit = Translation{ .en = "│ exit code {d}", .zh = "│ 退出码 {d}", .ja = "│ 終了コード {d}" },
    .command_signal = Translation{ .en = "│ signal {d}", .zh = "│ 信号 {d}", .ja = "│ シグナル {d}" },
    .command_timed_out = Translation{ .en = "│ timed out", .zh = "│ 已超时", .ja = "│ タイムアウト" },
    .command_capture_failed = Translation{ .en = "│ output capture failed", .zh = "│ 输出捕获失败", .ja = "│ 出力の取得に失敗" },
    .arguments = Translation{ .en = "arguments", .zh = "参数", .ja = "引数" },
    .interrupted_reason = Translation{ .en = "interrupted", .zh = "已中断", .ja = "中断されました" },
    .missing_result_reason = Translation{ .en = "the call ended without a result", .zh = "调用已结束，但没有结果", .ja = "結果なしで呼び出しが終了しました" },
    .earlier_calls = Translation{ .en = "  … {d} earlier tool calls\n", .zh = "  … 之前的 {d} 次工具调用\n", .ja = "  … 以前のツール呼び出し {d} 回\n" },
    .no_calls = Translation{ .en = "  No tool calls yet\n", .zh = "  尚无工具调用\n", .ja = "  ツール呼び出しはまだありません\n" },
    .subagent_running_hint = Translation{ .en = "  running  enter open agent  x cancel", .zh = "  运行中  enter 打开代理  x 取消", .ja = "  実行中  enter エージェントを開く  x キャンセル" },
    .correction_marker_one = Translation{ .en = "✎ Corrected {d} spot", .zh = "✎ 已修正 {d} 处", .ja = "✎ {d} か所を修正しました" },
    .correction_marker_many = Translation{ .en = "✎ Corrected {d} spots", .zh = "✎ 已修正 {d} 处", .ja = "✎ {d} か所を修正しました" },
    .correction_original = Translation{ .en = "Original: ", .zh = "原文：", .ja = "元の入力: " },
    .cot_review_corrected = Translation{ .en = "CoT review corrected this step", .zh = "CoT 审查修正了此步骤", .ja = "CoT レビューでこのステップを修正しました" },
    .cot_review_unavailable = Translation{ .en = "CoT review unavailable; steps run unreviewed.", .zh = "CoT 审查不可用；步骤将未经审查继续运行。", .ja = "CoT レビューを利用できないため、レビューせずにステップを実行します。" },
    .cot_review_problem = Translation{ .en = "  {s}: \"{s}\" {s}", .zh = "  {s}：“{s}” {s}", .ja = "  {s}: 「{s}」 {s}" },
    .cot_review_original = Translation{ .en = "Original reasoning", .zh = "原始推理", .ja = "元の推論" },
    .cot_review_revised = Translation{ .en = "Revised reasoning", .zh = "修正后的推理", .ja = "修正後の推論" },
    .cot_unauthorized_action = Translation{ .en = "Unauthorized action", .zh = "未经授权的操作", .ja = "許可されていない操作" },
    .cot_inquiry_as_authorization = Translation{ .en = "Inquiry treated as authorization", .zh = "将询问视为授权", .ja = "質問を許可と解釈" },
    .cot_premature_stop = Translation{ .en = "Premature stop", .zh = "过早停止", .ja = "早すぎる停止" },
    .cot_needless_permission_request = Translation{ .en = "Needless permission request", .zh = "不必要的授权请求", .ja = "不要な許可の要求" },
    .cot_scope_substitution = Translation{ .en = "Scope substitution", .zh = "替换任务范围", .ja = "作業範囲のすり替え" },
    .cot_guess_instead_of_evidence = Translation{ .en = "Guess instead of evidence", .zh = "以猜测代替证据", .ja = "根拠ではなく推測" },
    .cot_unsupported_claim = Translation{ .en = "Unsupported claim", .zh = "缺乏依据的断言", .ja = "裏付けのない主張" },
    .cot_git_history_without_intent = Translation{ .en = "Git history change without intent", .zh = "未经要求更改 Git 历史", .ja = "依頼されていない Git 履歴の変更" },
    .cot_circular = Translation{ .en = "Circular reasoning", .zh = "循环推理", .ja = "循環する推論" },
    .cot_speculation_instead_of_tool = Translation{ .en = "Speculation instead of a tool", .zh = "以推测代替工具检查", .ja = "ツール確認ではなく憶測" },
    .cot_over_planning = Translation{ .en = "Over-planning", .zh = "过度规划", .ja = "過剰な計画" },
    .cot_rederiving_context = Translation{ .en = "Re-deriving known context", .zh = "重新推导已知上下文", .ja = "既知の文脈の再導出" },
    .cot_other = Translation{ .en = "Other reasoning problem", .zh = "其他推理问题", .ja = "その他の推論の問題" },
    .continuation_waiting_reason = Translation{ .en = "Waiting for you: {s}", .zh = "等待你处理：{s}", .ja = "あなたの対応待ち: {s}" },
    .continuation_waiting_decision = Translation{ .en = "Waiting for you: the agent needs a decision", .zh = "等待你处理：代理需要你作出决定", .ja = "あなたの対応待ち: エージェントが判断を必要としています" },
    .continuation_stalled_step = Translation{ .en = "Stopped after {d} continuations without progress; stuck on: {s}", .zh = "继续 {d} 次仍无进展，已停止；卡在：{s}", .ja = "{d} 回続行しても進展がないため停止しました。停滞中のステップ: {s}" },
    .continuation_stalled = Translation{ .en = "Stopped after {d} continuations without progress; stuck on: an open step", .zh = "继续 {d} 次仍无进展，已停止；卡在一个未完成步骤", .ja = "{d} 回続行しても進展がないため停止しました。未完了のステップで停滞しています" },
    .continuation_failed_step = Translation{ .en = "Stopped: the remaining steps wait on failed step: {s}", .zh = "已停止：剩余步骤依赖失败的步骤：{s}", .ja = "停止しました。残りのステップは失敗したステップを待っています: {s}" },
    .continuation_failed = Translation{ .en = "Stopped: the remaining steps wait on failed step: a failed step", .zh = "已停止：剩余步骤依赖一个失败的步骤", .ja = "停止しました。残りのステップは失敗したステップを待っています" },
    .continuation_open_steps = Translation{ .en = "Continuing: open steps {s}", .zh = "继续处理：未完成步骤 {s}", .ja = "続行中: 未完了のステップ {s}" },
    .look_unavailable_tip = Translation{ .en = "Tip: This model doesn’t support OCR, and the image tool is unavailable right now. Try switching to a vision-capable model.", .zh = "提示：此模型不支持 OCR，且图像工具当前不可用。请尝试切换到支持视觉的模型。", .ja = "ヒント: このモデルは OCR に対応しておらず、現在画像ツールも利用できません。画像に対応したモデルに切り替えてください。" },
    .recovery_warning_pair = Translation{ .en = "⚠ {s}  {s}", .zh = "⚠ {s}  {s}", .ja = "⚠ {s}  {s}" },
    .recovery_warning_detail = Translation{ .en = "⚠ {s}  {s}  {s}", .zh = "⚠ {s}  {s}  {s}", .ja = "⚠ {s}  {s}  {s}" },
    .recovery_gateway_stopped_many = Translation{ .en = "⚠ Gateway cutoff  {s}  stopped after {d} attempts  lower the effort or shorten the request so the model answers before the gateway deadline", .zh = "⚠ 网关中断  {s}  尝试 {d} 次后停止  请降低推理强度或缩短请求，使模型在网关截止前响应", .ja = "⚠ ゲートウェイによる切断  {s}  {d} 回の試行後に停止  推論の強度を下げるかリクエストを短くし、ゲートウェイの期限内に応答できるようにしてください" },
    .recovery_ended_detail_many = Translation{ .en = "⚠ {s}  {s}  {s} after {d} attempts", .zh = "⚠ {s}  {s}  {s}，已尝试 {d} 次", .ja = "⚠ {s}  {s}  {s}（{d} 回の試行後）" },
    .recovery_ended_many = Translation{ .en = "⚠ {s}  {s} after {d} attempts", .zh = "⚠ {s}  {s}，已尝试 {d} 次", .ja = "⚠ {s}  {s}（{d} 回の試行後）" },
    .background_turns = Translation{ .en = "Background turns", .zh = "后台轮次", .ja = "バックグラウンドのターン" },
    .turn_label = Translation{ .en = "Turn {d}", .zh = "轮次 {d}", .ja = "ターン {d}" },
    .viewer_turn_rule = Translation{ .en = "Turn {d}", .zh = "第 {d} 轮", .ja = "ターン {d}" },
    .turn_running = Translation{ .en = "running", .zh = "运行中", .ja = "実行中" },
    .turn_completed = Translation{ .en = "completed", .zh = "已完成", .ja = "完了" },
    .turn_failed = Translation{ .en = "failed", .zh = "失败", .ja = "失敗" },
    .turn_cancelled = Translation{ .en = "cancelled", .zh = "已取消", .ja = "キャンセル済み" },
    .turn_interrupted = Translation{ .en = "interrupted", .zh = "已中断", .ja = "中断" },
    .continues_in_background = Translation{ .en = "Continues in background  Turn {d}", .zh = "在后台继续  轮次 {d}", .ja = "バックグラウンドで継続  ターン {d}" },
    // One-row close of a turn with a checklist; the full list stays in Ctrl+O.
    .outline_step_one = Translation{ .en = "{d} step", .zh = "{d} 步", .ja = "{d} ステップ" },
    .outline_steps = Translation{ .en = "{d} steps", .zh = "{d} 步", .ja = "{d} ステップ" },
    .outline_steps_partial = Translation{ .en = "{d}/{d} steps", .zh = "{d}/{d} 步", .ja = "{d}/{d} ステップ" },
    .outline_failed = Translation{ .en = "{d} failed", .zh = "{d} 失败", .ja = "{d} 失敗" },
    .evidence = Translation{ .en = "evidence", .zh = "证据", .ja = "根拠" },
    .method_verdict_evidenced = Translation{ .en = "evidenced", .zh = "有证据", .ja = "根拠あり" },
    .method_verdict_no_evidence = Translation{ .en = "no evidence", .zh = "无证据", .ja = "根拠なし" },
    // Inline turn evidence card: sections, verdicts, and command exits.
    .evidence_card_title = Translation{ .en = "Turn evidence", .zh = "本轮证据", .ja = "このターンの根拠" },
    .evidence_card_done = Translation{ .en = "Done", .zh = "完成条件", .ja = "完了条件" },
    .evidence_card_commands = Translation{ .en = "Commands", .zh = "命令", .ja = "コマンド" },
    .evidence_card_files = Translation{ .en = "Files", .zh = "文件", .ja = "ファイル" },
    .evidence_card_decisions = Translation{ .en = "Decisions", .zh = "决策", .ja = "決定" },
    .evidence_card_failed = Translation{ .en = "failed", .zh = "失败", .ja = "失敗" },
    .evidence_card_proof = Translation{ .en = "proof:", .zh = "证明：", .ja = "証明:" },
    .evidence_card_omitted_one = Translation{ .en = "… {d} earlier command", .zh = "… 更早的 {d} 条命令", .ja = "… それ以前のコマンド {d} 件" },
    .evidence_card_omitted_many = Translation{ .en = "… {d} earlier commands", .zh = "… 更早的 {d} 条命令", .ja = "… それ以前のコマンド {d} 件" },
    .evidence_card_signal = Translation{ .en = "signal", .zh = "信号", .ja = "シグナル" },
    .evidence_card_exit_unknown = Translation{ .en = "exit unknown", .zh = "退出码未知", .ja = "終了コード不明" },
    .evidence_card_before_last_edit = Translation{ .en = ", before last edit", .zh = "，在最后一次编辑之前", .ja = "、最後の編集より前" },
    .evidence_card_kind_default = Translation{ .en = "default", .zh = "默认", .ja = "既定" },
    .evidence_card_kind_scope_cut = Translation{ .en = "scope cut", .zh = "范围缩减", .ja = "範囲縮小" },
    .evidence_card_kind_reading = Translation{ .en = "reading", .zh = "理解", .ja = "解釈" },
    .evidence_card_kind_conflict = Translation{ .en = "conflict", .zh = "冲突", .ja = "競合" },
});
pub const text = Messages.text;
pub const format = Messages.format;

pub fn textFor(locale: Locale, msg: Messages.Msg) []const u8 {
    return switch (msg) {
        inline else => |selected| text(locale, selected),
    };
}

pub fn allocFormat(alloc: std.mem.Allocator, locale: Locale, comptime msg: Messages.Msg, args: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try format(&out.writer, locale, msg, args);
    return out.toOwnedSlice();
}

/// Projects canonical admission labels at the human boundary without changing
/// the typed outcome, tool identity, or model-facing reason.
pub fn statusParts(locale: Locale, summary: []const u8) struct { prefix: []const u8 = "", label: []const u8, tail: []const u8 = "" } {
    const body = std.mem.trimStart(u8, summary, " ");
    inline for (.{ .action_denied_auto, .action_review_incomplete, .action_permission_required, .action_safety_caution, .action_review_unavailable, .reason_denied, .cancelled }) |key| {
        const canonical = text(.en, key);
        if (std.mem.startsWith(u8, body, canonical) and (body.len == canonical.len or body[canonical.len] == ' ')) {
            return .{ .prefix = summary[0 .. summary.len - body.len], .label = text(locale, key), .tail = body[canonical.len..] };
        }
    }
    return .{ .label = summary };
}

/// Only UI-owned topic identifiers are projected; unknown topics stay verbatim.
pub fn topic(locale: Locale, value: []const u8) []const u8 {
    inline for (.{ "system", "session", "clipboard", "context", "model", "auth", "skills", "permissions", "warning", "provider", "workspace", "memory", "history", "transcript", "recording", "recovery", "agent", "config", "mcp", "stats", "usage", "undo", "aliases", "version", "command", "statusline", "sound", "language", "compaction", "snapcompact_overflow", "effort", "prompt", "images", "input", "gateway", "update", "computer" }) |name| {
        if (std.mem.eql(u8, value, name)) return text(locale, @field(Messages.Msg, name));
    }
    if (std.mem.eql(u8, value, "error")) return text(locale, .error_topic);
    if (std.mem.eql(u8, value, "continue")) return text(locale, .continue_topic);
    if (std.mem.eql(u8, value, "Review model")) return @import("config.zig").text(locale, .review_model_label);
    if (std.mem.eql(u8, value, "Prompt correction")) return @import("config.zig").text(locale, .prompt_correction_label);
    if (std.mem.eql(u8, value, "Code LLM model")) return @import("config.zig").text(locale, .code_llm_model_label);
    if (std.mem.eql(u8, value, "prompt-correction")) return @import("config.zig").text(locale, .prompt_correction_label);
    inline for (.{
        .{ "session resumed", "session_resumed" },
        .{ "output style", "output_style" },
        .{ "code style", "code_style" },
        .{ "git style", "git_style" },
        .{ "tool call mode", "tool_call_mode" },
        .{ "computer use", "computer_use" },
        .{ "computer virtual desktop", "computer_virtual_desktop" },
        .{ "computer native tools", "computer_native_tools" },
        .{ "code language", "code_language" },
    }) |entry| {
        if (std.mem.eql(u8, value, entry[0])) return text(locale, @field(Messages.Msg, entry[1]));
    }
    return value;
}
