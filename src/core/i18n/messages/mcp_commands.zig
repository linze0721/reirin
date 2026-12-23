const std = @import("std");
const Locale = @import("../i18n.zig").Locale;
const catalog = @import("../catalog.zig");
const Translation = catalog.Translation;

/// Human /mcp command presentation only. Command syntax, callback payloads,
/// server-supplied content, error identifiers, and saved JSON remain canonical.
pub const Messages = catalog.Catalog(.{
    .add_usage = Translation{ .en = "usage: /mcp add <name> <command> [args...] or /mcp add --transport http <name> <url>", .zh = "用法：/mcp add <name> <command> [args...] 或 /mcp add --transport http <name> <url>", .ja = "使い方：/mcp add <name> <command> [args...] または /mcp add --transport http <name> <url>" },
    .home_unavailable = Translation{ .en = "HOME is not available.", .zh = "HOME 不可用。", .ja = "HOME が利用できません。" },
    .reload_evaluating = Translation{ .en = "Evaluating trusted profile MCP configuration.", .zh = "正在评估受信任的用户 MCP 配置。", .ja = "信頼済みのプロファイル MCP 設定を評価しています。" },
    .trust_usage = Translation{ .en = "usage: /mcp trust approve|reject <server> | approve-all | reset", .zh = "用法：/mcp trust approve|reject <server> | approve-all | reset", .ja = "使い方：/mcp trust approve|reject <server> | approve-all | reset" },
    .trust_approve_all_usage = Translation{ .en = "usage: /mcp trust approve-all", .zh = "用法：/mcp trust approve-all", .ja = "使い方：/mcp trust approve-all" },
    .trust_reset_usage = Translation{ .en = "usage: /mcp trust reset", .zh = "用法：/mcp trust reset", .ja = "使い方：/mcp trust reset" },
    .trust_server_usage = Translation{ .en = "usage: /mcp trust approve|reject <server>", .zh = "用法：/mcp trust approve|reject <server>", .ja = "使い方：/mcp trust approve|reject <server>" },
    .trust_approve_all = Translation{ .en = "Approving all project MCP servers for this workspace.", .zh = "正在批准此工作区的所有项目 MCP 服务器。", .ja = "このワークスペースのすべてのプロジェクト MCP サーバーを承認しています。" },
    .trust_reset = Translation{ .en = "Resetting project MCP choices for this workspace.", .zh = "正在重置此工作区的项目 MCP 选择。", .ja = "このワークスペースのプロジェクト MCP の選択をリセットしています。" },
    .trust_approve = Translation{ .en = "Approving project MCP server '{s}'.", .zh = "正在批准项目 MCP 服务器“{s}”。", .ja = "プロジェクトの MCP サーバー「{s}」を承認しています。" },
    .trust_reject = Translation{ .en = "Rejecting project MCP server '{s}'.", .zh = "正在拒绝项目 MCP 服务器“{s}”。", .ja = "プロジェクトの MCP サーバー「{s}」を拒否しています。" },
    .auth_usage = Translation{ .en = "usage: /mcp auth <name> [--open]", .zh = "用法：/mcp auth <name> [--open]", .ja = "使い方：/mcp auth <name> [--open]" },
    .auth_unavailable = Translation{ .en = "Interactive MCP authentication is unavailable here.", .zh = "此处无法进行交互式 MCP 身份验证。", .ja = "ここでは対話型 MCP 認証を利用できません。" },
    .auth_failed = Translation{ .en = "MCP authentication for '{s}' failed: {s}.", .zh = "“{s}”的 MCP 身份验证失败：{s}。", .ja = "「{s}」の MCP 認証に失敗しました：{s}。" },
    .auth_confirm = Translation{ .en = "Run /mcp auth {s} --open to confirm opening your browser.", .zh = "运行 /mcp auth {s} --open 以确认打开浏览器。", .ja = "ブラウザーを開くことを確認するには /mcp auth {s} --open を実行してください。" },
    .auth_started = Translation{ .en = "Waiting for MCP authentication for '{s}'. You can continue using reirin while the browser flow completes.", .zh = "正在等待“{s}”的 MCP 身份验证。浏览器流程完成前，你可以继续使用 reirin。", .ja = "「{s}」の MCP 認証を待っています。ブラウザーでの操作が完了するまで reirin を使い続けられます。" },
    .auth_busy = Translation{ .en = "MCP authentication for '{s}' is already in progress or MCP configuration is reloading.", .zh = "“{s}”的 MCP 身份验证已在进行中，或 MCP 配置正在重新加载。", .ja = "「{s}」の MCP 認証はすでに進行中か、MCP 設定を再読み込みしています。" },
    .logout_usage = Translation{ .en = "usage: /mcp logout <name>", .zh = "用法：/mcp logout <name>", .ja = "使い方：/mcp logout <name>" },
    .logout_unavailable = Translation{ .en = "MCP logout is unavailable here.", .zh = "此处无法退出 MCP 登录。", .ja = "ここでは MCP からログアウトできません。" },
    .logout_failed = Translation{ .en = "MCP logout for '{s}' failed: {s}.", .zh = "“{s}”的 MCP 退出登录失败：{s}。", .ja = "「{s}」の MCP ログアウトに失敗しました：{s}。" },
    .logout_busy = Translation{ .en = "MCP authentication for '{s}' is still in progress. Wait for it to finish before logging out.", .zh = "“{s}”的 MCP 身份验证仍在进行中。请等待完成后再退出登录。", .ja = "「{s}」の MCP 認証はまだ進行中です。完了してからログアウトしてください。" },
    .logout_not_found = Translation{ .en = "No stored MCP credentials found for '{s}'.", .zh = "未找到“{s}”已保存的 MCP 凭据。", .ja = "「{s}」の保存済み MCP 認証情報が見つかりません。" },
    .logout_repaired = Translation{ .en = "Logged out of MCP server '{s}'. Removed {d} unreadable MCP credential {s}.", .zh = "已退出 MCP 服务器“{s}”的登录。已移除 {d} 个无法读取的 MCP 凭据{s}。", .ja = "MCP サーバー「{0s}」からログアウトしました。読み取れない MCP {2s}を {1d} 件削除しました。" },
    .logout_repaired_revocation_failed = Translation{ .en = "Logged out of MCP server '{s}' locally; remote revocation failed. Removed {d} unreadable MCP credential {s}.", .zh = "已在本地退出 MCP 服务器“{s}”；远程撤销失败。已移除 {d} 个无法读取的 MCP 凭据{s}。", .ja = "MCP サーバー「{0s}」からローカルでログアウトしました。リモートでの失効処理に失敗しました。読み取れない MCP {2s}を {1d} 件削除しました。" },
    .credential_entry = Translation{ .en = "entry", .zh = "条目", .ja = "認証情報" },
    .credential_entries = Translation{ .en = "entries", .zh = "条目", .ja = "認証情報" },
    .logout_revocation_failed = Translation{ .en = "Logged out of MCP server '{s}' locally; remote revocation failed.", .zh = "已在本地退出 MCP 服务器“{s}”；远程撤销失败。", .ja = "MCP サーバー「{s}」からローカルでログアウトしました。リモートでの失効処理に失敗しました。" },
    .logout_success = Translation{ .en = "Logged out of MCP server '{s}'.", .zh = "已退出 MCP 服务器“{s}”的登录。", .ja = "MCP サーバー「{s}」からログアウトしました。" },
    .remove_usage = Translation{ .en = "usage: /mcp remove <name>", .zh = "用法：/mcp remove <name>", .ja = "使い方：/mcp remove <name>" },
    .remove_failed = Translation{ .en = "Failed to remove MCP server '{s}': {s}.", .zh = "移除 MCP 服务器“{s}”失败：{s}。", .ja = "MCP サーバー「{s}」の削除に失敗しました：{s}。" },
    .server_not_found = Translation{ .en = "MCP server '{s}' not found.", .zh = "未找到 MCP 服务器“{s}”。", .ja = "MCP サーバー「{s}」が見つかりません。" },
    .removed = Translation{ .en = "Removed MCP server '{s}'.", .zh = "已移除 MCP 服务器“{s}”。", .ja = "MCP サーバー「{s}」を削除しました。" },
    .saving_failed = Translation{ .en = "Failed to save MCP server config: {s}.", .zh = "保存 MCP 服务器配置失败：{s}。", .ja = "MCP サーバー設定の保存に失敗しました：{s}。" },
    .saved = Translation{ .en = "Saved MCP server '{s}'.", .zh = "已保存 MCP 服务器“{s}”。", .ja = "MCP サーバー「{s}」を保存しました。" },
    .warning_saved = Translation{ .en = "{s}\nSaved MCP server '{s}'.", .zh = "{s}\n已保存 MCP 服务器“{s}”。", .ja = "{s}\nMCP サーバー「{s}」を保存しました。" },
    .command_usage = Translation{ .en = "usage: /mcp [list|resource|prompt|add|remove|path|reload|auth|logout|trust]", .zh = "用法：/mcp [list|resource|prompt|add|remove|path|reload|auth|logout|trust]", .ja = "使い方：/mcp [list|resource|prompt|add|remove|path|reload|auth|logout|trust]" },
    .warning_prefix = Translation{ .en = "MCP config warning: {s}", .zh = "MCP 配置警告：{s}", .ja = "MCP 設定の警告：{s}" },
    .warning_key = Translation{ .en = " key={s}", .zh = " 键={s}", .ja = " キー={s}" },
    .warning_additional_matches = Translation{ .en = " additional_matches={d}", .zh = " 其他匹配项={d}", .ja = " 追加の一致={d}" },
    .ignored_mcp_servers_alias = Translation{ .en = "ignored_mcp_servers_alias", .zh = "已忽略 mcpServers 别名", .ja = "mcpServers エイリアスを無視しました" },
    .suspicious_server_key = Translation{ .en = "suspicious_server_key", .zh = "可疑的服务器键", .ja = "疑わしいサーバーキー" },
    .suspicious_key_scan_indeterminate = Translation{ .en = "suspicious_key_scan_indeterminate", .zh = "无法确定可疑键扫描结果", .ja = "疑わしいキーの検査結果を判定できません" },
    .resource_usage = Translation{ .en = "usage: /mcp resource [list|templates|read|complete] ...", .zh = "用法：/mcp resource [list|templates|read|complete] ...", .ja = "使い方：/mcp resource [list|templates|read|complete] ..." },
    .resource_list_usage = Translation{ .en = "usage: /mcp resource list <server> or /mcp resource templates <server>", .zh = "用法：/mcp resource list <server> 或 /mcp resource templates <server>", .ja = "使い方：/mcp resource list <server> または /mcp resource templates <server>" },
    .resources_unavailable = Translation{ .en = "MCP resources are unavailable here.", .zh = "此处无法使用 MCP 资源。", .ja = "ここでは MCP リソースを利用できません。" },
    .resource_listing_failed = Translation{ .en = "MCP resource listing failed: {s}.", .zh = "列出 MCP 资源失败：{s}。", .ja = "MCP リソースの一覧取得に失敗しました：{s}。" },
    .resource_read_usage = Translation{ .en = "usage: /mcp resource read <server> <uri>", .zh = "用法：/mcp resource read <server> <uri>", .ja = "使い方：/mcp resource read <server> <uri>" },
    .resource_reads_unavailable = Translation{ .en = "MCP resource reads are unavailable here.", .zh = "此处无法读取 MCP 资源。", .ja = "ここでは MCP リソースを読み取れません。" },
    .resource_read_failed = Translation{ .en = "MCP resource read failed: {s}.", .zh = "读取 MCP 资源失败：{s}。", .ja = "MCP リソースの読み取りに失敗しました：{s}。" },
    .resource_completion_usage = Translation{ .en = "usage: /mcp resource complete <server> <uri-template> <variable> [value]", .zh = "用法：/mcp resource complete <server> <uri-template> <variable> [value]", .ja = "使い方：/mcp resource complete <server> <uri-template> <variable> [value]" },
    .resource_completion_unavailable = Translation{ .en = "MCP resource completion is unavailable here.", .zh = "此处无法补全 MCP 资源。", .ja = "ここでは MCP リソースの補完を利用できません。" },
    .resource_completion_failed = Translation{ .en = "MCP resource completion failed: {s}.", .zh = "补全 MCP 资源失败：{s}。", .ja = "MCP リソースの補完に失敗しました：{s}。" },
    .prompt_usage = Translation{ .en = "usage: /mcp prompt [list|get|complete] ...", .zh = "用法：/mcp prompt [list|get|complete] ...", .ja = "使い方：/mcp prompt [list|get|complete] ..." },
    .prompt_list_usage = Translation{ .en = "usage: /mcp prompt list <server>", .zh = "用法：/mcp prompt list <server>", .ja = "使い方：/mcp prompt list <server>" },
    .prompts_unavailable = Translation{ .en = "MCP prompts are unavailable here.", .zh = "此处无法使用 MCP 提示词。", .ja = "ここでは MCP プロンプトを利用できません。" },
    .prompt_listing_failed = Translation{ .en = "MCP prompt listing failed: {s}.", .zh = "列出 MCP 提示词失败：{s}。", .ja = "MCP プロンプトの一覧取得に失敗しました：{s}。" },
    .prompt_get_usage = Translation{ .en = "usage: /mcp prompt get <server> <name> [arguments-json]", .zh = "用法：/mcp prompt get <server> <name> [arguments-json]", .ja = "使い方：/mcp prompt get <server> <name> [arguments-json]" },
    .prompt_invocation_unavailable = Translation{ .en = "MCP prompt invocation is unavailable here.", .zh = "此处无法调用 MCP 提示词。", .ja = "ここでは MCP プロンプトを呼び出せません。" },
    .prompt_invocation_failed = Translation{ .en = "MCP prompt invocation failed: {s}.", .zh = "调用 MCP 提示词失败：{s}。", .ja = "MCP プロンプトの呼び出しに失敗しました：{s}。" },
    .prompt_completion_usage = Translation{ .en = "usage: /mcp prompt complete <server> <name> <argument> [value]", .zh = "用法：/mcp prompt complete <server> <name> <argument> [value]", .ja = "使い方：/mcp prompt complete <server> <name> <argument> [value]" },
    .prompt_completion_unavailable = Translation{ .en = "MCP prompt completion is unavailable here.", .zh = "此处无法补全 MCP 提示词。", .ja = "ここでは MCP プロンプトの補完を利用できません。" },
    .prompt_completion_failed = Translation{ .en = "MCP prompt completion failed: {s}.", .zh = "补全 MCP 提示词失败：{s}。", .ja = "MCP プロンプトの補完に失敗しました：{s}。" },
});

pub const Msg = Messages.Msg;
pub const text = Messages.text;
pub const format = Messages.format;

/// Returns owned human display text; the caller frees it with allocator.
pub fn allocFormat(allocator: std.mem.Allocator, locale: Locale, comptime message: Msg, args: anytype) std.mem.Allocator.Error![]u8 {
    return switch (locale) {
        inline else => |selected| std.fmt.allocPrint(allocator, text(selected, message), args),
    };
}
