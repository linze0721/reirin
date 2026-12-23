const std = @import("std");
const i18n = @import("../i18n.zig");
const catalog = @import("../catalog.zig");
const Translation = catalog.Translation;

pub const Messages = catalog.Catalog(.{
    .invalid_json = Translation{
        .en = "Invalid JSON request",
        .zh = "JSON 请求无效",
        .ja = "JSON リクエストが無効です",
    },
    .already_initialized = Translation{
        .en = "Connection is already initialized",
        .zh = "连接已经初始化",
        .ja = "接続は既に初期化されています",
    },
    .initialize_invalid = Translation{
        .en = "Invalid initialize params",
        .zh = "初始化参数无效",
        .ja = "初期化パラメーターが無効です",
    },
    .acp_already_initialized = Translation{
        .en = "Already initialized",
        .zh = "已经初始化",
        .ja = "既に初期化されています",
    },
    .acp_not_initialized = Translation{
        .en = "Not initialized. Call initialize first.",
        .zh = "尚未初始化。请先调用 initialize。",
        .ja = "初期化されていません。先に initialize を呼び出してください。",
    },
    .acp_frame_too_large = Translation{
        .en = "Request frame too large",
        .zh = "请求帧过大",
        .ja = "リクエストフレームが大きすぎます",
    },
    .protocol_mismatch = Translation{
        .en = "Daemon protocol version differs",
        .zh = "守护进程协议版本不匹配",
        .ja = "デーモンのプロトコルバージョンが一致しません",
    },
    .invalid_profile_settings = Translation{
        .en = "Unable to read profile settings",
        .zh = "无法读取用户配置",
        .ja = "プロファイル設定を読み取れません",
    },
    .unsupported_locale = Translation{
        .en = "Unsupported locale",
        .zh = "不支持此语言",
        .ja = "この言語はサポートされていません",
    },
    .initialize_required = Translation{
        .en = "Initialize must be the first request",
        .zh = "首个请求必须为初始化请求",
        .ja = "最初に初期化リクエストを送信してください",
    },
    .daemon_busy = Translation{
        .en = "Daemon has active turns or interactions",
        .zh = "守护进程仍有正在运行的任务或待处理的交互",
        .ja = "デーモンに実行中の処理または応答待ちの操作があります",
    },
    .daemon_busy_clients = Translation{
        .en = "Daemon has active client connections; close them or use stop --force",
        .zh = "守护进程仍有活跃客户端连接；请先关闭客户端或使用 stop --force",
        .ja = "デーモンにアクティブなクライアント接続があります。閉じるか stop --force を使用してください",
    },
    .remote_forbidden = Translation{
        .en = "This action is only available on the machine itself, not over a remote connection",
        .zh = "此操作只能在该机器本地执行，不能通过远程连接执行",
        .ja = "この操作はリモート接続からではなく、対象のマシン上で実行してください",
    },
    .remote_signed_out = Translation{
        .en = "Sign in to your gateway account to connect to or forget remote machines.",
        .zh = "请登录网关账户后再连接或移除远程机器。",
        .ja = "リモートマシンへの接続や削除を行うには、ゲートウェイアカウントにサインインしてください。",
    },
    .auth_invalid_params = Translation{ .en = "Enter valid account details.", .zh = "请输入有效的账户信息。", .ja = "有効なアカウント情報を入力してください。" },
    .auth_invalid_credentials = Translation{ .en = "The account or password was not accepted.", .zh = "账户名或密码不正确。", .ja = "アカウント名またはパスワードが正しくありません。" },
    .auth_invite_invalid = Translation{ .en = "Registration was rejected. Check the invite code and account name.", .zh = "注册被拒绝。请检查邀请码和账户名。", .ja = "登録が拒否されました。招待コードとアカウント名を確認してください。" },
    .gateway_unreachable = Translation{ .en = "Unable to reach the gateway.", .zh = "无法连接网关。", .ja = "ゲートウェイに接続できません。" },
    .gateway_not_configured = Translation{ .en = "The gateway is not configured.", .zh = "网关尚未配置。", .ja = "ゲートウェイが設定されていません。" },
    .auth_storage_failed = Translation{ .en = "Unable to update the stored gateway credential.", .zh = "无法更新保存的网关凭据。", .ja = "保存されたゲートウェイ認証情報を更新できません。" },
    .update_closed = Translation{ .en = "No update offer is pending.", .zh = "没有待处理的更新。", .ja = "応答待ちの更新はありません。" },
    .update_response_failed = Translation{ .en = "Unable to apply the update choice.", .zh = "无法应用更新选项。", .ja = "更新の選択を適用できません。" },
    .subscribe_failed = Translation{
        .en = "Unable to subscribe connection",
        .zh = "无法为此连接订阅事件",
        .ja = "この接続でイベントを購読できません",
    },
    .frame_too_large = Translation{
        .en = "Request frame exceeds 16 MiB",
        .zh = "请求超过 16 MiB 限制",
        .ja = "リクエストが 16 MiB の上限を超えています",
    },
    .configure_order = Translation{
        .en = "Connection configuration must precede initialization",
        .zh = "必须在初始化前配置连接",
        .ja = "接続の設定は初期化前に行ってください",
    },
    .configure_invalid = Translation{
        .en = "Invalid connection configuration",
        .zh = "连接配置无效",
        .ja = "接続設定が無効です",
    },
    .startup_runtime_dir_unsafe = Translation{
        .en = "the daemon runtime directory {s} is unsafe: another user owns it, it is a symlink, or its mode is not 0700. Remove it (this may need its owner or an administrator), or set XDG_RUNTIME_DIR to a private directory, then retry",
        .zh = "守护进程运行目录 {s} 不安全：它属于其他用户、是符号链接，或权限不是 0700。请删除它（可能需要其所有者或管理员操作），或将 XDG_RUNTIME_DIR 设为私有目录，然后重试",
        .ja = "デーモンの実行時ディレクトリ {s} は安全ではありません。別のユーザーが所有しているか、シンボリックリンクであるか、権限が 0700 ではありません。削除する（所有者または管理者が必要な場合があります）か、XDG_RUNTIME_DIR を専用のディレクトリに設定してから再試行してください",
    },
    .startup_endpoint_unsafe = Translation{
        .en = "the daemon socket {s} is not a private socket; remove it, then retry",
        .zh = "守护进程套接字 {s} 不是私有套接字；请删除它，然后重试",
        .ja = "デーモンのソケット {s} は専用のソケットではありません。削除してから再試行してください",
    },
    .startup_home_unset = Translation{
        .en = "HOME is not set; set HOME to an absolute directory, then retry",
        .zh = "未设置 HOME；请将 HOME 设为绝对路径目录，然后重试",
        .ja = "HOME が設定されていません。HOME に絶対パスのディレクトリを設定してから再試行してください",
    },
    .startup_home_invalid = Translation{
        .en = "HOME must be an absolute path; set HOME to an absolute directory, then retry",
        .zh = "HOME 必须是绝对路径；请将 HOME 设为绝对路径目录，然后重试",
        .ja = "HOME は絶対パスである必要があります。HOME に絶対パスのディレクトリを設定してから再試行してください",
    },
    .startup_daemon_timeout = Translation{
        .en = "the reirin daemon did not start or answer within 3 seconds; check `reirin daemon status`, then retry",
        .zh = "reirin 守护进程未能在 3 秒内启动或响应；请检查 `reirin daemon status`，然后重试",
        .ja = "reirin デーモンが 3 秒以内に起動または応答しませんでした。`reirin daemon status` を確認してから再試行してください",
    },
    .startup_daemon_unresponsive = Translation{
        .en = "the reirin daemon accepted the connection but did not answer in time; it may be suspended or stuck. Resume or end that process, then retry",
        .zh = "reirin 守护进程接受了连接，但未及时响应；它可能已被挂起或卡住。请恢复或结束该进程，然后重试",
        .ja = "reirin デーモンは接続を受け付けましたが、時間内に応答しませんでした。一時停止しているか、応答不能になっている可能性があります。そのプロセスを再開するか終了してから再試行してください",
    },
    .startup_daemon_disconnected = Translation{
        .en = "the reirin daemon closed the connection; retry, or check `reirin daemon status`",
        .zh = "reirin 守护进程关闭了连接；请重试，或检查 `reirin daemon status`",
        .ja = "reirin デーモンが接続を閉じました。再試行するか、`reirin daemon status` を確認してください",
    },
    .startup_version_mismatch = Translation{
        .en = "the running reirin daemon uses a different protocol version and is busy; stop it when idle with `reirin daemon stop`, then retry",
        .zh = "正在运行的 reirin 守护进程使用不同的协议版本且仍在忙；请在空闲时用 `reirin daemon stop` 停止它，然后重试",
        .ja = "実行中の reirin デーモンはプロトコルバージョンが異なり、処理中です。アイドル時に `reirin daemon stop` で停止してから再試行してください",
    },
    .daemon_already_running = Translation{
        .en = "a daemon is already running for this profile (pid {d})",
        .zh = "此用户配置已有守护进程在运行（pid {d}）",
        .ja = "このプロファイルのデーモンは既に実行中です（pid {d}）",
    },
    .daemon_already_running_unknown = Translation{
        .en = "a daemon is already running for this profile",
        .zh = "此用户配置已有守护进程在运行",
        .ja = "このプロファイルのデーモンは既に実行中です",
    },
    .daemon_stop_timeout = Translation{
        .en = "the daemon acknowledged stop but was still running after 5 seconds",
        .zh = "守护进程已确认停止，但 5 秒后仍在运行",
        .ja = "デーモンは停止を受け付けましたが、5 秒後も実行中です",
    },
    .shared_endpoint_unavailable = Translation{
        .en = "the shared runtime directory {s} is unsafe, so clients without XDG_RUNTIME_DIR cannot reach this daemon",
        .zh = "共享运行目录 {s} 不安全，未设置 XDG_RUNTIME_DIR 的客户端无法连接此守护进程",
        .ja = "共有の実行時ディレクトリ {s} が安全ではないため、XDG_RUNTIME_DIR のないクライアントはこのデーモンに接続できません",
    },
    .too_many_connections = Translation{
        .en = "The daemon has too many open connections; close unused clients, then retry",
        .zh = "守护进程的连接数已达上限；请关闭不用的客户端，然后重试",
        .ja = "デーモンの接続数が上限に達しています。使っていないクライアントを閉じてから再試行してください",
    },
    .internal_error = Translation{
        .en = "The daemon could not complete the request",
        .zh = "守护进程无法完成此请求",
        .ja = "デーモンはリクエストを完了できませんでした",
    },
    .invalid_params = Translation{
        .en = "Invalid request parameters",
        .zh = "请求参数无效",
        .ja = "リクエストのパラメーターが無効です",
    },
    .not_supported = Translation{
        .en = "This operation is unavailable on the current system",
        .zh = "此操作在当前系统上不可用",
        .ja = "この操作は現在のシステムでは利用できません",
    },
    .autostart_failed = Translation{
        .en = "Unable to update or query daemon autostart registration",
        .zh = "无法更新或查询守护进程的登录自启动注册状态",
        .ja = "デーモンのログイン時自動起動を登録または確認できません",
    },
    .autostart_systemctl_missing = Translation{
        .en = "systemctl was not found; daemon autostart requires a systemd user service manager",
        .zh = "找不到 systemctl；守护进程登录自启动需要 systemd 用户服务管理器",
        .ja = "systemctl が見つかりません。デーモンの自動起動には systemd ユーザーサービスマネージャーが必要です",
    },
    .autostart_user_manager_unavailable = Translation{
        .en = "Daemon autostart requires a running systemd user service manager, but systemctl --user could not connect to it; start a systemd user session or enable lingering with loginctl enable-linger",
        .zh = "守护进程登录自启动需要正在运行的 systemd 用户服务管理器，但 systemctl --user 无法连接到它；请启动 systemd 用户会话，或使用 loginctl enable-linger 启用 lingering",
        .ja = "デーモンの自動起動には実行中の systemd ユーザーサービスマネージャーが必要ですが、systemctl --user から接続できません。systemd のユーザーセッションを開始するか、loginctl enable-linger で lingering を有効にしてください",
    },
    .autostart_launchctl_missing = Translation{
        .en = "launchctl was not found; daemon autostart requires the macOS service manager",
        .zh = "找不到 launchctl；守护进程登录自启动需要 macOS 服务管理器",
        .ja = "launchctl が見つかりません。デーモンの自動起動には macOS のサービスマネージャーが必要です",
    },
    .autostart_registry_missing = Translation{
        .en = "The Windows registry utility is unavailable; daemon autostart could not be registered",
        .zh = "Windows 注册表工具不可用，无法注册守护进程登录自启动",
        .ja = "Windows レジストリツールを利用できないため、デーモンの自動起動を登録できません",
    },
    .autostart_unit_write_failed = Translation{
        .en = "Unable to write the daemon autostart service file",
        .zh = "无法写入守护进程的登录自启动服务文件",
        .ja = "デーモンの自動起動サービスファイルを書き込めません",
    },
    .autostart_systemd_reload_failed = Translation{
        .en = "systemctl could not reload the user service manager",
        .zh = "systemctl 无法重新加载用户服务管理器",
        .ja = "systemctl でユーザーサービスマネージャーを再読み込みできません",
    },
    .autostart_systemd_enable_failed = Translation{
        .en = "systemctl could not enable the daemon user service",
        .zh = "systemctl 无法启用守护进程用户服务",
        .ja = "systemctl でデーモンのユーザーサービスを有効にできません",
    },
    .autostart_launchd_enable_failed = Translation{
        .en = "launchctl could not enable the daemon LaunchAgent",
        .zh = "launchctl 无法启用守护进程 LaunchAgent",
        .ja = "launchctl でデーモンの LaunchAgent を有効にできません",
    },
    .autostart_launchd_bootstrap_failed = Translation{
        .en = "launchctl could not load the daemon LaunchAgent",
        .zh = "launchctl 无法加载守护进程 LaunchAgent",
        .ja = "launchctl でデーモンの LaunchAgent を読み込めません",
    },
    .autostart_windows_run_write_failed = Translation{
        .en = "Unable to register the daemon in the Windows login startup registry",
        .zh = "无法将守护进程注册到 Windows 登录启动注册表",
        .ja = "Windows のログイン時起動レジストリにデーモンを登録できません",
    },
    .autostart_settings_write_failed = Translation{
        .en = "Unable to save the daemon autostart preference",
        .zh = "无法保存守护进程登录自启动设置",
        .ja = "デーモンの自動起動設定を保存できません",
    },
    .autostart_rollback_failed = Translation{
        .en = "Daemon autostart failed and its registration or disabled preference could not be fully restored",
        .zh = "守护进程登录自启动操作失败，且无法完全恢复注册状态或保存禁用设置",
        .ja = "デーモンの自動起動操作に失敗し、登録状態の復元または無効設定の保存も完了できませんでした",
    },
    .autostart_invalid_path = Translation{
        .en = "Daemon autostart requires a valid absolute executable path",
        .zh = "守护进程登录自启动需要有效的可执行文件绝对路径",
        .ja = "デーモンの自動起動には有効な実行ファイルの絶対パスが必要です",
    },
    .autostart_home_unavailable = Translation{
        .en = "Daemon autostart requires a valid absolute home directory",
        .zh = "守护进程登录自启动需要有效的用户主目录绝对路径",
        .ja = "デーモンの自動起動には有効なホームディレクトリの絶対パスが必要です",
    },
    .autostart_registration_conflict = Translation{
        .en = "The daemon autostart location is occupied by another registration",
        .zh = "守护进程的登录自启动位置已被其他注册项占用",
        .ja = "デーモンの自動起動先には別の登録が存在します",
    },
});

pub const Msg = Messages.Msg;

/// Runtime message selection keeps typed OS failures out of wire messages.
pub fn text(locale: i18n.Locale, msg: Msg) []const u8 {
    return switch (msg) {
        inline else => |selected| Messages.text(locale, selected),
    };
}

pub fn autostartFailure(err: anyerror) Msg {
    return switch (err) {
        error.NotSupported => .not_supported,
        error.SystemctlNotFound => .autostart_systemctl_missing,
        error.SystemdUserManagerUnavailable => .autostart_user_manager_unavailable,
        error.LaunchctlNotFound => .autostart_launchctl_missing,
        error.RegistryExecutableNotFound, error.SystemRootNotSet => .autostart_registry_missing,
        error.AutostartUnitWriteFailed => .autostart_unit_write_failed,
        error.SystemdReloadFailed => .autostart_systemd_reload_failed,
        error.SystemdEnableFailed => .autostart_systemd_enable_failed,
        error.LaunchdEnableFailed => .autostart_launchd_enable_failed,
        error.LaunchdBootstrapFailed => .autostart_launchd_bootstrap_failed,
        error.WindowsRunWriteFailed => .autostart_windows_run_write_failed,
        error.AutostartSettingsWriteFailed => .autostart_settings_write_failed,
        error.AutostartRollbackFailed => .autostart_rollback_failed,
        error.InvalidAutostartPath => .autostart_invalid_path,
        error.HomeNotSet, error.InvalidHome => .autostart_home_unavailable,
        error.AutostartRegistrationConflict => .autostart_registration_conflict,
        else => .autostart_failed,
    };
}

test "daemon autostart errors map to specific localized messages without exposing error names" {
    const Case = struct { err: anyerror, msg: Msg };
    for ([_]Case{
        .{ .err = error.NotSupported, .msg = .not_supported },
        .{ .err = error.SystemctlNotFound, .msg = .autostart_systemctl_missing },
        .{ .err = error.SystemdUserManagerUnavailable, .msg = .autostart_user_manager_unavailable },
        .{ .err = error.LaunchctlNotFound, .msg = .autostart_launchctl_missing },
        .{ .err = error.RegistryExecutableNotFound, .msg = .autostart_registry_missing },
        .{ .err = error.SystemRootNotSet, .msg = .autostart_registry_missing },
        .{ .err = error.AutostartUnitWriteFailed, .msg = .autostart_unit_write_failed },
        .{ .err = error.SystemdReloadFailed, .msg = .autostart_systemd_reload_failed },
        .{ .err = error.SystemdEnableFailed, .msg = .autostart_systemd_enable_failed },
        .{ .err = error.LaunchdEnableFailed, .msg = .autostart_launchd_enable_failed },
        .{ .err = error.LaunchdBootstrapFailed, .msg = .autostart_launchd_bootstrap_failed },
        .{ .err = error.WindowsRunWriteFailed, .msg = .autostart_windows_run_write_failed },
        .{ .err = error.AutostartSettingsWriteFailed, .msg = .autostart_settings_write_failed },
        .{ .err = error.AutostartRollbackFailed, .msg = .autostart_rollback_failed },
        .{ .err = error.InvalidAutostartPath, .msg = .autostart_invalid_path },
        .{ .err = error.HomeNotSet, .msg = .autostart_home_unavailable },
        .{ .err = error.InvalidHome, .msg = .autostart_home_unavailable },
        .{ .err = error.AutostartRegistrationConflict, .msg = .autostart_registration_conflict },
        .{ .err = error.AutostartCommandFailed, .msg = .autostart_failed },
        .{ .err = error.OutOfMemory, .msg = .autostart_failed },
    }) |case| {
        try std.testing.expectEqual(case.msg, autostartFailure(case.err));
        inline for (std.meta.tags(i18n.Locale)) |locale| {
            try std.testing.expect(!std.mem.eql(u8, @errorName(case.err), text(locale, autostartFailure(case.err))));
        }
    }
}
