const std = @import("std");
const catalog = @import("../catalog.zig");
const Locale = @import("../i18n.zig").Locale;
const Translation = catalog.Translation;

pub const Messages = blk: {
    @setEvalBranchQuota(100_000);
    break :blk catalog.Catalog(.{
        // Question hint groups; the row places them five or two cells apart.
        .hint_type_answer = Translation{ .en = "type answer", .zh = "输入回答", .ja = "回答を入力" },
        .hint_cursor = Translation{ .en = "↑↓←→ cursor", .zh = "↑↓←→ 光标", .ja = "↑↓←→ カーソル" },
        .hint_shift_options = Translation{ .en = "shift+↑↓ options", .zh = "shift+↑↓ 选项", .ja = "shift+↑↓ 選択肢" },
        .hint_choose_now = Translation{ .en = "1–{d} choose now", .zh = "1–{d} 立即选择", .ja = "1–{d} 今すぐ選択" },
        .hint_options = Translation{ .en = "↑↓ options", .zh = "↑↓ 选项", .ja = "↑↓ 選択肢" },
        .hint_tab_questions = Translation{ .en = "tab questions", .zh = "tab 问题", .ja = "tab 質問" },
        .hint_enter_answer = Translation{ .en = "enter answer", .zh = "enter 回答", .ja = "enter 回答" },
        .hint_esc_cancel = Translation{ .en = "esc cancel", .zh = "esc 取消", .ja = "esc キャンセル" },
        .question_d_of_d = Translation{ .en = "Question {d} of {d}", .zh = "问题 {d}/{d}", .ja = "質問 {d}/{d}" },
        .press_ctrl_c_again_to_exit = Translation{ .en = "press ctrl+c again to exit", .zh = "再按一次 ctrl+c 退出", .ja = "もう一度 ctrl+c を押すと終了" },
        .esc_again_to_interrupt = Translation{ .en = "esc again to interrupt", .zh = "再按 esc 中断", .ja = "もう一度 esc で中断" },
        .esc_esc_interrupt = Translation{ .en = "esc esc interrupt", .zh = "esc esc 中断", .ja = "esc esc 中断" },
        .esc_esc_to_interrupt = Translation{ .en = "esc esc to interrupt", .zh = "esc esc 中断", .ja = "esc esc で中断" },
        .esc_again_to_clear = Translation{ .en = "esc again to clear", .zh = "再按 esc 清空", .ja = "もう一度 esc で消去" },
        .awaiting_auth = Translation{ .en = "Waiting for credentials  /login or /provider  esc to discard", .zh = "等待凭据  /login 或 /provider  esc 放弃", .ja = "認証情報を待機中  /login または /provider  esc で破棄" },
        .move_tab_section_enter_inspect_a_add_r_reload_c_help_esc_close = Translation{ .en = "↑↓ move  tab section  enter inspect  a add  r reload  c help  esc close", .zh = "↑↓ 移动  tab 分区  enter 查看  a 添加  r 重新加载  c 帮助  esc 关闭", .ja = "↑↓ 移動  tab セクション  enter 詳細  a 追加  r 再読み込み  c ヘルプ  esc 閉じる" },
        .move_tab_section_enter_a_add_r_reload_c_help_esc = Translation{ .en = "↑↓ move  tab section  enter  a add  r reload  c help  esc", .zh = "↑↓ 移动  tab 分区  enter  a 添加  r 重新加载  c 帮助  esc", .ja = "↑↓ 移動  tab セクション  enter  a 追加  r 再読み込み  c ヘルプ  esc" },
        .navigate_tab_section_enter_open_filter_esc_back = Translation{ .en = "↑↓ navigate     tab section     enter open     / filter     esc back", .zh = "↑↓ 导航     tab 分区     enter 打开     / 筛选     esc 返回", .ja = "↑↓ 移動     tab セクション     enter 開く     / 絞り込み     esc 戻る" },
        .move_tab_section_enter_filter_esc = Translation{ .en = "↑↓ move  tab section  enter  / filter  esc", .zh = "↑↓ 移动  tab 分区  enter  / 筛选  esc", .ja = "↑↓ 移動  tab セクション  enter  / 絞り込み  esc" },
        .scroll_i_insert_esc_back = Translation{ .en = "↑↓ scroll     i insert     esc back", .zh = "↑↓ 滚动     i 插入     esc 返回", .ja = "↑↓ スクロール     i 挿入     esc 戻る" },
        .scroll_i_insert_esc = Translation{ .en = "↑↓ scroll  i insert  esc", .zh = "↑↓ 滚动  i 插入  esc", .ja = "↑↓ スクロール  i 挿入  esc" },
        .type_field_enter_next_save_tab_transport_esc_cancel = Translation{ .en = "type field     enter next/save     tab transport     esc cancel", .zh = "输入字段     enter 下一项/保存     tab 传输方式     esc 取消", .ja = "項目を入力     enter 次へ/保存     tab 通信方式     esc キャンセル" },
        .type_enter_next_save_tab_transport_esc = Translation{ .en = "type  enter next/save  tab transport  esc", .zh = "输入  enter 下一项/保存  tab 传输方式  esc", .ja = "入力  enter 次へ/保存  tab 通信方式  esc" },
        .type_value_enter_next_preview_tab_complete_esc_cancel = Translation{ .en = "type value  enter next/preview  tab complete  esc cancel", .zh = "输入值  enter 下一项/预览  tab 补全  esc 取消", .ja = "値を入力  enter 次へ/プレビュー  tab 補完  esc キャンセル" },
        .type_enter_next_tab_complete_esc = Translation{ .en = "type  enter next  tab complete  esc", .zh = "输入  enter 下一项  tab 补全  esc", .ja = "入力  enter 次へ  tab 補完  esc" },
        .enter_sign_in = Translation{ .en = "enter sign in  ", .zh = "enter 登录  ", .ja = "enter ログイン  " },
        .a_approve = Translation{ .en = "a approve  ", .zh = "a 批准  ", .ja = "a 承認  " },
        .x_reject = Translation{ .en = "x reject  ", .zh = "x 拒绝  ", .ja = "x 拒否  " },
        .d_remove = Translation{ .en = "d remove  ", .zh = "d 移除  ", .ja = "d 削除  " },
        .l_logout = Translation{ .en = "l logout  ", .zh = "l 退出登录  ", .ja = "l ログアウト  " },
        .c_help_esc_back = Translation{ .en = "c help  esc back", .zh = "c 帮助  esc 返回", .ja = "c ヘルプ  esc 戻る" },
        .enter_confirm_esc_cancel = Translation{ .en = "enter confirm     esc cancel", .zh = "enter 确认     esc 取消", .ja = "enter 確認     esc キャンセル" },
        .enter_confirm_esc = Translation{ .en = "enter confirm  esc", .zh = "enter 确认  esc", .ja = "enter 確認  esc" },
        .esc_back = Translation{ .en = "esc back", .zh = "esc 返回", .ja = "esc 戻る" },
        .navigate_tab_category_enter_open_esc_close = Translation{ .en = "↑↓ navigate     tab category     enter open     esc close", .zh = "↑↓ 导航     tab 分类     enter 打开     esc 关闭", .ja = "↑↓ 移動     tab カテゴリ     enter 開く     esc 閉じる" },
        .navigate_tab_category_enter_open_esc_close_33 = Translation{ .en = "↑↓ navigate  tab category  enter open  esc close", .zh = "↑↓ 导航  tab 分类  enter 打开  esc 关闭", .ja = "↑↓ 移動  tab カテゴリ  enter 開く  esc 閉じる" },
        .move_tab_category_enter_esc = Translation{ .en = "↑↓ move  tab category  enter  esc", .zh = "↑↓ 移动  tab 分类  enter  esc", .ja = "↑↓ 移動  tab カテゴリ  enter  esc" },
        .tab_category_enter_open_esc = Translation{ .en = "tab category  enter open  esc", .zh = "tab 分类  enter 打开  esc", .ja = "tab カテゴリ  enter 開く  esc" },
        .navigate_change_esc_close = Translation{ .en = "↑↓ navigate     ←→ change     esc close", .zh = "↑↓ 导航     ←→ 更改     esc 关闭", .ja = "↑↓ 移動     ←→ 変更     esc 閉じる" },
        .move_change_esc = Translation{ .en = "↑↓ move  ←→ change  esc", .zh = "↑↓ 移动  ←→ 更改  esc", .ja = "↑↓ 移動  ←→ 変更  esc" },
        .tab_scope_model_enter_expand_r_refresh_esc_close = Translation{ .en = "tab scope     ↑↓ model     enter expand     r refresh     esc close", .zh = "tab 范围     ↑↓ 模型     enter 展开     r 刷新     esc 关闭", .ja = "tab 範囲     ↑↓ モデル     enter 展開     r 更新     esc 閉じる" },
        .tab_scope_model_enter_expand_r_refresh_esc = Translation{ .en = "tab scope  ↑↓ model  enter expand  r refresh  esc", .zh = "tab 范围  ↑↓ 模型  enter 展开  r 刷新  esc", .ja = "tab 範囲  ↑↓ モデル  enter 展開  r 更新  esc" },
        .navigate_enter_use_esc_close = Translation{ .en = "↑↓ navigate     enter use     esc close", .zh = "↑↓ 导航     enter 使用     esc 关闭", .ja = "↑↓ 移動     enter 使用     esc 閉じる" },
        .move_enter_use_esc = Translation{ .en = "↑↓ move  enter use  esc", .zh = "↑↓ 移动  enter 使用  esc", .ja = "↑↓ 移動  enter 使用  esc" },
        .navigate_tab_source_enter_use_esc_close = Translation{ .en = "↑↓ navigate     tab source     enter use     esc close", .zh = "↑↓ 导航     tab 来源     enter 使用     esc 关闭", .ja = "↑↓ 移動     tab ソース     enter 使用     esc 閉じる" },
        .navigate_tab_source_enter_use_esc_close_43 = Translation{ .en = "↑↓ navigate  tab source  enter use  esc close", .zh = "↑↓ 导航  tab 来源  enter 使用  esc 关闭", .ja = "↑↓ 移動  tab ソース  enter 使用  esc 閉じる" },
        .move_tab_source_enter_esc = Translation{ .en = "↑↓ move  tab source  enter  esc", .zh = "↑↓ 移动  tab 来源  enter  esc", .ja = "↑↓ 移動  tab ソース  enter  esc" },
        .enter_use_esc_close = Translation{ .en = "enter use  esc close", .zh = "enter 使用  esc 关闭", .ja = "enter 使用  esc 閉じる" },
        .navigate_tab_provider_enter_use_esc_close = Translation{ .en = "↑↓ navigate     tab provider     enter use     esc close", .zh = "↑↓ 导航     tab 提供方     enter 使用     esc 关闭", .ja = "↑↓ 移動     tab プロバイダー     enter 使用     esc 閉じる" },
        .navigate_tab_provider_enter_use_esc_close_47 = Translation{ .en = "↑↓ navigate  tab provider  enter use  esc close", .zh = "↑↓ 导航  tab 提供方  enter 使用  esc 关闭", .ja = "↑↓ 移動  tab プロバイダー  enter 使用  esc 閉じる" },
        .move_tab_provider_enter_esc = Translation{ .en = "↑↓ move  tab provider  enter  esc", .zh = "↑↓ 移动  tab 提供方  enter  esc", .ja = "↑↓ 移動  tab プロバイダー  enter  esc" },
        .navigate_tab_scope_enter_resume_esc_close = Translation{ .en = "↑↓ navigate     tab scope     enter resume     esc close", .zh = "↑↓ 导航     tab 范围     enter 恢复     esc 关闭", .ja = "↑↓ 移動     tab 範囲     enter 再開     esc 閉じる" },
        .navigate_tab_scope_enter_resume_esc_close_50 = Translation{ .en = "↑↓ navigate  tab scope  enter resume  esc close", .zh = "↑↓ 导航  tab 范围  enter 恢复  esc 关闭", .ja = "↑↓ 移動  tab 範囲  enter 再開  esc 閉じる" },
        .move_tab_scope_enter_esc = Translation{ .en = "↑↓ move  tab scope  enter  esc", .zh = "↑↓ 移动  tab 范围  enter  esc", .ja = "↑↓ 移動  tab 範囲  enter  esc" },
        .enter_resume_esc_close = Translation{ .en = "enter resume  esc close", .zh = "enter 恢复  esc 关闭", .ja = "enter 再開  esc 閉じる" },
        .navigate_enter_use_esc_close_53 = Translation{ .en = "↑↓ navigate  enter use  esc close", .zh = "↑↓ 导航  enter 使用  esc 关闭", .ja = "↑↓ 移動  enter 使用  esc 閉じる" },
        .move_enter_esc = Translation{ .en = "↑↓ move  enter  esc", .zh = "↑↓ 移动  enter  esc", .ja = "↑↓ 移動  enter  esc" },
        .esc_close = Translation{ .en = "esc close", .zh = "esc 关闭", .ja = "esc 閉じる" },
        .tab_source = Translation{ .en = "tab source", .zh = "tab 来源", .ja = "tab ソース" },
        .tab_provider = Translation{ .en = "tab provider", .zh = "tab 提供方", .ja = "tab プロバイダー" },
        .tab_scope = Translation{ .en = "tab scope", .zh = "tab 范围", .ja = "tab 範囲" },
        .tab_category = Translation{ .en = "tab category", .zh = "tab 分类", .ja = "tab カテゴリ" },
        .tab_scope_r_refresh = Translation{ .en = "tab scope  r refresh", .zh = "tab 范围  r 刷新", .ja = "tab 範囲  r 更新" },
        .tab_section_a_add_r_reload_c_help = Translation{ .en = "tab section  a add  r reload  c help", .zh = "tab 分区  a 添加  r 重新加载  c 帮助", .ja = "tab セクション  a 追加  r 再読み込み  c ヘルプ" },
        .tab_section_filter = Translation{ .en = "tab section  / filter", .zh = "tab 分区  / 筛选", .ja = "tab セクション  / 絞り込み" },
        .thinking = Translation{ .en = "• Thinking", .zh = "• 思考中", .ja = "• 思考中" },
        .checking_prompt = Translation{ .en = "• Checking prompt  Esc to send original", .zh = "• 正在校正提示词  Esc 发送原文", .ja = "• プロンプトを校正中  Esc で原文を送信" },
        .controlling_desktop = Translation{ .en = "controlling desktop  Esc to stop", .zh = "正在控制桌面  Esc 停止", .ja = "デスクトップを操作中  Esc で停止" },
        // Session tree hint groups, assembled per mode and phase.
        .hint_type_search = Translation{ .en = "type search", .zh = "输入 搜索", .ja = "入力 検索" },
        .hint_select = Translation{ .en = "↑↓ select", .zh = "↑↓ 选择", .ja = "↑↓ 選択" },
        .hint_tab_filter = Translation{ .en = "tab filter", .zh = "tab 筛选", .ja = "tab 絞り込み" },
        .hint_fold = Translation{ .en = "←→ fold", .zh = "←→ 折叠", .ja = "←→ 折り畳み" },
        .hint_enter_fork = Translation{ .en = "enter fork", .zh = "enter 分支", .ja = "enter 分岐" },
        .hint_enter_choose = Translation{ .en = "enter choose", .zh = "enter 选择", .ja = "enter 選択" },
        .hint_enter_recover = Translation{ .en = "enter recover", .zh = "enter 恢复", .ja = "enter 復旧" },
        .hint_enter_continue = Translation{ .en = "enter continue", .zh = "enter 继续", .ja = "enter 続行" },
        .hint_enter_confirm = Translation{ .en = "enter confirm", .zh = "enter 确认", .ja = "enter 確定" },
        .viewer_title = Translation{ .en = "Transcript", .zh = "完整记录", .ja = "全記録" },
        .viewer_agent = Translation{ .en = "Agent", .zh = "智能体", .ja = "エージェント" },
        .viewer_turn = Translation{ .en = "Turn {d}", .zh = "轮次 {d}", .ja = "ターン {d}" },
        .viewer_turn_position = Translation{ .en = "turn {d}/{d}", .zh = "第 {d}/{d} 轮", .ja = "ターン {d}/{d}" },
        .viewer_scroll = Translation{ .en = "↑↓ scroll", .zh = "↑↓ 滚动", .ja = "↑↓ スクロール" },
        .viewer_tab_select = Translation{ .en = "tab select", .zh = "tab 选择", .ja = "tab 選択" },
        .viewer_enter_open = Translation{ .en = "enter open", .zh = "enter 打开", .ja = "enter 開く" },
        .viewer_x_cancel = Translation{ .en = "x cancel", .zh = "x 取消", .ja = "x キャンセル" },
        .viewer_entries = Translation{ .en = "entries {d}–{d} / {d}", .zh = "条目 {d}–{d} / {d}", .ja = "エントリ {d}–{d} / {d}" },
        .background_turns_ctrl_o = Translation{ .en = "{d} background  ctrl+o", .zh = "{d} 个后台  ctrl+o", .ja = "バックグラウンド {d}  ctrl+o" },
        .background_count = Translation{ .en = "{d} background", .zh = "{d} 个后台", .ja = "バックグラウンド {d}" },
        .cancel_turn_confirm = Translation{ .en = "Cancel Turn {d}? y/n", .zh = "取消轮次 {d}？y/n", .ja = "ターン {d} をキャンセルしますか？ y/n" },
        .image_badge = Translation{ .en = "[Image {d}]", .zh = "[图片 {d}]", .ja = "[画像 {d}]" },
        .pasted_text_one = Translation{ .en = "[Pasted text #{d}, {d} line]", .zh = "[已粘贴文本 #{d}，{d} 行]", .ja = "[貼り付けテキスト #{d}、{d} 行]" },
        .pasted_text_many = Translation{ .en = "[Pasted text #{d}, {d} lines]", .zh = "[已粘贴文本 #{d}，{d} 行]", .ja = "[貼り付けテキスト #{d}、{d} 行]" },
        .pending_steering_group = Translation{ .en = "Steering  {d}", .zh = "引导  {d}", .ja = "指示  {d}" },
        .pending_follow_up_group = Translation{ .en = "After turn  {d}", .zh = "本轮结束后  {d}", .ja = "ターン終了後  {d}" },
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
