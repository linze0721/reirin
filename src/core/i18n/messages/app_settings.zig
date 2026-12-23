const catalog = @import("../catalog.zig");
const Translation = catalog.Translation;

/// Human-only app settings, picker, and provider setup messages. Protocol ids,
/// command syntax, persisted configuration, and model-facing text stay unchanged.
pub const Messages = catalog.Catalog(.{
    .load_sessions_failed = Translation{ .en = "unable to load more saved sessions: {s}", .zh = "无法加载更多已保存的会话：{s}", .ja = "保存済みセッションを追加で読み込めません: {s}" },
    .resume_session_failed = Translation{ .en = "Unable to resume selected session.", .zh = "无法恢复所选会话。", .ja = "選択したセッションを再開できません。" },
    .model_usage = Translation{ .en = "usage: /model <id> <effort> [normal|fast]", .zh = "用法：/model <id> <effort> [normal|fast]", .ja = "使い方: /model <id> <effort> [normal|fast]" },
    .mcp_prompts_dismissed = Translation{ .en = "Project MCP approval prompts dismissed for this process.", .zh = "已在当前进程中关闭项目 MCP 批准提示。", .ja = "このプロセスではプロジェクト MCP の承認プロンプトを閉じました。" },
    .clear_draft_before_switch = Translation{ .en = "submit or clear the draft before switching sessions", .zh = "切换会话前请提交或清除草稿", .ja = "セッションを切り替える前に下書きを送信または消去してください" },
    .background_needs_draft = Translation{ .en = "Type a message before starting a new foreground turn with Ctrl+B.", .zh = "请先输入消息，再按 Ctrl+B 启动新的前台轮次。", .ja = "Ctrl+B で新しいフォアグラウンドターンを開始する前に、メッセージを入力してください。" },
    .provider_finish_work = Translation{ .en = "Finish active work before adding a provider.", .zh = "请先完成当前工作，再添加提供商。", .ja = "進行中の作業を終えてからプロバイダーを追加してください。" },
    .provider_cancelled = Translation{ .en = "Provider addition cancelled. Settings are unchanged.", .zh = "已取消添加提供商。设置未更改。", .ja = "プロバイダーの追加をキャンセルしました。設定は変更されていません。" },
    .provider_added = Translation{ .en = "Added provider {s}. Default model: {s}. To use it, run /provider {s}.", .zh = "已添加提供商 {s}。默认模型：{s}。要使用它，请运行 /provider {s}。", .ja = "プロバイダー {s} を追加しました。既定のモデル: {s}。使うには /provider {s} を実行してください。" },
    .provider_save_uncertain = Translation{ .en = "The provider may already be saved. Inspect ~/.reirin/settings.json and restart reirin before retrying.", .zh = "提供商可能已保存。请检查 ~/.reirin/settings.json 并重启 reirin 后再重试。", .ja = "プロバイダーは既に保存されている可能性があります。~/.reirin/settings.json を確認し、reirin を再起動してから再試行してください。" },
    .invalid_provider_id = Translation{ .en = "Use a name that starts with a letter and contains only letters, digits, - or _.", .zh = "名称须以字母开头，且只能包含字母、数字、- 或 _。", .ja = "名前は英字で始め、英字・数字・-・_ だけを使ってください。" },
    .reserved_provider_id = Translation{ .en = "That provider name is reserved. Choose another name.", .zh = "该提供商名称为保留名称。请选择其他名称。", .ja = "そのプロバイダー名は予約されています。別の名前を選んでください。" },
    .provider_exists = Translation{ .en = "A provider named that already exists. Choose another name.", .zh = "已存在同名提供商。请选择其他名称。", .ja = "同じ名前のプロバイダーが既にあります。別の名前を選んでください。" },
    .invalid_base_url = Translation{ .en = "Enter the API prefix as an http(s):// URL without a user name, password, query or #fragment.", .zh = "请输入 http(s):// 形式的 API 前缀，不含用户名、密码、查询参数或 #片段。", .ja = "API のプレフィックスを http(s):// の URL で入力してください。ユーザー名・パスワード・クエリ・#フラグメントは含めません。" },
    .insecure_base_url = Translation{ .en = "Use https://. Plain http:// works only for localhost and other loopback hosts.", .zh = "请使用 https://。http:// 仅适用于 localhost 等回环主机。", .ja = "https:// を使ってください。http:// は localhost などのループバックホストでのみ使えます。" },
    .missing_api_key = Translation{ .en = "Enter the API key.", .zh = "请输入 API 密钥。", .ja = "API キーを入力してください。" },
    .invalid_api_key = Translation{ .en = "API keys must be visible ASCII without spaces, up to 4096 bytes.", .zh = "API 密钥必须由不含空格的可见 ASCII 字符组成，最多 4096 字节。", .ja = "API キーは空白を含まない表示可能な ASCII 文字で、4096 バイト以内にしてください。" },
    .private_key_directory = Translation{ .en = "Could not save the API key: ~/.reirin must be a private directory. Settings are unchanged.", .zh = "无法保存 API 密钥：~/.reirin 必须为私有目录。设置未更改。", .ja = "API キーを保存できませんでした: ~/.reirin は非公開ディレクトリである必要があります。設定は変更されていません。" },
    .key_store_failed = Translation{ .en = "Could not save the API key to ~/.reirin/credentials.json. Settings are unchanged.", .zh = "无法将 API 密钥保存到 ~/.reirin/credentials.json。设置未更改。", .ja = "API キーを ~/.reirin/credentials.json に保存できませんでした。設定は変更されていません。" },
    .invalid_model_id = Translation{ .en = "Enter a nonempty model ID without control characters or surrounding whitespace.", .zh = "请输入非空的模型 ID，不得包含控制字符或首尾空白。", .ja = "空でないモデル ID を入力してください。制御文字や前後の空白は使用できません。" },
    .provider_limit = Translation{ .en = "A field is too long or the provider limit has been reached (32 connections).", .zh = "字段过长，或已达到提供商数量上限（32 个连接）。", .ja = "入力項目が長すぎるか、プロバイダーの上限（32 接続）に達しています。" },
    .provider_add_failed = Translation{ .en = "Could not add the provider. Existing connections and selection are unchanged.", .zh = "无法添加提供商。现有连接和选择未更改。", .ja = "プロバイダーを追加できませんでした。既存の接続と選択は変更されていません。" },
    .provider_discovery_missing_key = Translation{ .en = "Cannot discover provider models without its API key. Enter the key or set the configured environment variable.", .zh = "没有 API 密钥，无法发现提供商模型。请输入密钥或设置已配置的环境变量。", .ja = "API キーがないためモデルを取得できません。キーを入力するか、設定した環境変数を指定してください。" },
    .provider_discovery_unauthorized = Translation{ .en = "The provider rejected the model list request. Check the API key and its access to models.", .zh = "提供商拒绝了模型列表请求。请检查 API 密钥及其模型访问权限。", .ja = "プロバイダーがモデル一覧の取得を拒否しました。API キーとモデルへのアクセス権を確認してください。" },
    .provider_discovery_unavailable = Translation{ .en = "Could not fetch models from the provider. Check the base URL, network connection, and whether the provider exposes a model list.", .zh = "无法获取提供商的模型列表。请检查基础 URL、网络连接，以及提供商是否支持列出模型。", .ja = "プロバイダーのモデル一覧を取得できませんでした。ベース URL、ネットワーク接続、モデル一覧の対応状況を確認してください。" },
    .provider_discovery_invalid_response = Translation{ .en = "The provider returned an invalid model list. Check the selected protocol and base URL.", .zh = "提供商返回了无效的模型列表。请检查所选协议和基础 URL。", .ja = "モデル一覧の形式が無効です。選択したプロトコルとベース URL を確認してください。" },
    .provider_discovery_empty = Translation{ .en = "The provider returned no usable models. Check the account's model access.", .zh = "提供商未返回可用模型。请检查账户的模型访问权限。", .ja = "使用できるモデルがありません。アカウントのモデルへのアクセス権を確認してください。" },
    .back = Translation{ .en = "Back", .zh = "返回", .ja = "戻る" },
    .back_description = Translation{ .en = "Return to the previous field", .zh = "返回上一个字段", .ja = "前の入力項目に戻る" },
    .chat_completions_description = Translation{ .en = "OpenAI-compatible Chat Completions API", .zh = "兼容 OpenAI 的 Chat Completions API", .ja = "OpenAI 互換の Chat Completions API" },
    .responses_description = Translation{ .en = "OpenAI Responses API", .zh = "OpenAI Responses API", .ja = "OpenAI Responses API" },
    .messages_description = Translation{ .en = "Anthropic Messages API", .zh = "Anthropic Messages API", .ja = "Anthropic Messages API" },
    .bearer_description = Translation{ .en = "Authorization: Bearer with an API key", .zh = "在 Authorization: Bearer 中使用 API 密钥", .ja = "API キーを Authorization: Bearer で送信" },
    .api_key_description = Translation{ .en = "x-api-key header with an API key", .zh = "在 x-api-key 标头中使用 API 密钥", .ja = "API キーを x-api-key ヘッダーで送信" },
    .no_auth_description = Translation{ .en = "No credentials, for example a local server", .zh = "无需凭据，例如本地服务器", .ja = "認証情報なし（ローカルサーバーなど）" },
    .save_provider = Translation{ .en = "Save provider", .zh = "保存提供商", .ja = "プロバイダーを保存" },
    .save_provider_description = Translation{ .en = "Fetch the default model and save this connection without changing the current selection", .zh = "获取默认模型并保存连接，不更改当前选择", .ja = "既定のモデルを取得し、現在の選択を変えずに接続を保存" },
    .review_fields = Translation{ .en = "Review or edit the fields", .zh = "检查或编辑字段", .ja = "入力項目を確認または編集" },
    .cancel = Translation{ .en = "Cancel", .zh = "取消", .ja = "キャンセル" },
    .discard_draft = Translation{ .en = "Discard this draft", .zh = "放弃此草稿", .ja = "この下書きを破棄" },
    .key_hint = Translation{ .en = "  key {s}", .zh = "  密钥 {s}", .ja = "  キー {s}" },
    .provider_title = Translation{ .en = "Add provider", .zh = "添加提供商", .ja = "プロバイダーを追加" },
    .provider_confirm = Translation{ .en = "Confirm", .zh = "确认", .ja = "確認" },
    .confirm_name = Translation{ .en = "name", .zh = "名称", .ja = "名前" },
    .confirm_protocol = Translation{ .en = "protocol", .zh = "协议", .ja = "プロトコル" },
    .confirm_base_url = Translation{ .en = "base URL", .zh = "基础 URL", .ja = "ベース URL" },
    .confirm_auth = Translation{ .en = "auth", .zh = "认证", .ja = "認証" },
    .provider_name = Translation{ .en = "Name", .zh = "名称", .ja = "名前" },
    .provider_name_description = Translation{ .en = "A short name for this connection, such as openrouter. Letters, digits, - and _.", .zh = "为此连接起一个简短的名称，可用字母、数字、- 和 _，例如 openrouter。", .ja = "この接続の短い名前。英字・数字・-・_ が使えます（例: openrouter）。" },
    .provider_protocol = Translation{ .en = "Protocol", .zh = "协议", .ja = "プロトコル" },
    .provider_protocol_description = Translation{ .en = "The API format this server speaks.", .zh = "该服务器使用的 API 格式。", .ja = "このサーバーが使う API 形式。" },
    .provider_base_url = Translation{ .en = "Base URL", .zh = "基础 URL", .ja = "ベース URL" },
    .provider_anthropic_url_description = Translation{ .en = "For example https://api.anthropic.com (without /v1/messages).", .zh = "例如 https://api.anthropic.com（不含 /v1/messages）。", .ja = "例: https://api.anthropic.com（/v1/messages は含めない）。" },
    .provider_base_url_description = Translation{ .en = "API prefix, for example https://api.openai.com/v1 or http://localhost:11434/v1.", .zh = "API 前缀，例如 https://api.openai.com/v1 或 http://localhost:11434/v1。", .ja = "API のプレフィックス。例: https://api.openai.com/v1 または http://localhost:11434/v1。" },
    .provider_auth = Translation{ .en = "Authentication", .zh = "认证", .ja = "認証" },
    .provider_auth_description = Translation{ .en = "How requests to this server are authenticated.", .zh = "向该服务器发送请求时的认证方式。", .ja = "このサーバーへのリクエストの認証方法。" },
    .provider_auth_summary = Translation{ .en = "Auth", .zh = "认证", .ja = "認証" },
    .provider_api_key = Translation{ .en = "API key", .zh = "API 密钥", .ja = "API キー" },
    .provider_api_key_description = Translation{ .en = "Paste the key. It stays hidden and is saved to ~/.reirin/credentials.json, never to settings.json.", .zh = "粘贴密钥。密钥会隐藏显示，并保存到 ~/.reirin/credentials.json，不会写入 settings.json。", .ja = "キーを貼り付けてください。非表示のまま ~/.reirin/credentials.json に保存され、settings.json には書き込まれません。" },
    .provider_auth_key_summary = Translation{ .en = "{s} key {s}", .zh = "{s} 密钥 {s}", .ja = "{s} キー {s}" },
    .add_provider = Translation{ .en = "Add provider…", .zh = "添加提供商…", .ja = "プロバイダーを追加…" },
    .current = Translation{ .en = "current", .zh = "当前", .ja = "現在" },
    .new_connection = Translation{ .en = "new connection", .zh = "新连接", .ja = "新しい接続" },
});

pub const Msg = Messages.Msg;
pub const text = Messages.text;
pub const format = Messages.format;

pub fn modelDiscoveryError(err: anyerror) ?Msg {
    return switch (err) {
        error.ModelDiscoveryMissingCredential => .provider_discovery_missing_key,
        error.ModelDiscoveryUnauthorized => .provider_discovery_unauthorized,
        error.ModelDiscoveryUnavailable => .provider_discovery_unavailable,
        error.ModelDiscoveryInvalidResponse => .provider_discovery_invalid_response,
        error.ModelDiscoveryEmpty => .provider_discovery_empty,
        else => null,
    };
}

pub fn modelDiscoveryMessage(locale: @import("../i18n.zig").Locale, err: anyerror) ?[]const u8 {
    const id = modelDiscoveryError(err) orelse return null;
    return switch (id) {
        inline else => |message| text(locale, message),
    };
}
