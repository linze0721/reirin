const catalog = @import("../catalog.zig");
const Translation = catalog.Translation;

pub const Messages = catalog.Catalog(.{
    .animations_label = Translation{
        .en = "Animations",
        .zh = "动画",
        .ja = "アニメーション",
    },
    .animations_description = Translation{
        .en = "Choose how much live activity indicators animate",
        .zh = "选择实时活动指示的动画程度",
        .ja = "実行中の表示をどの程度アニメーションさせるかを選択",
    },
    .animations_off_description = Translation{
        .en = "Show static activity glyphs and no animated feedback",
        .zh = "显示静态活动符号，不显示动画反馈",
        .ja = "動作中の記号を静止表示し、アニメーションによる表示を行いません",
    },
    .animations_subtle_description = Translation{
        .en = "Animate spinners, pulses and the stream caret; completion feedback stays static",
        .zh = "为加载指示、呼吸效果和流式光标添加动画；完成反馈保持静态",
        .ja = "スピナー、明滅、ストリームのカーソルをアニメーションし、完了表示は静止したままにします",
    },
    .animations_full_description = Translation{
        .en = "Animate everything subtle does, plus short transitions",
        .zh = "包含轻柔级别的全部动画，并加入简短过渡效果",
        .ja = "控えめの全アニメーションに加えて、短いトランジションも表示します",
    },
    .model_label = Translation{
        .en = "Model",
        .zh = "模型",
        .ja = "モデル",
    },
    .model_description = Translation{
        .en = "Choose the model used for new turns",
        .zh = "选择新轮次使用的模型",
        .ja = "新しいターンに使用するモデルを選択",
    },
    .review_model_label = Translation{
        .en = "Review model",
        .zh = "审查模型",
        .ja = "審査モデル",
    },
    .review_model_description = Translation{
        .en = "Choose the model that checks actions before they run",
        .zh = "选择在操作执行前检查操作的模型",
        .ja = "実行前に操作を確認するモデルを選択",
    },
    .prompt_correction_label = Translation{
        .en = "Prompt correction",
        .zh = "提示词纠正",
        .ja = "プロンプト修正",
    },
    .prompt_correction_description = Translation{
        .en = "Correct spelling and grammar before sending without changing meaning; off by default",
        .zh = "发送前纠正拼写和语法，保持原意；默认关闭",
        .ja = "送信前に意味を変えずに誤字や文法を修正します。既定ではオフ",
    },
    .effort_label = Translation{
        .en = "Effort",
        .zh = "推理强度",
        .ja = "推論の強度",
    },
    .effort_description = Translation{
        .en = "Choose the reasoning level requested from the current model",
        .zh = "选择向当前模型请求的推理强度",
        .ja = "現在のモデルに要求する推論の強度を選択",
    },
    .output_style_label = Translation{
        .en = "Reply style",
        .zh = "回复风格",
        .ja = "返信スタイル",
    },
    .output_style_description = Translation{
        .en = "Choose how replies are phrased",
        .zh = "选择回复的表达风格",
        .ja = "返信の表現スタイルを選択",
    },
    .review_engine_label = Translation{
        .en = "Review engine",
        .zh = "审查引擎",
        .ja = "審査エンジン",
    },
    .review_engine_description = Translation{
        .en = "Cloud review sends each reviewed action, its target paths or command, bounded excerpts of earlier tool results, and your recent requests to your reirin gateway, which forwards them to its decision service. Model review is recommended: in evaluation, cloud review caught every prompt injection and allowed actions you asked for, but missed a production table wipe you did not ask for and held one unrequested tool call that model review allowed.",
        .zh = "云端审查会把每个待审查的操作、其目标路径或命令、先前工具结果的有限摘录以及你最近的请求发送到你的 reirin 网关，再由网关转发给其决策服务。推荐使用模型审查：评估中，云端审查拦下了所有提示注入，并放行了你明确要求的操作，但漏掉了一次你未要求的生产数据表清空，并拦下了一次模型审查会放行的、你未要求的工具调用。",
        .ja = "クラウド審査では、審査する各操作、その対象パスまたはコマンド、以前のツール結果の限られた抜粋、最近のリクエストを reirin ゲートウェイに送信し、ゲートウェイがそれらを自身の判断サービスに転送します。モデル審査を推奨します。評価では、クラウド審査はすべてのプロンプトインジェクションを検出し、あなたが依頼した操作を許可しましたが、依頼されていない本番テーブルの全削除を見逃し、モデル審査が許可した依頼されていないツール呼び出しを 1 件保留しました。",
    },
    .compaction_label = Translation{
        .en = "Compaction",
        .zh = "上下文压缩",
        .ja = "コンテキスト圧縮",
    },
    .compaction_description = Translation{
        .en = "Choose how older history is compacted when context fills",
        .zh = "选择上下文满时压缩旧历史的方式",
        .ja = "コンテキストが埋まったときに古い履歴を圧縮する方法を選択",
    },
    .snapcompact_overflow_label = Translation{
        .en = "Overflow handling",
        .zh = "超出容量时的处理",
        .ja = "画像に収まらない履歴の処理",
    },
    .snapcompact_overflow_description = Translation{
        .en = "Choose what happens to old history that does not fit in the images",
        .zh = "选择如何处理放不进图像的旧记录",
        .ja = "画像に収まらない古い履歴の扱いを選択",
    },
    .auto_compaction_label = Translation{
        .en = "Automatic compaction",
        .zh = "自动压缩上下文",
        .ja = "コンテキストの自動圧縮",
    },
    .auto_compaction_description = Translation{
        .en = "Compact history ahead of time; overflow is still handled when off",
        .zh = "提前压缩记录；关闭后仍会处理超出的内容",
        .ja = "履歴を早めに圧縮します。オフにしても上限を超えた場合は対処します",
    },
    .compaction_trigger_k_label = Translation{
        .en = "Compaction threshold",
        .zh = "压缩阈值",
        .ja = "圧縮を始める量",
    },
    .compaction_trigger_k_description = Translation{
        .en = "Set the context size that triggers compaction, in thousands of tokens; leave empty for 80%",
        .zh = "设置触发压缩的上下文大小，单位为千词元；留空使用 80%",
        .ja = "圧縮を始めるコンテキストの量を千トークン単位で設定します。空欄なら 80% です",
    },
    .requires_auto_compaction_on = Translation{
        .en = "requires Automatic compaction",
        .zh = "需开启自动压缩上下文",
        .ja = "自動圧縮をオンにしてください",
    },
    .compaction_trigger_k_prompt = Translation{
        .en = "Compaction threshold in thousands of tokens. Current: {s}. Enter 1 to 10000, or leave empty for 80%.",
        .zh = "压缩阈值，单位为千词元。当前：{s}。输入 1 至 10000，或留空使用 80%。",
        .ja = "圧縮を始める量（千トークン単位）。現在: {s}。1 から 10000 を入力するか、空欄にして 80% を使います。",
    },
    .compaction_trigger_k_invalid = Translation{
        .en = "Enter a whole number from 1 to 10000 in thousands of tokens, or leave empty for 80%. The previous value is unchanged.",
        .zh = "请输入 1 至 10000 的整数，单位为千词元；留空使用 80%。原值未更改。",
        .ja = "千トークン単位で 1 から 10000 の整数を入力するか、空欄にして 80% を使ってください。以前の値は変更されていません。",
    },
    .tool_call_mode_label = Translation{
        .en = "Tool call mode",
        .zh = "工具调用模式",
        .ja = "ツール呼び出しモード",
    },
    .tool_call_mode_description = Translation{
        .en = "Choose whether the model calls tools directly or writes code to call them",
        .zh = "选择让模型直接调用工具，还是编写代码调用工具",
        .ja = "モデルがツールを直接呼び出すか、コードを書いて呼び出すかを選択",
    },
    .computer_use_label = Translation{
        .en = "Computer use",
        .zh = "电脑操作",
        .ja = "コンピューター操作",
    },
    .computer_use_description = Translation{
        .en = "When on, reirin gets desktop control tools for paired machines (reirin computer pair)",
        .zh = "开启后，reirin 可获得操作已配对机器的桌面控制工具（reirin computer pair）",
        .ja = "オンにすると、reirin はペアリング済みマシンのデスクトップ操作ツールを使えます（reirin computer pair）",
    },
    .computer_virtual_desktop_label = Translation{
        .en = "Hidden desktop",
        .zh = "隐藏桌面",
        .ja = "非表示のデスクトップ",
    },
    .computer_virtual_desktop_description = Translation{
        .en = "Use a hidden Windows desktop with a live preview instead of the user's desktop; requires a compatible Windows agent",
        .zh = "使用带实时预览的隐藏 Windows 桌面，而非用户桌面；需要兼容的 Windows 代理",
        .ja = "ユーザーのデスクトップではなくライブプレビュー付きの非表示 Windows デスクトップを使います。対応する Windows エージェントが必要です",
    },
    .computer_native_tools_label = Translation{
        .en = "Vendor computer tool",
        .zh = "模型提供方的电脑操作工具",
        .ja = "提供元のコンピューター操作ツール",
    },
    .computer_native_tools_description = Translation{
        .en = "Let supported models use their vendor's tool to control a paired computer",
        .zh = "让支持的模型使用提供方的工具操作已配对的电脑",
        .ja = "対応モデルが提供元のツールでペアリング済みのコンピューターを操作できるようにします",
    },
    .code_language_label = Translation{
        .en = "Code language",
        .zh = "代码语言",
        .ja = "コード言語",
    },
    .code_language_description = Translation{
        .en = "Choose the language used for code actions",
        .zh = "选择代码操作使用的语言",
        .ja = "コード操作に使用する言語を選択",
    },
    .code_llm_model_label = Translation{
        .en = "Code model",
        .zh = "代码模型",
        .ja = "コード用モデル",
    },
    .code_llm_model_description = Translation{
        .en = "Choose the model that code can call. Default uses the current conversation model.",
        .zh = "选择代码可以调用的模型。默认使用当前对话模型。",
        .ja = "コードから呼び出すモデルを選択します。既定では現在の会話モデルを使います。",
    },
    .code_llm_model_default_description = Translation{
        .en = "Use the active session model and provider for code-action LLM calls",
        .zh = "使用当前会话的模型和提供方执行代码操作中的 LLM 调用",
        .ja = "現在のセッションのモデルとプロバイダーでコード操作内の LLM を呼び出す",
    },
    .speculation_label = Translation{
        .en = "Speculative reads",
        .zh = "推测读取",
        .ja = "先行読み取り",
    },
    .speculation_description = Translation{
        .en = "Start eligible reads while a code action streams, only when existing permissions already allow them (default: on)",
        .zh = "在代码操作流式生成时提前启动符合条件且已获许可的读取（默认开启）",
        .ja = "コード操作のストリーミング中に、既存の権限で許可されている対象の読み取りを先行します（既定で有効）",
    },
    .fast_mode_label = Translation{
        .en = "Fast mode",
        .zh = "快速模式",
        .ja = "高速モード",
    },
    .fast_mode_description = Translation{
        .en = "Request the provider's fast mode when the model supports it",
        .zh = "在模型支持时请求提供商的快速模式",
        .ja = "モデルが対応している場合に提供元の高速モードを要求",
    },
    .fast_mode_unsupported_description = Translation{
        .en = "The current model/provider does not offer fast-mode control",
        .zh = "当前模型/提供商不提供快速模式开关",
        .ja = "現在のモデル・提供元では高速モードの切り替えは利用できません",
    },
    .fast_mode_unsupported_enabled_description = Translation{
        .en = "The current model/provider does not offer fast-mode control; you can turn off the saved preference",
        .zh = "当前模型/提供商不提供快速模式开关；你仍可关闭已保存的快速模式偏好",
        .ja = "現在のモデル・提供元では高速モードの切り替えは利用できませんが、保存済みの高速モード設定をオフにできます",
    },
    .permission_mode_label = Translation{
        .en = "Permission mode",
        .zh = "权限模式",
        .ja = "権限モード",
    },
    .permission_mode_description = Translation{
        .en = "Choose how actions that need approval are handled",
        .zh = "选择如何处理需要批准的操作",
        .ja = "承認が必要な操作の扱いを選択",
    },
    .session_search_label = Translation{
        .en = "Session search",
        .zh = "会话搜索",
        .ja = "セッション検索",
    },
    .session_search_description = Translation{
        .en = "Search past reirin, omp, Codex, Claude Code and opencode sessions across all projects through the gateway; requires gateway login; off by default",
        .zh = "通过网关搜索所有项目中过往的 reirin、omp、Codex、Claude Code 和 opencode 会话；需要登录网关；默认关闭",
        .ja = "ゲートウェイで全プロジェクトの過去の reirin、omp、Codex、Claude Code、opencode セッションを検索します。ログインが必要。既定ではオフ",
    },
    .telemetry_enabled_label = Translation{
        .en = "Telemetry",
        .zh = "遥测",
        .ja = "テレメトリー",
    },
    .telemetry_enabled_description = Translation{
        .en = "Upload diagnostic metadata to the configured gateway. Off by default. Local logs remain enabled.",
        .zh = "将诊断元数据上传到已配置的网关。默认关闭。本地日志仍保持启用。",
        .ja = "診断メタデータを設定済みゲートウェイにアップロードします。既定ではオフ。ローカルログは引き続き記録されます。",
    },
    .telemetry_content_label = Translation{
        .en = "Telemetry content",
        .zh = "遥测内容",
        .ja = "テレメトリーの内容",
    },
    .telemetry_content_description = Translation{
        .en = "Include masked prompts, model output, and tool content in telemetry. Off by default.",
        .zh = "在遥测中包含已脱敏的提示词、模型输出和工具内容。默认关闭。",
        .ja = "マスキング済みのプロンプト、モデル出力、ツールの内容をテレメトリーに含めます。既定ではオフ。",
    },
    .session_search_gateway_required = Translation{
        .en = "Session search requires a configured gateway with a usable token. Log in with /login.",
        .zh = "会话搜索需要已配置且具有可用令牌的网关。请使用 /login 登录。",
        .ja = "セッション検索には、有効なトークンを持つ設定済みゲートウェイが必要です。/login でログインしてください。",
    },
    .architecture_label = Translation{
        .en = "Architecture reports",
        .zh = "架构报告",
        .ja = "アーキテクチャレポート",
    },
    .architecture_description = Translation{
        .en = "Expose the gateway architecture and change-impact report tool; requires gateway login; off by default",
        .zh = "启用网关架构映射与变更影响报告工具；需要登录网关；默认关闭",
        .ja = "ゲートウェイのアーキテクチャ・変更影響レポートツールを有効にします。ログインが必要。既定ではオフ",
    },
    .architecture_gateway_required = Translation{
        .en = "Architecture reports require a configured gateway with a usable token. Log in with /login.",
        .zh = "架构报告需要已配置且具有可用令牌的网关。请使用 /login 登录。",
        .ja = "アーキテクチャレポートには、有効なトークンを持つ設定済みゲートウェイが必要です。/login でログインしてください。",
    },
    .shinu_label = Translation{
        .en = "Remote sandbox (shinu)",
        .zh = "远程沙箱（shinu）",
        .ja = "リモートサンドボックス（shinu）",
    },
    .shinu_description = Translation{
        .en = "Expose the shinu isolated remote VM tool through the gateway; requires gateway login; off by default",
        .zh = "通过网关启用 shinu 远程隔离虚拟机工具；需要登录网关；默认关闭",
        .ja = "ゲートウェイ経由で shinu 隔離リモート VM ツールを有効にします。ログインが必要。既定ではオフ",
    },
    .shinu_gateway_required = Translation{
        .en = "Remote sandbox (shinu) requires a configured gateway with a usable token. Log in with /login.",
        .zh = "远程沙箱（shinu）需要已配置且具有可用令牌的网关。请使用 /login 登录。",
        .ja = "リモートサンドボックス（shinu）には、有効なトークンを持つ設定済みゲートウェイが必要です。/login でログインしてください。",
    },
    .progress_tracker_label = Translation{
        .en = "Async progress tracker",
        .zh = "异步进度追踪器",
        .ja = "非同期進捗トラッカー",
    },
    .progress_tracker_description = Translation{
        .en = "Run the background side agent that maintains the live progress checklist during turns; off by default",
        .zh = "回合期间在后台运行旁路代理以维护实时进度清单；默认关闭",
        .ja = "ターン中にリアルタイムの進捗チェックリストを更新するバックグラウンドのサイドエージェントを実行します。既定ではオフ",
    },
    .cot_review_label = Translation{
        .en = "Reasoning review",
        .zh = "推理检查",
        .ja = "推論の見直し",
    },
    .cot_review_description = Translation{
        .en = "Review model reasoning through the gateway before actions are released; requires gateway login; off by default",
        .zh = "在释放动作前通过网关检查模型推理；需要登录网关；默认关闭",
        .ja = "アクションを実行する前にゲートウェイでモデルの推論を見直します。ログインが必要。既定ではオフ",
    },
    .cot_review_gateway_required = Translation{
        .en = "Reasoning review requires a configured gateway with a usable token. Log in with /login.",
        .zh = "推理检查需要已配置且具有可用令牌的网关。请使用 /login 登录。",
        .ja = "推論の見直しには、有効なトークンを持つ設定済みゲートウェイが必要です。/login でログインしてください。",
    },
    .gateway_required_short = Translation{
        .en = "requires gateway login",
        .zh = "需要登录 gateway",
        .ja = "gateway へのログインが必要",
    },
    .requires_compaction_snapcompact = Translation{
        .en = "requires Compaction: Image archive",
        .zh = "需将上下文压缩设为图像存档",
        .ja = "コンテキスト圧縮を画像アーカイブにすると設定できます",
    },
    .requires_tool_call_mode_code = Translation{
        .en = "requires Tool call mode: Write code to call tools",
        .zh = "需将工具调用模式设为编写代码调用工具",
        .ja = "ツール呼び出しモードをコードを書いてツールを呼び出す設定にすると変更できます",
    },
    .requires_computer_use_on = Translation{
        .en = "requires Computer use on",
        .zh = "需先开启电脑操作",
        .ja = "コンピューター操作をオンにすると設定できます",
    },
    .requires_permission_mode_auto = Translation{
        .en = "requires Permission mode: Auto-review",
        .zh = "需将权限模式设为自动审查",
        .ja = "権限モードを自動審査にすると設定できます",
    },
    .sound_level_label = Translation{
        .en = "Sound",
        .zh = "声音",
        .ja = "サウンド",
    },
    .sound_level_description = Translation{
        .en = "Choose which events produce sounds or terminal bells",
        .zh = "选择哪些事件触发提示音或终端响铃",
        .ja = "通知音や端末ベルを鳴らすイベントを選択",
    },
    .theme_label = Translation{
        .en = "Theme",
        .zh = "主题",
        .ja = "テーマ",
    },
    .theme_description = Translation{
        .en = "Choose a light or dark theme, or follow your system setting",
        .zh = "选择浅色或深色主题，也可以跟随系统设置",
        .ja = "ライト・ダークのテーマを選ぶか、システム設定に合わせます",
    },
    .remote_category = Translation{
        .en = "Remote",
        .zh = "远程",
        .ja = "リモート",
    },
    .daemon_autostart_label = Translation{
        .en = "Start at login",
        .zh = "登录时启动",
        .ja = "ログイン時に起動",
    },
    .daemon_autostart_description = Translation{
        .en = "Start reirin in the background when you log in so it is available remotely",
        .zh = "登录时在后台启动 reirin，以便远程访问",
        .ja = "ログイン時に reirin をバックグラウンドで起動し、リモートから利用できるようにします",
    },
    .daemon_autostart_unavailable = Translation{
        .en = "Could not read the Start at login setting",
        .zh = "无法读取登录时启动的设置",
        .ja = "ログイン時に起動する設定を読み取れませんでした",
    },
    .remote_access_label = Translation{
        .en = "Remote access",
        .zh = "远程访问",
        .ja = "リモートアクセス",
    },
    .remote_access_description = Translation{
        .en = "Let other devices signed in to your account connect to and control this machine",
        .zh = "允许登录同一账户的其他设备连接并控制这台电脑",
        .ja = "同じアカウントにサインインしている他のデバイスからこのマシンに接続し、操作できるようにします",
    },
    .update_check_label = Translation{
        .en = "Update check",
        .zh = "更新检查",
        .ja = "更新の確認",
    },
    .update_check_description = Translation{
        .en = "Check for a new version at startup",
        .zh = "启动时检查是否有新版本",
        .ja = "起動時に新しいバージョンがあるか確認",
    },
    .prompt_history_label = Translation{
        .en = "Prompt history",
        .zh = "提示历史",
        .ja = "プロンプト履歴",
    },
    .prompt_history_description = Translation{
        .en = "Save accepted prompts and slash commands for composer history",
        .zh = "保存已提交的提示和斜杠命令，供输入框历史记录使用",
        .ja = "送信済みのプロンプトとスラッシュコマンドを入力欄の履歴に保存",
    },
    .file_snapshots_label = Translation{
        .en = "File snapshots",
        .zh = "文件快照",
        .ja = "ファイルスナップショット",
    },
    .file_snapshots_description = Translation{
        .en = "Choose whether future turns save workspace file checkpoints for `/tree` restore",
        .zh = "选择后续轮次是否保存工作区文件快照，供 `/tree` 恢复使用",
        .ja = "今後のターンで `/tree` 復元用のワークスペースファイルのスナップショットを保存するかを選択",
    },
    .max_agent_steps_label = Translation{
        .en = "Max agent steps",
        .zh = "最大智能体步数",
        .ja = "エージェントの最大ステップ数",
    },
    .max_agent_steps_description = Translation{
        .en = "Project default for model steps per turn in .reirin.json; unlimited saves 0 and unset inherits the next source",
        .zh = ".reirin.json 中每轮模型步数的项目默认值；不限制会保存 0，未设置则沿用下一个来源",
        .ja = ".reirin.json に保存する 1 ターンあたりのモデルステップ数のプロジェクト既定値。無制限は 0 を保存し、未設定は次の設定元を引き継ぎます",
    },
    .max_tool_result_bytes_label = Translation{
        .en = "Max tool result bytes",
        .zh = "工具结果最大字节数",
        .ja = "ツール結果の最大バイト数",
    },
    .max_tool_result_bytes_description = Translation{
        .en = "Project default in .reirin.json for how much of each tool result the model sees; at least 1 KiB",
        .zh = ".reirin.json 中模型可见的单个工具结果大小的项目默认值；至少 1 KiB",
        .ja = ".reirin.json に保存する、モデルが参照できるツール結果サイズのプロジェクト既定値。1 KiB 以上",
    },
    .project_context_label = Translation{
        .en = "Project context",
        .zh = "项目上下文",
        .ja = "プロジェクトコンテキスト",
    },
    .project_context_description = Translation{
        .en = "Project default in .reirin.json for gathering AGENTS.md and other project context into model requests",
        .zh = ".reirin.json 中是否将 AGENTS.md 等项目上下文加入模型请求的项目默认值",
        .ja = ".reirin.json に保存する、AGENTS.md などのプロジェクトコンテキストをモデルへの要求に含めるかのプロジェクト既定値",
    },
    // Display labels, separate from persisted values.
    .value_unset = Translation{
        .en = "Unset",
        .zh = "未设置",
        .ja = "未設定",
    },
    .value_unlimited = Translation{
        .en = "Unlimited",
        .zh = "不限制",
        .ja = "無制限",
    },
    .project_effective = Translation{
        .en = "Effective: {s} ({s})",
        .zh = "生效值：{s}（{s}）",
        .ja = "有効な値: {s}（{s}）",
    },
    .project_effective_overridden = Translation{
        .en = "Effective: {s} ({s}; overrides project)",
        .zh = "生效值：{s}（{s}；覆盖项目设置）",
        .ja = "有効な値: {s}（{s}。プロジェクト設定より優先）",
    },
    .project_source_built_in = Translation{
        .en = "built-in default",
        .zh = "内置默认值",
        .ja = "組み込みの既定値",
    },
    .project_source_project = Translation{
        .en = "from project .reirin.json",
        .zh = "来自项目 .reirin.json",
        .ja = "プロジェクトの .reirin.json から",
    },
    .project_source_profile = Translation{
        .en = "from profile settings",
        .zh = "来自个人设置",
        .ja = "プロファイル設定から",
    },
    .project_source_profile_workspace = Translation{
        .en = "from profile workspace settings",
        .zh = "来自个人设置中的工作区设置",
        .ja = "プロファイルのワークスペース設定から",
    },
    .review_model_provider = Translation{
        .en = "{s}  on {s}",
        .zh = "{s}  提供商 {s}",
        .ja = "{s}  接続先 {s}",
    },
    .review_model_default = Translation{
        .en = "{s} ({s})",
        .zh = "{s} ({s})",
        .ja = "{s} ({s})",
    },
    .value_off = Translation{
        .en = "Off",
        .zh = "关闭",
        .ja = "オフ",
    },
    .value_on = Translation{
        .en = "On",
        .zh = "开启",
        .ja = "オン",
    },
    .value_default = Translation{
        .en = "Default",
        .zh = "默认",
        .ja = "既定",
    },
    .value_auto = Translation{
        .en = "Auto",
        .zh = "自动",
        .ja = "自動",
    },
    .value_ask = Translation{
        .en = "Ask first",
        .zh = "先询问",
        .ja = "事前に確認",
    },
    .value_auto_review = Translation{
        .en = "Auto-review",
        .zh = "自动审查",
        .ja = "自動審査",
    },
    .value_light = Translation{
        .en = "Light",
        .zh = "浅色",
        .ja = "ライト",
    },
    .value_dark = Translation{
        .en = "Dark",
        .zh = "深色",
        .ja = "ダーク",
    },
    .value_full_access = Translation{
        .en = "Full access",
        .zh = "完全访问",
        .ja = "フルアクセス",
    },
    .value_max = Translation{
        .en = "Max",
        .zh = "最大",
        .ja = "最大",
    },
    .value_custom = Translation{
        .en = "Custom",
        .zh = "自定义",
        .ja = "カスタム",
    },
    .value_none = Translation{
        .en = "None",
        .zh = "无",
        .ja = "なし",
    },
    .value_minimal = Translation{
        .en = "Minimal",
        .zh = "最低",
        .ja = "最小",
    },
    .value_low = Translation{
        .en = "Low",
        .zh = "低",
        .ja = "低",
    },
    .value_medium = Translation{
        .en = "Medium",
        .zh = "中",
        .ja = "中",
    },
    .value_high = Translation{
        .en = "High",
        .zh = "高",
        .ja = "高",
    },
    .value_xhigh = Translation{
        .en = "Extra high",
        .zh = "极高",
        .ja = "最高",
    },
    .value_output_style_result_first = Translation{
        .en = "Result first",
        .zh = "结果优先",
        .ja = "結果から",
    },
    .value_output_style_explain = Translation{
        .en = "Explain",
        .zh = "解释说明",
        .ja = "解説",
    },
    .value_output_style_problems_only = Translation{
        .en = "Problems only",
        .zh = "只列问题",
        .ja = "問題点のみ",
    },
    .value_output_style_compare = Translation{
        .en = "Compare options",
        .zh = "比较选项",
        .ja = "選択肢を比較",
    },
    .value_output_style_diagram_first = Translation{
        .en = "Diagram first",
        .zh = "图表优先",
        .ja = "図表から",
    },
    .value_compaction_summary = Translation{
        .en = "Summarize",
        .zh = "摘要",
        .ja = "要約",
    },
    .value_compaction_handoff = Translation{
        .en = "Hand off",
        .zh = "交接",
        .ja = "引き継ぎ",
    },
    .value_compaction_snapcompact = Translation{
        .en = "Image archive",
        .zh = "图像存档",
        .ja = "画像アーカイブ",
    },
    .value_compaction_buffer = Translation{
        .en = "Line buffer",
        .zh = "行级缓冲",
        .ja = "行バッファ",
    },
    .value_snapcompact_overflow_summarize = Translation{
        .en = "Summarize",
        .zh = "总结",
        .ja = "要約",
    },
    .value_snapcompact_overflow_drop = Translation{
        .en = "Drop",
        .zh = "丢弃",
        .ja = "破棄",
    },
    .value_tool_call_mode_native = Translation{
        .en = "Call tools directly",
        .zh = "直接调用工具",
        .ja = "ツールを直接呼び出す",
    },
    .value_tool_call_mode_code = Translation{
        .en = "Write code to call tools",
        .zh = "编写代码调用工具",
        .ja = "コードを書いてツールを呼び出す",
    },
    .value_animations_subtle = Translation{
        .en = "Subtle",
        .zh = "轻柔",
        .ja = "控えめ",
    },
    .value_animations_full = Translation{
        .en = "Full",
        .zh = "完整",
        .ja = "フル",
    },
    .value_review_engine_model = Translation{
        .en = "Model",
        .zh = "模型",
        .ja = "モデル",
    },
    .value_review_engine_cloud = Translation{
        .en = "Cloud",
        .zh = "云端",
        .ja = "クラウド",
    },
    .prompt_correction_off_description = Translation{
        .en = "Send submitted prompts unchanged without a correction model call (default)",
        .zh = "原样发送提交的提示词，不调用纠正模型（默认）",
        .ja = "修正用モデルを呼び出さず、入力したプロンプトをそのまま送信します（既定）",
    },
    .prompt_correction_on_description = Translation{
        .en = "Use a side model call to correct spelling and grammar without changing meaning",
        .zh = "通过额外的模型调用纠正拼写和语法，保持原意",
        .ja = "補助的なモデル呼び出しで意味を変えずに誤字や文法を修正します",
    },
    .file_snapshots_off_description = Translation{
        .en = "Stop saving new file checkpoints from next turn; conversation history and existing checkpoint restores remain available",
        .zh = "从下一轮起停止保存新的文件快照；对话历史和已有快照的恢复仍可使用",
        .ja = "次のターンから新しいファイルスナップショットの保存を停止します。会話履歴と既存スナップショットの復元は引き続き利用できます",
    },
    .file_snapshots_on_description = Translation{
        .en = "Save workspace file checkpoints for `/tree` restore from next turn; conversation history and existing restores are unchanged",
        .zh = "从下一轮起保存工作区文件快照，供 `/tree` 恢复使用；不改变对话历史和已有快照的恢复",
        .ja = "次のターンから `/tree` で復元するワークスペースファイルのスナップショットを保存します。会話履歴と既存スナップショットの復元は変わりません",
    },
    .update_check_off_description = Translation{
        .en = "Do not check for updates at startup; /update still checks on request",
        .zh = "启动时不检查更新；仍可通过 /update 手动检查",
        .ja = "起動時に更新を確認しません。/update で手動確認は引き続き可能です",
    },
    .update_check_on_description = Translation{
        .en = "Check for a new version in the background at startup",
        .zh = "启动时在后台检查是否有新版本",
        .ja = "起動時にバックグラウンドで新しいバージョンがあるか確認します",
    },
    .prompt_history_off_description = Translation{
        .en = "Stop loading and saving composer history; existing saved history and already loaded entries are not erased",
        .zh = "停止加载和保存输入框历史记录；不删除已保存的历史或已加载的条目",
        .ja = "入力欄の履歴の読み込みと保存を停止します。保存済みの履歴や読み込み済みの項目は削除しません",
    },
    .prompt_history_on_description = Translation{
        .en = "Save accepted prompts and slash commands for later recall in the composer",
        .zh = "保存已提交的提示和斜杠命令，以便之后在输入框中调取",
        .ja = "送信済みのプロンプトとスラッシュコマンドを保存し、後で入力欄から呼び出せるようにします",
    },
    .permission_mode_ask_description = Translation{
        .en = "Apply permission rules and existing grants; prompt before unresolved actions that need approval",
        .zh = "应用权限规则和已有授权；尚未获准且需要批准的操作会请求确认",
        .ja = "権限ルールと既存の許可を適用し、承認が必要で未許可の操作について確認します",
    },
    .permission_mode_auto_description = Translation{
        .en = "Apply permission rules first, then review remaining sensitive actions. Hold uncertain or unavailable reviews; explicit ask rules still prompt",
        .zh = "先应用权限规则，再审查其余敏感操作；审查不确定或不可用时暂缓操作，明确要求询问的规则仍会请求确认",
        .ja = "権限ルールを先に適用し、残りの慎重な判断を要する操作を審査します。審査が不確実または利用できない場合は保留し、明示的な確認ルールでは引き続き許可を求めます",
    },
    .permission_mode_full_access_description = Translation{
        .en = "Bypass reirin permission rules and approval checks; tool validation, execution limits, OS permissions and remote authentication still apply",
        .zh = "绕过 reirin 的权限规则和批准检查；工具验证、执行限制、操作系统权限及远程身份验证仍然生效",
        .ja = "reirin の権限ルールと承認チェックを省略します。ツールの検証、実行制限、OS の権限、リモート認証は引き続き適用されます",
    },
    .sound_level_off_description = Translation{
        .en = "Disable reirin's notification sounds and terminal bells",
        .zh = "关闭 reirin 的提示音和终端响铃",
        .ja = "reirin の通知音と端末ベルを無効にします",
    },
    .sound_level_on_description = Translation{
        .en = "Enable completion, attention and ordinary interaction cues; macOS uses sounds, other platforms use terminal bells",
        .zh = "开启完成、需要注意和普通交互的提示；macOS 使用提示音，其他平台使用终端响铃",
        .ja = "完了、注意が必要な場面、通常の操作の通知を有効にします。macOS では通知音を、他の環境では端末ベルを使います",
    },
    .sound_level_max_description = Translation{
        .en = "Include all on-level cues plus draft-cleared and slash-menu-open cues; this adds events, not volume",
        .zh = "在开启级别的全部提示之外，还提示草稿清空和斜杠菜单打开；增加的是提示事件，而非音量",
        .ja = "オンの全通知に加え、下書きの消去とスラッシュメニューの表示も通知します。音量ではなく通知するイベントが増えます",
    },
    .fast_mode_off_description = Translation{
        .en = "Use ordinary inference rather than requesting the provider's fast mode",
        .zh = "使用常规推理，不请求提供商的快速模式",
        .ja = "提供元の高速モードを要求せず、通常の推論を使います",
    },
    .fast_mode_on_description = Translation{
        .en = "Request the provider's fast inference mode when supported; the provider determines its behavior",
        .zh = "在支持时请求提供商的快速推理模式；具体行为由提供商决定",
        .ja = "対応している場合に提供元の高速推論モードを要求します。具体的な挙動は提供元が定めます",
    },
    .effort_default_description = Translation{
        .en = "Use the provider's default reasoning behavior without selecting an explicit tier",
        .zh = "不选择明确的推理档位，使用提供商的默认推理行为",
        .ja = "推論の段階を明示的に選ばず、提供元の既定の推論動作を使います",
    },
    .effort_none_description = Translation{
        .en = "Request no model reasoning when the provider offers this tier",
        .zh = "在提供商提供此档位时，请求模型不进行推理",
        .ja = "提供元がこの段階を提供している場合に、モデルの推論を行わないよう要求します",
    },
    .effort_minimal_description = Translation{
        .en = "Request minimal reasoning; the provider defines this tier's limits",
        .zh = "请求最低强度的推理；此档位的限制由提供商定义",
        .ja = "最小限の推論を要求します。この段階の上限は提供元が定めます",
    },
    .effort_low_description = Translation{
        .en = "Request a low reasoning level rather than medium or high",
        .zh = "请求低强度推理，而非中等或高强度推理",
        .ja = "中程度や高い強度ではなく、低い強度の推論を要求します",
    },
    .effort_medium_description = Translation{
        .en = "Request a middle reasoning level, between low and high",
        .zh = "请求介于低强度和高强度之间的中等强度推理",
        .ja = "低い強度と高い強度の中間の推論を要求します",
    },
    .effort_high_description = Translation{
        .en = "Request a high reasoning level for more extensive model reasoning",
        .zh = "请求高强度推理，让模型进行更充分的推理",
        .ja = "モデルにより多くの推論を行わせるため、高い推論の強度を要求します",
    },
    .effort_xhigh_description = Translation{
        .en = "Request extra-high reasoning above the provider's high tier",
        .zh = "请求高于提供商高强度档位的极高强度推理",
        .ja = "提供元の高い推論段階を上回る、さらに高い強度の推論を要求します",
    },
    .effort_max_description = Translation{
        .en = "Request the provider-defined maximum reasoning level",
        .zh = "请求提供商定义的最高推理强度",
        .ja = "提供元が定める最大の推論の強度を要求します",
    },
    .effort_provider_description = Translation{
        .en = "Request this provider-defined reasoning tier; reirin has no further description of its behavior",
        .zh = "请求此提供商定义的推理档位；reirin 没有关于其具体行为的进一步说明",
        .ja = "提供元が定義したこの推論段階を要求します。reirin にはその具体的な挙動の詳しい説明がありません",
    },
    .output_style_result_first_description = Translation{
        .en = "Result first, in one paragraph of at most three sentences; add a risk or next step only when needed",
        .zh = "先给结果，用一段且不超过三句话；仅在需要时补充风险或下一步",
        .ja = "結果を先に示し、三文以内の一段落にまとめます。必要な場合だけリスクや次の手順を加えます",
    },
    .output_style_explain_description = Translation{
        .en = "Explain what and why, show one input-to-output example, name a tradeoff, and end with one understanding question",
        .zh = "解释是什么和为什么，给出一个从输入到输出的示例，说明一项取舍，最后用一个问题检验理解",
        .ja = "内容と理由を説明し、入力から出力までの例とトレードオフを一つずつ示し、理解を確かめる質問で締めくくります",
    },
    .output_style_problems_only_description = Translation{
        .en = "Verdict first, followed only by problems, each with severity and file-and-line or command evidence",
        .zh = "先给判断，随后只列问题；每项附严重程度以及文件行号或命令输出证据",
        .ja = "判定を先に示し、その後は問題だけを列挙します。各問題に重要度とファイル・行番号またはコマンド出力の根拠を添えます",
    },
    .output_style_compare_description = Translation{
        .en = "Compare two or three options in two sentences each by cost, benefit, and reversibility, then recommend one; under 120 words",
        .zh = "用每项两句话比较两到三个方案的成本、收益和可逆性，再推荐一个；总计不超过 120 词",
        .ja = "二つか三つの選択肢を各二文でコスト、利点、元に戻せるかで比較し、一つを推奨します。全体で 120 語以内",
    },
    .output_style_diagram_first_description = Translation{
        .en = "Start with one diagram or table, then add at most two sentences without repeating it",
        .zh = "先给一张图或一个表格，随后最多补充两句话，不重复图表内容",
        .ja = "図または表を一つ示し、その内容を繰り返さずに二文以内で補足します",
    },
    .compaction_summary_description = Translation{
        .en = "Write a text summary of older conversation history so the model can keep working",
        .zh = "将旧对话记录写成文字摘要，便于模型继续工作",
        .ja = "モデルが作業を続けられるよう、古い会話履歴を文章で要約します",
    },
    .compaction_handoff_description = Translation{
        .en = "Write a handoff with the goal, current state, failed approaches, exact file paths, and next steps",
        .zh = "写下交接所需的目标、当前状态、失败的方法、准确的文件路径和下一步",
        .ja = "目標、現在の状態、うまくいかなかった方法、正確なファイルパス、次の手順を引き継ぎ用にまとめます",
    },
    .compaction_snapcompact_description = Translation{
        .en = "Save older conversation history as images the model can read. Requires a model that accepts images.",
        .zh = "将旧对话记录保存为模型可读取的图像。需要支持图像输入的模型。",
        .ja = "古い会話履歴をモデルが読み取れる画像にします。画像入力に対応したモデルが必要です。",
    },
    .compaction_buffer_description = Translation{
        .en = "Maintain a plain line buffer updated with incremental line patches (+ / ~N / -N) across compactions",
        .zh = "维护无固定结构的纯文本行缓冲，每次压缩仅通过增量行补丁（+ / ~N / -N）更新",
        .ja = "固定形式のないテキスト行バッファを維持し、圧縮ごとに増分パッチ（+ / ~N / -N）で更新します",
    },
    .snapcompact_overflow_summarize_description = Translation{
        .en = "Summarize old history that does not fit in the images; drop it only if the summary fails",
        .zh = "总结放不进图像的旧记录；仅在总结失败时丢弃",
        .ja = "画像に収まらない古い履歴を要約し、要約できなかった場合だけ破棄します",
    },
    .snapcompact_overflow_drop_description = Translation{
        .en = "Drop old history that does not fit in the images and show a notice instead of summarizing it",
        .zh = "不做总结，直接丢弃放不进图像的旧记录，并显示提示",
        .ja = "画像に収まらない古い履歴は要約せずに破棄し、通知を表示します",
    },
    .code_language_javascript_description = Translation{
        .en = "Run JavaScript code actions through reirin's permission checks",
        .zh = "通过 reirin 的权限检查执行 JavaScript 代码操作",
        .ja = "reirin の権限チェックを通して JavaScript のコード操作を実行します",
    },
    .code_language_lua_description = Translation{
        .en = "Run Lua code actions through reirin's permission checks",
        .zh = "通过 reirin 的权限检查执行 Lua 代码操作",
        .ja = "reirin の権限チェックを通して Lua のコード操作を実行します",
    },
    .code_language_python_description = Translation{
        .en = "Run Python code actions through reirin's permission checks",
        .zh = "通过 reirin 的权限检查执行 Python 代码操作",
        .ja = "reirin の権限チェックを通して Python のコード操作を実行します",
    },
    .tool_call_mode_native_description = Translation{
        .en = "Let the model call tools without writing code",
        .zh = "让模型无需编写代码即可调用工具",
        .ja = "モデルがコードを書かずにツールを呼び出せるようにします",
    },
    .tool_call_mode_code_description = Translation{
        .en = "Run code that calls tools through reirin's permission checks",
        .zh = "执行代码，通过 reirin 的权限检查调用工具",
        .ja = "reirin の権限チェックを通してツールを呼び出すコードを実行します",
    },
    .computer_native_tools_on_description = Translation{
        .en = "Use the vendor's computer tool when the model supports it; otherwise use reirin's desktop tool",
        .zh = "模型支持时使用提供方的电脑操作工具，否则使用 reirin 的桌面工具",
        .ja = "対応モデルでは提供元のコンピューター操作ツールを使い、それ以外では reirin のデスクトップ操作ツールを使います",
    },
    .computer_native_tools_off_description = Translation{
        .en = "Use reirin's desktop tool unless a computer tool is explicitly set for the model",
        .zh = "使用 reirin 的桌面工具，除非为模型明确指定了电脑操作工具",
        .ja = "モデルごとにコンピューター操作ツールが明示されていない限り、reirin のデスクトップ操作ツールを使います",
    },
    .diagnostic_layer_user = Translation{
        .en = "user",
        .zh = "用户",
        .ja = "ユーザー",
    },
    .diagnostic_layer_project = Translation{
        .en = "project",
        .zh = "项目",
        .ja = "プロジェクト",
    },
    .diagnostic_cause_malformed_settings = Translation{
        .en = "malformed_settings",
        .zh = "设置格式错误",
        .ja = "設定の形式が不正",
    },
    .diagnostic_cause_settings_too_large = Translation{
        .en = "settings_too_large",
        .zh = "设置文件过大",
        .ja = "設定ファイルが大きすぎる",
    },
    .diagnostic_cause_durable_path_unsafe = Translation{
        .en = "durable_path_unsafe",
        .zh = "持久化路径不安全",
        .ja = "永続化先のパスが安全でない",
    },
    .diagnostic_cause_private_state_permissions_unsupported = Translation{
        .en = "private_state_permissions_unsupported",
        .zh = "不支持私有状态所需的权限",
        .ja = "非公開状態の保存に必要な権限に未対応",
    },
    .diagnostic_cause_invalid_model_id = Translation{
        .en = "invalid_model_id",
        .zh = "模型标识无效",
        .ja = "モデル ID が無効",
    },
    .diagnostic_cause_ignored_project_user_only_setting = Translation{
        .en = "ignored_project_user_only_setting",
        .zh = "已忽略项目中的用户专属设置",
        .ja = "プロジェクト内のユーザー専用設定を無視",
    },
    .diagnostic_cause_manual_backup_available = Translation{
        .en = "manual_backup_available",
        .zh = "存在可用的手动备份",
        .ja = "手動バックアップが利用可能",
    },
    .diagnostic_cause_invalid_context_limits = Translation{
        .en = "invalid_context_limits",
        .zh = "context_limits 无效",
        .ja = "context_limits が無効",
    },
    .diagnostic_cause_invalid_additional_directories = Translation{
        .en = "invalid_additional_directories",
        .zh = "additional_directories 无效",
        .ja = "additional_directories が無効",
    },
    .diagnostic_cause_invalid_setting_choice = Translation{
        .en = "invalid_setting_choice",
        .zh = "设置选项无效",
        .ja = "設定の選択値が無効",
    },
    .diagnostic_key = Translation{
        .en = "; key={s}",
        .zh = "; 键={s}",
        .ja = "; キー={s}",
    },
    .diagnostic_recovery = Translation{
        .en = "; recovery={s}",
        .zh = "; 恢复路径={s}",
        .ja = "; 復元パス={s}",
    },
    .diagnostic_context_limits = Translation{
        .en = "; context_limits keys must be documented limit names with a non-negative integer or \"off\" value",
        .zh = "; context_limits 的键必须是文档中列出的限制名称，值为非负整数或 \"off\"",
        .ja = "; context_limits のキーは文書に記載された制限名とし、値は非負整数または \"off\" にしてください",
    },
    .diagnostic_setting_choice = Translation{
        .en = "; value ignored; valid values: {s}",
        .zh = "; 已忽略该值；有效值：{s}",
        .ja = "; 値を無視しました。有効な値: {s}",
    },
    .diagnostic_additional_directories = Translation{
        .en = "; additional_directories must be an array of at most {d} unique absolute directory paths for the current primary workspace",
        .zh = "; additional_directories 必须是当前主工作区的绝对目录路径数组，最多包含 {d} 个不重复的路径",
        .ja = "; additional_directories は現在の主ワークスペースに対する重複のない絶対ディレクトリパスの配列で、最大 {d} 件にしてください",
    },
});

pub const Msg = Messages.Msg;
pub const text = Messages.text;
pub const format = Messages.format;
