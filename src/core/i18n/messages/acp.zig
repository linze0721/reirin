const std = @import("std");
const Locale = @import("../i18n.zig").Locale;
const types = @import("../../shared/types.zig");
const catalog = @import("../catalog.zig");
const Translation = catalog.Translation;

/// ACP-owned display text only. Protocol identifiers, RPC errors, model-facing
/// content, and caller-supplied labels are deliberately not translated.
pub const Messages = catalog.Catalog(.{
    .model = Translation{ .en = "Model", .zh = "模型", .ja = "モデル" },
    .provider = Translation{ .en = "Provider", .zh = "提供方", .ja = "プロバイダー" },
    .login_in_terminal = Translation{ .en = "/login needs masked password input, which this client does not offer. Run /login in the reirin terminal app; the stored login is then used here too.", .zh = "/login 需要隐藏密码输入，此客户端不支持。请在 reirin 终端应用中运行 /login；之后此处也会使用该登录。", .ja = "/login にはパスワードの非表示入力が必要ですが、このクライアントは対応していません。reirin のターミナルアプリで /login を実行してください。保存されたログインはここでも使われます。" },
    .session_mode = Translation{ .en = "Session Mode", .zh = "会话模式", .ja = "セッションモード" },
    .session_mode_description = Translation{ .en = "Controls how the agent requests permission", .zh = "控制智能体请求权限的方式", .ja = "エージェントが権限を要求する方法を設定します" },
    .mode_code = Translation{ .en = "Code", .zh = "编码", .ja = "コード" },
    .mode_code_description = Translation{ .en = "Write and modify code with full tool access", .zh = "使用全部工具编写和修改代码", .ja = "すべてのツールを使用してコードを作成・修正します" },
    .mode_ask = Translation{ .en = "Ask", .zh = "询问", .ja = "確認" },
    .mode_ask_description = Translation{ .en = "Request permission before making any changes", .zh = "进行任何更改前请求权限", .ja = "変更を行う前に権限を要求します" },
    .reasoning_effort = Translation{ .en = "Reasoning Effort", .zh = "推理强度", .ja = "推論の強度" },
    .reasoning_effort_description = Translation{ .en = "Controls how much the model thinks before responding", .zh = "控制模型在回复前的思考程度", .ja = "モデルが回答前にどの程度考えるかを設定します" },
    .default_effort = Translation{ .en = "default", .zh = "默认", .ja = "デフォルト" },
    .allow_once = Translation{ .en = "Allow once", .zh = "允许一次", .ja = "今回のみ許可" },
    .allow_session = Translation{ .en = "Allow for this session", .zh = "在本次会话中允许", .ja = "このセッション中は許可" },
    .reject = Translation{ .en = "Reject", .zh = "拒绝", .ja = "拒否" },
    .tool_call = Translation{ .en = "Tool call", .zh = "工具调用", .ja = "ツール呼び出し" },
    .unsafe_tool_output = Translation{ .en = "binary or non-utf8 tool output omitted", .zh = "已省略二进制或非 UTF-8 工具输出", .ja = "バイナリまたは UTF-8 以外のツール出力を省略しました" },
    .web_search_completed = Translation{ .en = "Web search completed", .zh = "网页搜索已完成", .ja = "ウェブ検索が完了しました" },
    .web_search_failed = Translation{ .en = "Web search failed", .zh = "网页搜索失败", .ja = "ウェブ検索に失敗しました" },
    .elicitation_form = Translation{ .en = "reirin received a form request from MCP server {s}. {s}", .zh = "reirin 收到了来自 MCP 服务器 {s} 的表单请求。{s}", .ja = "reirin は MCP サーバー {s} からフォームへの入力要求を受信しました。{s}" },
    .elicitation_url = Translation{ .en = "reirin received a URL request from MCP server {s} for host {s}. {s}", .zh = "reirin 收到了来自 MCP 服务器 {s}、目标主机为 {s} 的 URL 请求。{s}", .ja = "reirin は MCP サーバー {s} からホスト {s} の URL リクエストを受信しました。{s}" },
    .unknown_host = Translation{ .en = "unknown", .zh = "未知", .ja = "不明" },
    .recovered = Translation{ .en = "✓ recovered  succeeded on attempt {d}", .zh = "✓ 已恢复  第 {d} 次尝试成功", .ja = "✓ 復旧しました  {d} 回目の試行で成功" },
    .recovered_without_fast = Translation{ .en = "✓ recovered  Fast disabled", .zh = "✓ 已恢复  快速模式已禁用", .ja = "✓ 復旧しました  高速モードは無効" },
    .recovery_failed = Translation{ .en = "⚠ Model response failed", .zh = "⚠ 模型响应失败", .ja = "⚠ モデルの応答に失敗しました" },
    .route_unavailable = Translation{ .en = "Provider route unavailable", .zh = "提供方路由不可用", .ja = "プロバイダーへの経路が利用できません" },
    .without_fast = Translation{ .en = "continuing without Fast", .zh = "关闭快速模式后继续", .ja = "高速モードを使わずに続行します" },
    .response_interrupted = Translation{ .en = "Response interrupted", .zh = "响应已中断", .ja = "応答が中断されました" },
    .partial_output_preserved = Translation{ .en = "partial output preserved", .zh = "已保留部分输出", .ja = "途中までの出力を保持しました" },
    .tool_review = Translation{ .en = "Tool state needs review", .zh = "需要检查工具状态", .ja = "ツールの状態を確認する必要があります" },
    .context_preserved = Translation{ .en = "context preserved", .zh = "已保留上下文", .ja = "コンテキストを保持しました" },
    .blocked = Translation{ .en = "blocked", .zh = "已阻止", .ja = "ブロックされました" },
    .content_filter = Translation{ .en = "content filter", .zh = "内容过滤", .ja = "コンテンツフィルター" },
    .network_interrupted = Translation{ .en = "Network interrupted", .zh = "网络已中断", .ja = "ネットワークが中断されました" },
    .connection_lost = Translation{ .en = "Connection lost", .zh = "连接已断开", .ja = "接続が切断されました" },
    .response_ended = Translation{ .en = "Response ended early", .zh = "响应提前结束", .ja = "応答が途中で終了しました" },
    .gateway_timeout = Translation{ .en = "Gateway stream timed out", .zh = "网关流式响应超时", .ja = "ゲートウェイのストリームがタイムアウトしました" },
    .provider_unavailable = Translation{ .en = "Provider unavailable", .zh = "提供方不可用", .ja = "プロバイダーが利用できません" },
    .gateway_cutoff = Translation{ .en = "Gateway cutoff", .zh = "网关已中断请求", .ja = "ゲートウェイがリクエストを打ち切りました" },
    .gateway_closed = Translation{ .en = "gateway closed the request before the model responded", .zh = "网关在模型回复前关闭了请求", .ja = "モデルが応答する前にゲートウェイがリクエストを閉じました" },
    .rate_limited = Translation{ .en = "Rate limited", .zh = "已触发速率限制", .ja = "レート制限に達しました" },
    .system_resumed = Translation{ .en = "Mac woke from sleep", .zh = "Mac 已从睡眠中唤醒", .ja = "Mac がスリープから復帰しました" },
    .authentication_refreshed = Translation{ .en = "Authentication refreshed", .zh = "身份验证已刷新", .ja = "認証を更新しました" },
    .authentication_expired = Translation{ .en = "Authentication expired", .zh = "身份验证已过期", .ja = "認証の有効期限が切れました" },
    .request_limit = Translation{ .en = "Provider request limit reached", .zh = "已达到提供方请求上限", .ja = "プロバイダーへのリクエスト上限に達しました" },
    .resuming_compaction = Translation{ .en = "Resuming saved compaction", .zh = "正在恢复已保存的上下文压缩", .ja = "保存したコンテキスト圧縮を再開しています" },
    .saved_compaction = Translation{ .en = "Saved compaction", .zh = "已保存的上下文压缩", .ja = "保存したコンテキスト圧縮" },
    .retrying_request = Translation{ .en = "retrying request", .zh = "正在重试请求", .ja = "リクエストを再試行しています" },
    .continuing_response = Translation{ .en = "restarting response", .zh = "正在重新生成响应", .ja = "応答を再生成しています" },
    .regenerating_tool = Translation{ .en = "regenerating unstarted tool", .zh = "正在重新生成尚未启动的工具调用", .ja = "未開始のツール呼び出しを再生成しています" },
    .continuing_after_tool = Translation{ .en = "continuing after confirmed tool", .zh = "已确认工具执行，正在继续", .ja = "確認済みのツール実行後から続行しています" },
    .reconciling_tool = Translation{ .en = "checking uncertain tool state", .zh = "正在检查不确定的工具状态", .ja = "不確かなツールの状態を確認しています" },
    .waiting_connection = Translation{ .en = "waiting for connection", .zh = "正在等待连接", .ja = "接続を待っています" },
    .checking_connection = Translation{ .en = "checking the connection", .zh = "正在检查连接", .ja = "接続を確認しています" },
    .recovery_paused = Translation{ .en = "recovery paused", .zh = "恢复已暂停", .ja = "復旧を一時停止しました" },
    .stopped = Translation{ .en = "stopped", .zh = "已停止", .ja = "停止しました" },
    .delay = Translation{ .en = "{d}s", .zh = "{d} 秒", .ja = "{d} 秒" },
    .delayed_action = Translation{ .en = "{s} in {d}s", .zh = "{s}（{d} 秒后）", .ja = "{s}（{d} 秒後）" },
    .gateway_retry = Translation{ .en = "retrying (attempt {d}/{d})", .zh = "正在重试（第 {d}/{d} 次尝试）", .ja = "再試行しています（{d}/{d} 回目）" },
    .gateway_retry_delay = Translation{ .en = "retrying (attempt {d}/{d}) in {d}s", .zh = "{2d} 秒后重试（第 {0d}/{1d} 次尝试）", .ja = "{2d} 秒後に再試行します（{0d}/{1d} 回目）" },
    .response_failed = Translation{ .en = "Response failed", .zh = "响应失败", .ja = "応答に失敗しました" },
    .repeated_failure = Translation{ .en = "kept failing at the same point  stopped", .zh = "在同一位置反复失败  已停止", .ja = "同じ箇所で失敗が繰り返されたため停止しました" },
    .gateway_stopped = Translation{ .en = "stopped after {d} attempts  lower the effort or shorten the request so the model answers before the gateway deadline", .zh = "尝试 {d} 次后停止  请降低推理强度或缩短请求，使模型能在网关超时前回复", .ja = "{d} 回試行した後に停止しました  ゲートウェイの期限内にモデルが応答できるよう、推論の強度を下げるかリクエストを短くしてください" },
    .server_wait = Translation{ .en = "server requested a longer wait  recovery paused", .zh = "服务器要求更长的等待时间  恢复已暂停", .ja = "サーバーから長めの待機を求められたため復旧を一時停止しました" },
    .connection_unavailable = Translation{ .en = "connection still unavailable  recovery paused", .zh = "连接仍不可用  恢复已暂停", .ja = "接続がまだ利用できないため復旧を一時停止しました" },
    .automatic_retry_paused = Translation{ .en = "automatic retry paused", .zh = "自动重试已暂停", .ja = "自動再試行を一時停止しました" },
    .attempt = Translation{ .en = "attempt {d}", .zh = "第 {d} 次尝试", .ja = "{d} 回目の試行" },
    .response_paused = Translation{ .en = "Response paused", .zh = "响应已暂停", .ja = "応答を一時停止しました" },
    .safety_limit = Translation{ .en = "{d}/{d} provider-request safety limit reached", .zh = "已达到提供方请求安全上限 {d}/{d}", .ja = "プロバイダーへのリクエストが安全上限 {d}/{d} に達しました" },
    .ended_after_attempts = Translation{ .en = "{s} after {d} attempts", .zh = "{1d} 次尝试后{0s}", .ja = "{1d} 回試行した後に{0s}" },
});

pub const Msg = Messages.Msg;
pub const text = Messages.text;
pub const format = Messages.format;

/// ACP display projection only. The existing English renderer remains the
/// byte-for-byte authority. Diagnostics are provider data, not translated copy.
pub fn recoveryLabel(locale: Locale, status: types.RouteRecoveryStatus, buffer: []u8) []const u8 {
    if (locale == .en) return status.label(buffer[0..@min(buffer.len, types.RouteRecoveryStatus.label_max_bytes)]);
    var writer: std.Io.Writer = .fixed(buffer);
    writeRecoveryLabel(&writer, locale, status) catch return text(locale, .recovery_failed);
    return writer.buffered();
}

fn recoveryCause(locale: Locale, cause: types.ModelRecoveryCause, paused: bool) []const u8 {
    return switch (cause) {
        .network_interrupted => text(locale, .network_interrupted),
        .connectivity_lost => text(locale, .connection_lost),
        .response_interrupted => text(locale, .response_ended),
        .provider_stream_timeout => text(locale, .gateway_timeout),
        .provider_unavailable => text(locale, .provider_unavailable),
        .gateway_cutoff => text(locale, .gateway_cutoff),
        .rate_limited => text(locale, .rate_limited),
        .system_resumed => text(locale, .system_resumed),
        .authentication => if (paused) text(locale, .authentication_expired) else text(locale, .authentication_refreshed),
        .request_limit_reached => text(locale, .request_limit),
        .compaction_prepared => if (paused) text(locale, .saved_compaction) else text(locale, .resuming_compaction),
    };
}

fn recoveryAction(locale: Locale, action: types.ModelRecoveryAction) []const u8 {
    return switch (action) {
        .retrying_request => text(locale, .retrying_request),
        .continuing_response => text(locale, .continuing_response),
        .regenerating_tool => text(locale, .regenerating_tool),
        .continuing_after_tool => text(locale, .continuing_after_tool),
        .reconciling_tool => text(locale, .reconciling_tool),
        .waiting_for_connectivity => text(locale, .waiting_connection),
        .checking_liveness => text(locale, .checking_connection),
        .paused => text(locale, .recovery_paused),
    };
}

fn writeDiagnostic(writer: *std.Io.Writer, status: types.RouteRecoveryStatus) !void {
    if (status.diagnostic) |diagnostic| try writer.print("  {s}", .{diagnostic.view()});
}

fn gatewayDiagnostic(locale: Locale, status: *const types.RouteRecoveryStatus) []const u8 {
    if (status.diagnostic) |*diagnostic| {
        if (!std.mem.eql(u8, diagnostic.view(), types.ModelFailureDiagnostic.defaultTextForCause(.gateway_cutoff))) return diagnostic.view();
    }
    return text(locale, .gateway_closed);
}

fn writeRecoveryLabel(writer: *std.Io.Writer, locale: Locale, status: types.RouteRecoveryStatus) !void {
    switch (status.kind) {
        .auto_recovered => return format(writer, locale, .recovered, .{status.succeeded_attempt}),
        .manual_recovered_without_fast => return writer.writeAll(text(locale, .recovered_without_fast)),
        else => try writer.writeAll("⚠ "),
    }
    switch (status.kind) {
        .auto_recovered, .manual_recovered_without_fast => unreachable,
        .manual_retry_without_fast => {
            try writer.writeAll(text(locale, .route_unavailable));
            try writeDiagnostic(writer, status);
            try writer.print("  {s}", .{text(locale, .without_fast)});
        },
        .unsafe_assistant_output, .unsafe_tool_start, .content_filter => {
            const cause = switch (status.kind) {
                .unsafe_assistant_output => text(locale, .response_interrupted),
                .unsafe_tool_start => text(locale, .tool_review),
                .content_filter => text(locale, .blocked),
                else => unreachable,
            };
            const action = switch (status.kind) {
                .unsafe_assistant_output => text(locale, .partial_output_preserved),
                .unsafe_tool_start => text(locale, .context_preserved),
                .content_filter => text(locale, .content_filter),
                else => unreachable,
            };
            try writer.writeAll(cause);
            try writeDiagnostic(writer, status);
            try writer.print("  {s}", .{action});
        },
        .auto_retry => {
            if (status.cause == .gateway_cutoff) {
                try writer.print("{s}; ", .{gatewayDiagnostic(locale, &status)});
                const attempt = if (status.retry_deadline != null) status.failed_attempt + 1 else status.failed_attempt;
                if (status.delay_seconds > 0) {
                    try format(writer, locale, .gateway_retry_delay, .{ attempt, status.attempt_limit, status.delay_seconds });
                } else {
                    try format(writer, locale, .gateway_retry, .{ attempt, status.attempt_limit });
                }
                return;
            }
            try writer.writeAll(recoveryCause(locale, status.cause orelse .provider_unavailable, false));
            const action = status.action orelse .retrying_request;
            if (action == .waiting_for_connectivity or action == .checking_liveness) {
                try writer.print("  {s}", .{recoveryAction(locale, action)});
                if (status.delay_seconds > 0) {
                    try writer.writeAll("  ");
                    try format(writer, locale, .delay, .{status.delay_seconds});
                }
                return;
            }
            try writeDiagnostic(writer, status);
            try writer.writeAll("  ");
            if (status.delay_seconds > 0) {
                try format(writer, locale, .delayed_action, .{ recoveryAction(locale, action), status.delay_seconds });
            } else {
                try writer.writeAll(recoveryAction(locale, action));
            }
        },
        .terminal_provider_error => {
            const cause = status.cause orelse .provider_unavailable;
            if (status.required_action == .surface_stall) {
                try writer.writeAll(if (status.cause != null) recoveryCause(locale, cause, true) else text(locale, .response_failed));
                try writeDiagnostic(writer, status);
                try writer.print("  {s}", .{text(locale, .repeated_failure)});
                return;
            }
            if (cause == .gateway_cutoff) {
                try writer.print("{s}  {s}  ", .{ text(locale, .gateway_cutoff), gatewayDiagnostic(locale, &status) });
                try format(writer, locale, .gateway_stopped, .{status.failed_attempt});
                return;
            }
            try writer.writeAll(if (cause == .request_limit_reached) text(locale, .response_paused) else recoveryCause(locale, cause, true));
            try writeDiagnostic(writer, status);
            try writer.writeAll("  ");
            switch (cause) {
                .rate_limited, .system_resumed, .provider_stream_timeout => {
                    const action = switch (cause) {
                        .rate_limited => text(locale, .server_wait),
                        .system_resumed => text(locale, .connection_unavailable),
                        .provider_stream_timeout => text(locale, .automatic_retry_paused),
                        else => unreachable,
                    };
                    try writer.print("{s}  ", .{action});
                    try format(writer, locale, .attempt, .{status.failed_attempt});
                },
                .request_limit_reached => try format(writer, locale, .safety_limit, .{ status.failed_attempt, status.attempt_limit }),
                else => try format(writer, locale, .ended_after_attempts, .{
                    if (status.action == .paused) text(locale, .recovery_paused) else text(locale, .stopped),
                    status.failed_attempt,
                }),
            }
        },
    }
}
