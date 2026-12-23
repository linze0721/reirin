const catalog = @import("../catalog.zig");
const Translation = catalog.Translation;

/// Human-only composer and request-error presentation.
/// Tool-result JSON and submitted or persisted model input remain English.
pub const Messages = catalog.Catalog(.{
    .prompt_limit = Translation{ .en = "That edit exceeds the local prompt safety limit and was not applied.", .zh = "该编辑超过本地提示词安全限制，未予应用。", .ja = "編集内容がローカルのプロンプト安全上限を超えたため、適用されませんでした。" },
    .input_limit = Translation{ .en = "That edit exceeds the input limit and was not applied.", .zh = "该编辑超过输入限制，未予应用。", .ja = "編集内容が入力上限を超えたため、適用されませんでした。" },
    .paste_suffix = Translation{ .en = "Paste was not applied because extra input followed its end marker.", .zh = "粘贴结束标记后有额外输入，因此未应用粘贴内容。", .ja = "貼り付け終了マーカーの後に余分な入力があったため、貼り付けは適用されませんでした。" },
    .paste_bytes = Translation{ .en = "Pasted text contains unsupported bytes and was not added to the draft.", .zh = "粘贴文本包含不支持的字节，未添加到草稿。", .ja = "貼り付けたテキストに未対応のバイトが含まれるため、下書きに追加されませんでした。" },
    .submit_failed = Translation{ .en = "failed to submit prompt after presentation ({s})", .zh = "显示后提交提示词失败（{s}）", .ja = "表示後のプロンプト送信に失敗しました（{s}）" },
    .prompt_correction_checking = Translation{ .en = "Correcting prompt…", .zh = "正在校正提示词…", .ja = "プロンプトを校正しています…" },
    .admission_skip = Translation{ .en = "Skip", .zh = "跳过", .ja = "スキップ" },
    .prompt_correction_unavailable = Translation{ .en = "Prompt correction unavailable; sent your original prompt.", .zh = "提示词校正暂不可用；已发送原始提示词。", .ja = "プロンプトの校正を利用できないため、元のプロンプトを送信しました。" },
    .prompt_correction_failed_reason = Translation{ .en = "Prompt correction failed ({s}); sent your original prompt.", .zh = "提示词校正失败（{s}）；已发送原始提示词。", .ja = "プロンプトの校正に失敗しました（{s}）。元のプロンプトを送信しました。" },
    .prompt_correction_failed_detail = Translation{ .en = "Prompt correction failed ({s}: {s}); sent your original prompt.", .zh = "提示词校正失败（{s}：{s}）；已发送原始提示词。", .ja = "プロンプトの校正に失敗しました（{s}: {s}）。元のプロンプトを送信しました。" },
    .prompt_correction_reason_provider_error = Translation{ .en = "provider error", .zh = "提供商错误", .ja = "プロバイダーエラー" },
    .prompt_correction_reason_timeout = Translation{ .en = "timeout (10 s)", .zh = "超时（10 秒）", .ja = "タイムアウト（10 秒）" },
    .prompt_correction_reason_invalid_response = Translation{ .en = "invalid response", .zh = "响应无效", .ja = "無効な応答" },
    .prompt_correction_reason_credentials_unavailable = Translation{ .en = "credentials unavailable", .zh = "凭据不可用", .ja = "認証情報を利用できません" },
    .prompt_correction_reason_model_not_found = Translation{ .en = "correction model not found", .zh = "未找到校正模型", .ja = "校正モデルが見つかりません" },
    .prompt_correction_reason_transport_error = Translation{ .en = "transport error", .zh = "传输错误", .ja = "通信エラー" },
    .prompt_correction_reason_internal_error = Translation{ .en = "internal error", .zh = "内部错误", .ja = "内部エラー" },
    .image_unsupported = Translation{ .en = "unsupported image type", .zh = "不支持的图片类型", .ja = "未対応の画像形式です" },
    .image_missing = Translation{ .en = "image file not found", .zh = "未找到图片文件", .ja = "画像ファイルが見つかりません" },
    .image_too_large = Translation{ .en = "image exceeds the 20 MiB limit", .zh = "图片超过 20 MiB 限制", .ja = "画像が 20 MiB の上限を超えています" },
    .image_attach_failed = Translation{ .en = "failed to attach image: {s}", .zh = "添加图片附件失败：{s}", .ja = "画像の添付に失敗しました: {s}" },
    .image_input_full = Translation{ .en = "input is full; image not attached", .zh = "输入已满，未添加图片", .ja = "入力がいっぱいのため、画像を添付しませんでした" },
    .image_attached = Translation{ .en = "attached image: {s}", .zh = "已添加图片：{s}", .ja = "画像を添付しました: {s}" },
    .images_cleared = Translation{ .en = "cleared pending images", .zh = "已清除待发送图片", .ja = "送信待ちの画像を削除しました" },
    .image_clipboard_empty = Translation{ .en = "no image found on clipboard", .zh = "剪贴板中没有图片", .ja = "クリップボードに画像がありません" },
    .image_clipboard_unsupported = Translation{ .en = "pasting images from the clipboard is not supported here", .zh = "此处不支持从剪贴板粘贴图片", .ja = "ここではクリップボードから画像を貼り付けられません" },
    .image_clipboard_failed = Translation{ .en = "failed to paste clipboard image: {s}", .zh = "粘贴剪贴板图片失败：{s}", .ja = "クリップボードの画像を貼り付けられませんでした: {s}" },
    .queued_skill_restoration = Translation{ .en = "Queued text was restored, but some skill tokens could not be restored. Reselect those skills before submitting.", .zh = "已恢复排队文本，但部分技能标记无法恢复。请在提交前重新选择这些技能。", .ja = "待機中のテキストを復元しましたが、一部のスキルトークンを復元できませんでした。送信前に対象のスキルを選び直してください。" },
    .background_turn_continues = Translation{ .en = "Turn {d} continues in the background.", .zh = "轮次 {d} 将继续在后台运行。", .ja = "ターン {d} はバックグラウンドで続行します。" },
    .history_failed = Translation{ .en = "failed to save input history ({s}); submission continued", .zh = "保存输入历史失败（{s}）；已继续提交", .ja = "入力履歴の保存に失敗しました（{s}）。送信は続行しました" },
    .full_transcript_preparation_failed = Translation{ .en = "Full transcript preparation failed. The reader was closed instead of showing stale content.", .zh = "完整记录准备失败。阅读视图已关闭，以免显示过时内容。", .ja = "全記録の準備に失敗しました。古い内容を表示しないよう、閲覧画面を閉じました。" },
    .request_failed = Translation{ .en = "request failed", .zh = "请求失败", .ja = "リクエストに失敗しました" },
    .catalog_request_failed = Translation{ .en = "Catalog request failed.", .zh = "目录请求失败。", .ja = "カタログのリクエストに失敗しました。" },
    .worker_crashed = Translation{ .en = "worker loop crashed", .zh = "工作线程循环崩溃", .ja = "ワーカーループが異常終了しました" },
    .connection_timeout = Translation{ .en = "Connection setup timed out after 30 seconds.", .zh = "连接建立在 30 秒后超时。", .ja = "接続の確立が 30 秒でタイムアウトしました。" },
    .tls_failed = Translation{ .en = "Connection setup failed: TLS could not be initialized.", .zh = "连接建立失败：无法初始化 TLS。", .ja = "接続を確立できませんでした: TLS を初期化できません。" },
    .image_capability = Translation{ .en = "Unable to verify image support for this model, so the image was not sent. Try again later, choose another model, or remove the image.", .zh = "无法确认此模型是否支持图片，因此未发送图片。请稍后重试、选择其他模型或移除图片。", .ja = "このモデルの画像対応を確認できないため、画像は送信されませんでした。後で再試行するか、別のモデルを選ぶか、画像を削除してください。" },
    .compaction_handoff = Translation{ .en = "The model did not return a usable context summary. Your existing context was kept. Try /compact again or send a follow-up.", .zh = "模型未返回可用的上下文摘要。现有上下文已保留。请重试 /compact 或发送后续消息。", .ja = "モデルが利用可能なコンテキスト要約を返しませんでした。既存のコンテキストは保持されています。/compact を再実行するか、追加のメッセージを送信してください。" },
    .compaction_storage = Translation{ .en = "Context could not be compacted because older tool results could not be preserved. Save the session or restore writable session storage, then try again.", .zh = "无法保留较早的工具结果，因此未能压缩上下文。请保存会话或恢复可写的会话存储，然后重试。", .ja = "過去のツール結果を保存できないため、コンテキストを圧縮できませんでした。セッションを保存するか、セッションストレージを書き込み可能にしてから再試行してください。" },
    .stream_interrupted = Translation{ .en = "provider response ended before completion", .zh = "提供商响应在完成前结束", .ja = "プロバイダーの応答が完了前に終了しました" },
    .invalid_provider_stream = Translation{ .en = "The provider returned an invalid streaming response. Check the configured provider protocol or try a different model. If the problem persists, check the provider logs for this request.", .zh = "提供商返回了无效的流式响应。请检查配置的提供商协议或尝试其他模型。如果问题持续，请查看提供商针对本次请求的日志。", .ja = "プロバイダーが無効なストリーミング応答を返しました。設定したプロトコルを確認するか、別のモデルをお試しください。問題が続く場合は、このリクエストのプロバイダーログを確認してください。" },
    .json_incomplete = Translation{ .en = "incomplete JSON or internal response while parsing data", .zh = "解析数据时遇到不完整的 JSON 或内部响应", .ja = "データ解析中に不完全な JSON または内部応答を検出しました" },
    .json_syntax = Translation{ .en = "invalid JSON syntax while parsing data", .zh = "解析数据时遇到无效的 JSON 语法", .ja = "データ解析中に無効な JSON 構文を検出しました" },
    .json_missing = Translation{ .en = "required field missing while parsing data", .zh = "解析数据时缺少必填字段", .ja = "データ解析中に必須フィールドの欠落を検出しました" },
    .json_enum = Translation{ .en = "invalid enum value while parsing data", .zh = "解析数据时遇到无效的枚举值", .ja = "データ解析中に無効な列挙値を検出しました" },
    .json_unknown = Translation{ .en = "unexpected field while parsing data", .zh = "解析数据时遇到意外字段", .ja = "データ解析中に予期しないフィールドを検出しました" },
    .mcp_input_timeout = Translation{ .en = "MCP elicitation timed out while user input was pending", .zh = "MCP 信息征询在等待用户输入时超时", .ja = "ユーザー入力の待機中に MCP の情報要求がタイムアウトしました" },
});

pub const Msg = Messages.Msg;
pub const text = Messages.text;
pub const format = Messages.format;
