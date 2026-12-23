//! `Status.route_recovery` presentation (STANDARD.md, Desktop Client and Daemon Protocol).
//! The labels port the Zig core's
//! `RouteRecoveryStatus.displayLabel` (src/core/shared/types.zig) with its catalog strings
//! (`activity_recovery_*` in src/core/i18n/messages/output.zig), so the desktop and the TUI
//! show the same localized wording and tones. The retry countdown is anchored once per host
//! publication at local receipt, as the TUI footer does (src/ui/daemon_footer.zig).

use std::borrow::Cow;
use std::time::{Duration, Instant};

use serde_json::Value;

use crate::i18n::Locale;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tone {
    Warning,
    Success,
    Danger,
}

/// One host publication of a pending retry: `published_at_ms` identifies it and
/// `retry_after_ms` is the wait left when the host published it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Publication {
    published_at_ms: i64,
    retry_after_ms: u64,
}

/// A publication anchored at the instant this client first observed it, and the wait left
/// as of the last [`poll`].
#[derive(Clone, Copy, Debug)]
pub struct Countdown {
    publication: Publication,
    observed: Instant,
    remaining_ms: u64,
}

/// The countdown identity of `recovery`; none when it is absent, unknown or already in flight.
pub fn publication(recovery: &Value) -> Option<Publication> {
    Kind::parse(recovery)?;
    Some(Publication {
        published_at_ms: recovery["published_at_ms"].as_i64().unwrap_or(0),
        retry_after_ms: recovery["retry_after_ms"].as_u64()?,
    })
}

/// Advances `slot` to `now`, anchoring a new publication at its first observation and
/// clearing it when the recovery or its delay goes away. Returns whether the shown whole
/// second changed and when the next one is due.
pub fn poll(
    slot: &mut Option<Countdown>,
    publication: Option<Publication>,
    now: Instant,
) -> (bool, Option<Duration>) {
    let Some(publication) = publication else {
        return (slot.take().is_some(), None);
    };
    let mut countdown = match slot.take() {
        Some(current) if current.publication == publication => current,
        _ => Countdown {
            publication,
            observed: now,
            remaining_ms: publication.retry_after_ms,
        },
    };
    let elapsed = u64::try_from(
        now.saturating_duration_since(countdown.observed)
            .as_millis(),
    )
    .unwrap_or(u64::MAX);
    let remaining = publication.retry_after_ms.saturating_sub(elapsed);
    let ticked = remaining.div_ceil(1000) != countdown.remaining_ms.div_ceil(1000);
    countdown.remaining_ms = remaining;
    *slot = Some(countdown);
    let wake = (remaining > 0).then(|| Duration::from_millis((remaining - 1) % 1000 + 1));
    (ticked, wake)
}

/// The wait left for `recovery` as of the last [`poll`]; a publication not yet anchored has
/// just been received, so its whole delay remains.
pub fn remaining_ms(slot: Option<&Countdown>, recovery: &Value) -> Option<u64> {
    let publication = publication(recovery)?;
    Some(
        slot.filter(|countdown| countdown.publication == publication)
            .map_or(publication.retry_after_ms, |countdown| {
                countdown.remaining_ms
            }),
    )
}

/// The localized label and tone of `recovery`, or none when it is absent or of an unknown
/// kind. `remaining_ms` is the local countdown of a published `retry_after_ms`.
pub fn label(recovery: &Value, locale: &str, remaining_ms: Option<u64>) -> Option<(String, Tone)> {
    let mut recovery = Recovery::parse(recovery)?;
    if let Some(remaining) = remaining_ms {
        recovery.delay_seconds = remaining.div_ceil(1000);
        // The shared gateway label names the attempt about to run only while a retry
        // deadline is pending; a published delay is that deadline.
        if recovery.cause == Some(Cause::GatewayCutoff) {
            recovery.failed_attempt = recovery.failed_attempt.saturating_add(1);
        }
    }
    let locale = Locale::from_tag(locale).unwrap_or_default();
    Some((recovery.display(locale), recovery.kind.tone()))
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    AutoRetry,
    AutoRecovered,
    ManualRetryWithoutFast,
    ManualRecoveredWithoutFast,
    TerminalProviderError,
    UnsafeAssistantOutput,
    UnsafeToolStart,
    ContentFilter,
}

impl Kind {
    fn parse(recovery: &Value) -> Option<Kind> {
        Some(match recovery["kind"].as_str()? {
            "auto_retry" => Kind::AutoRetry,
            "auto_recovered" => Kind::AutoRecovered,
            "manual_retry_without_fast" => Kind::ManualRetryWithoutFast,
            "manual_recovered_without_fast" => Kind::ManualRecoveredWithoutFast,
            "terminal_provider_error" => Kind::TerminalProviderError,
            "unsafe_assistant_output" => Kind::UnsafeAssistantOutput,
            "unsafe_tool_start" => Kind::UnsafeToolStart,
            "content_filter" => Kind::ContentFilter,
            _ => return None,
        })
    }

    fn tone(self) -> Tone {
        match self {
            Kind::AutoRecovered | Kind::ManualRecoveredWithoutFast => Tone::Success,
            Kind::TerminalProviderError
            | Kind::UnsafeAssistantOutput
            | Kind::UnsafeToolStart
            | Kind::ContentFilter => Tone::Danger,
            Kind::AutoRetry | Kind::ManualRetryWithoutFast => Tone::Warning,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Cause {
    NetworkInterrupted,
    ConnectivityLost,
    ResponseInterrupted,
    ProviderStreamTimeout,
    ProviderUnavailable,
    GatewayCutoff,
    RateLimited,
    SystemResumed,
    Authentication,
    RequestLimitReached,
    CompactionPrepared,
}

impl Cause {
    fn parse(raw: &str) -> Option<Cause> {
        Some(match raw {
            "network_interrupted" => Cause::NetworkInterrupted,
            "connectivity_lost" => Cause::ConnectivityLost,
            "response_interrupted" => Cause::ResponseInterrupted,
            "provider_stream_timeout" => Cause::ProviderStreamTimeout,
            "provider_unavailable" => Cause::ProviderUnavailable,
            "gateway_cutoff" => Cause::GatewayCutoff,
            "rate_limited" => Cause::RateLimited,
            "system_resumed" => Cause::SystemResumed,
            "authentication" => Cause::Authentication,
            "request_limit_reached" => Cause::RequestLimitReached,
            "compaction_prepared" => Cause::CompactionPrepared,
            _ => return None,
        })
    }

    /// Paused and terminal states read differently from in-flight resumes for
    /// authentication and saved compaction.
    fn name(self, paused: bool) -> &'static Text {
        match self {
            Cause::NetworkInterrupted => &msg::NETWORK_INTERRUPTED,
            Cause::ConnectivityLost => &msg::CONNECTION_LOST,
            Cause::ResponseInterrupted => &msg::RESPONSE_ENDED,
            Cause::ProviderStreamTimeout => &msg::STREAM_TIMEOUT,
            Cause::ProviderUnavailable => &msg::PROVIDER_UNAVAILABLE,
            Cause::GatewayCutoff => &msg::GATEWAY_CUTOFF,
            Cause::RateLimited => &msg::RATE_LIMITED,
            Cause::SystemResumed => &msg::SYSTEM_RESUMED,
            Cause::Authentication if paused => &msg::AUTH_EXPIRED,
            Cause::Authentication => &msg::AUTH_REFRESHED,
            Cause::RequestLimitReached => &msg::REQUEST_LIMIT,
            Cause::CompactionPrepared if paused => &msg::COMPACTION_SAVED,
            Cause::CompactionPrepared => &msg::COMPACTION_RESUMING,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Action {
    RetryingRequest,
    ContinuingResponse,
    RegeneratingTool,
    ContinuingAfterTool,
    ReconcilingTool,
    WaitingForConnectivity,
    CheckingLiveness,
    Paused,
}

impl Action {
    fn parse(raw: &str) -> Option<Action> {
        Some(match raw {
            "retrying_request" => Action::RetryingRequest,
            "continuing_response" => Action::ContinuingResponse,
            "regenerating_tool" => Action::RegeneratingTool,
            "continuing_after_tool" => Action::ContinuingAfterTool,
            "reconciling_tool" => Action::ReconcilingTool,
            "waiting_for_connectivity" => Action::WaitingForConnectivity,
            "checking_liveness" => Action::CheckingLiveness,
            "paused" => Action::Paused,
            _ => return None,
        })
    }

    fn text(self) -> &'static Text {
        match self {
            Action::RetryingRequest => &msg::RETRYING,
            Action::ContinuingResponse => &msg::RESTARTING,
            Action::RegeneratingTool => &msg::REGENERATING,
            Action::ContinuingAfterTool => &msg::AFTER_TOOL,
            Action::ReconcilingTool => &msg::RECONCILING,
            Action::WaitingForConnectivity => &msg::WAITING,
            Action::CheckingLiveness => &msg::CHECKING,
            Action::Paused => &msg::PAUSED,
        }
    }
}

/// The Zig `RouteRecoveryStatus` fields a label reads.
struct Recovery<'a> {
    kind: Kind,
    failed_attempt: u64,
    succeeded_attempt: u64,
    attempt_limit: u64,
    cause: Option<Cause>,
    action: Option<Action>,
    surface_stall: bool,
    delay_seconds: u64,
    diagnostic: Option<Cow<'a, str>>,
}

/// `ModelFailureDiagnostic.max_bytes`. With the diagnostic bounded, every label fits the
/// Zig label buffer, so its overflow fallbacks never apply.
const DIAGNOSTIC_MAX_BYTES: usize = 256;

impl<'a> Recovery<'a> {
    fn parse(recovery: &'a Value) -> Option<Self> {
        let count = |field: &str| recovery[field].as_u64().unwrap_or(0);
        Some(Recovery {
            kind: Kind::parse(recovery)?,
            failed_attempt: count("failed_attempt"),
            succeeded_attempt: count("succeeded_attempt"),
            attempt_limit: count("attempt_limit"),
            cause: recovery["cause"].as_str().and_then(Cause::parse),
            action: recovery["action"].as_str().and_then(Action::parse),
            surface_stall: recovery["required_action"] == "surface_stall",
            delay_seconds: count("delay_seconds"),
            diagnostic: recovery["diagnostic"].as_str().map(bounded_diagnostic),
        })
    }

    fn display(&self, locale: Locale) -> String {
        let l = locale as usize;
        match self.kind {
            Kind::AutoRetry => self.retry_label(l),
            Kind::AutoRecovered => fill(
                msg::RECOVERED_ATTEMPT[l],
                &[&self.succeeded_attempt.to_string()],
            ),
            Kind::ManualRetryWithoutFast => match &self.diagnostic {
                Some(diagnostic) => fill(msg::MANUAL_RETRY_DETAIL[l], &[diagnostic]),
                None => msg::MANUAL_RETRY[l].into(),
            },
            Kind::ManualRecoveredWithoutFast => msg::RECOVERED_FAST[l].into(),
            Kind::TerminalProviderError => self.paused_label(locale),
            Kind::UnsafeAssistantOutput => {
                self.fixed_failure(msg::RESPONSE_INTERRUPTED[l], msg::PARTIAL_PRESERVED[l])
            }
            Kind::UnsafeToolStart => {
                self.fixed_failure(msg::TOOL_REVIEW[l], msg::CONTEXT_PRESERVED[l])
            }
            Kind::ContentFilter => self.fixed_failure(msg::BLOCKED[l], msg::CONTENT_FILTER[l]),
        }
    }

    /// Fixed failures show the raw diagnostic, as the Zig label does.
    fn fixed_failure(&self, cause: &str, action: &str) -> String {
        match &self.diagnostic {
            Some(diagnostic) => fill(PAIR_DETAIL, &[cause, diagnostic, action]),
            None => fill(PAIR, &[cause, action]),
        }
    }

    fn retry_label(&self, l: usize) -> String {
        if self.cause == Some(Cause::GatewayCutoff) {
            return self.gateway_retry_label(l);
        }
        let cause = self.cause.unwrap_or(Cause::ProviderUnavailable).name(false)[l];
        let action_value = self.action.unwrap_or(Action::RetryingRequest);
        let action = action_value.text()[l];
        let delay = self.delay_seconds.to_string();
        // Connectivity waits and liveness probes are un-budgeted: no attempt counter and no
        // raw error names, just the honest current state.
        if matches!(
            action_value,
            Action::WaitingForConnectivity | Action::CheckingLiveness
        ) {
            return if self.delay_seconds > 0 {
                fill(msg::WAIT_SECONDS[l], &[cause, action, &delay])
            } else {
                fill(PAIR, &[cause, action])
            };
        }
        match (&self.diagnostic, self.delay_seconds > 0) {
            (Some(diagnostic), true) => fill(
                msg::RETRY_DETAIL_SECONDS[l],
                &[cause, human(diagnostic, l), action, &delay],
            ),
            (None, true) => fill(msg::RETRY_SECONDS[l], &[cause, action, &delay]),
            (Some(diagnostic), false) => fill(PAIR_DETAIL, &[cause, human(diagnostic, l), action]),
            (None, false) => fill(PAIR, &[cause, action]),
        }
    }

    /// The wait row names the attempt about to run; the in-flight beat (no deadline)
    /// already carries the attempt it is running.
    fn gateway_retry_label(&self, l: usize) -> String {
        let what = self
            .diagnostic
            .as_deref()
            .unwrap_or(msg::GATEWAY_DEFAULT[l]);
        let next = self.failed_attempt.to_string();
        let limit = self.attempt_limit.to_string();
        if self.delay_seconds > 0 {
            fill(
                msg::GATEWAY_RETRY_SECONDS[l],
                &[what, &next, &limit, &self.delay_seconds.to_string()],
            )
        } else {
            fill(msg::GATEWAY_RETRY[l], &[what, &next, &limit])
        }
    }

    fn paused_label(&self, locale: Locale) -> String {
        let l = locale as usize;
        if self.surface_stall {
            let cause = self
                .cause
                .map_or(msg::RESPONSE_FAILED[l], |cause| cause.name(true)[l]);
            return match &self.diagnostic {
                Some(diagnostic) => fill(msg::STALL_DETAIL[l], &[cause, human(diagnostic, l)]),
                None => fill(msg::STALL[l], &[cause]),
            };
        }
        let Some(cause) = self.cause else {
            return self.ended_label(msg::PROVIDER_UNAVAILABLE[l], locale);
        };
        let failed = self.failed_attempt.to_string();
        // Paused causes show the raw diagnostic, as the Zig label does.
        let paused = |detail: &Text, plain: &Text, args: &[&str]| match &self.diagnostic {
            Some(diagnostic) => {
                let mut with = vec![diagnostic.as_ref()];
                with.extend_from_slice(args);
                fill(detail[l], &with)
            }
            None => fill(plain[l], args),
        };
        match cause {
            Cause::GatewayCutoff => {
                let what = self
                    .diagnostic
                    .as_deref()
                    .unwrap_or(msg::GATEWAY_DEFAULT[l]);
                fill(
                    msg::GATEWAY_STOPPED[l],
                    &[what, &failed, self.plural(locale)],
                )
            }
            Cause::RateLimited => paused(&msg::RATE_PAUSED_DETAIL, &msg::RATE_PAUSED, &[&failed]),
            Cause::SystemResumed => paused(&msg::WAKE_PAUSED_DETAIL, &msg::WAKE_PAUSED, &[&failed]),
            Cause::ProviderStreamTimeout => paused(
                &msg::TIMEOUT_PAUSED_DETAIL,
                &msg::TIMEOUT_PAUSED,
                &[&failed],
            ),
            Cause::RequestLimitReached => paused(
                &msg::LIMIT_PAUSED_DETAIL,
                &msg::LIMIT_PAUSED,
                &[&failed, &self.attempt_limit.to_string()],
            ),
            _ => self.ended_label(cause.name(true)[l], locale),
        }
    }

    fn ended_label(&self, name: &str, locale: Locale) -> String {
        let l = locale as usize;
        // A lifecycle/safety pause can resume; a terminal stop is honest about ending.
        let state = if self.action == Some(Action::Paused) {
            msg::PAUSED[l]
        } else {
            msg::STOPPED[l]
        };
        let failed = self.failed_attempt.to_string();
        let plural = self.plural(locale);
        match &self.diagnostic {
            Some(diagnostic) => fill(
                msg::ENDED_DETAIL[l],
                &[name, human(diagnostic, l), state, &failed, plural],
            ),
            None => fill(msg::ENDED[l], &[name, state, &failed, plural]),
        }
    }

    fn plural(&self, locale: Locale) -> &'static str {
        if locale != Locale::En || self.failed_attempt == 1 {
            ""
        } else {
            "s"
        }
    }
}

/// `ModelFailureDiagnostic.init`: longer text keeps a UTF-8 prefix and an ellipsis.
fn bounded_diagnostic(raw: &str) -> Cow<'_, str> {
    if raw.len() <= DIAGNOSTIC_MAX_BYTES {
        return Cow::Borrowed(raw);
    }
    let mut end = DIAGNOSTIC_MAX_BYTES - 3;
    while !raw.is_char_boundary(end) {
        end -= 1;
    }
    Cow::Owned(format!("{}...", &raw[..end]))
}

/// Machine transport identifiers have localized labels; provider prose passes through.
fn human(diagnostic: &str, l: usize) -> &str {
    let text = match diagnostic {
        "ReadFailed" | "WriteFailed" => &msg::DIAGNOSTIC_DROPPED,
        "HttpConnectionClosing" => &msg::DIAGNOSTIC_CLOSED,
        "ConnectionResetByPeer" => &msg::DIAGNOSTIC_RESET,
        "ConnectionRefused" => &msg::DIAGNOSTIC_REFUSED,
        "ConnectionTimedOut" => &msg::DIAGNOSTIC_CONNECTION_TIMEOUT,
        "Timeout" => &msg::DIAGNOSTIC_TIMEOUT,
        "ResponseHeadTimeout" => &msg::DIAGNOSTIC_HEAD_TIMEOUT,
        "StreamStalled" => &msg::DIAGNOSTIC_STALLED,
        "UnknownHostName" => &msg::DIAGNOSTIC_RESOLVE,
        "NameServerFailure" => &msg::DIAGNOSTIC_DNS,
        "NetworkUnreachable" => &msg::DIAGNOSTIC_NETWORK_UNREACHABLE,
        "NetworkDown" => &msg::DIAGNOSTIC_NETWORK_DOWN,
        "HostUnreachable" => &msg::DIAGNOSTIC_HOST_UNREACHABLE,
        "NetworkInterrupted" => &msg::DIAGNOSTIC_NETWORK_INTERRUPTED,
        "StreamInterrupted" => &msg::DIAGNOSTIC_STREAM_INTERRUPTED,
        _ => return diagnostic,
    };
    text[l]
}

/// Replaces each `{}` in `template` with the next of `args`.
fn fill(template: &str, args: &[&str]) -> String {
    let mut out =
        String::with_capacity(template.len() + args.iter().map(|arg| arg.len()).sum::<usize>());
    let mut rest = template;
    let mut args = args.iter();
    while let Some(at) = rest.find("{}") {
        out.push_str(&rest[..at]);
        out.push_str(args.next().copied().unwrap_or(""));
        rest = &rest[at + 2..];
    }
    out.push_str(rest);
    out
}

/// English, Chinese and Japanese, in [`Locale`] order.
type Text = [&'static str; 3];

/// `recovery_warning_pair` and `recovery_warning_detail`, the same in every locale.
const PAIR: &str = "⚠ {}  {}";
const PAIR_DETAIL: &str = "⚠ {}  {}  {}";

/// The `activity_recovery_*` output catalog entries.
mod msg {
    use super::Text;

    pub const RECOVERED_ATTEMPT: Text = [
        "✓ recovered  succeeded on attempt {}",
        "✓ 已恢复  第 {} 次尝试成功",
        "✓ 復旧しました  {} 回目の試行で成功",
    ];
    pub const RECOVERED_FAST: Text = [
        "✓ recovered  Fast disabled",
        "✓ 已恢复  已禁用 Fast",
        "✓ 復旧しました  Fast 無効",
    ];
    pub const RESPONSE_INTERRUPTED: Text =
        ["Response interrupted", "响应中断", "応答が中断されました"];
    pub const PARTIAL_PRESERVED: Text = [
        "partial output preserved",
        "已保留部分输出",
        "部分的な出力を保持",
    ];
    pub const TOOL_REVIEW: Text = [
        "Tool state needs review",
        "工具状态需要检查",
        "ツールの状態の確認が必要です",
    ];
    pub const CONTEXT_PRESERVED: Text = ["context preserved", "已保留上下文", "コンテキストを保持"];
    pub const BLOCKED: Text = ["blocked", "已阻止", "ブロックされました"];
    pub const CONTENT_FILTER: Text = ["content filter", "内容过滤", "コンテンツフィルター"];
    pub const MANUAL_RETRY_DETAIL: Text = [
        "⚠ Provider route unavailable  {}  continuing without Fast",
        "⚠ 提供方路由不可用  {}  禁用 Fast 后继续",
        "⚠ プロバイダーの経路が利用できません  {}  Fast を無効にして続行",
    ];
    pub const MANUAL_RETRY: Text = [
        "⚠ Provider route unavailable  continuing without Fast",
        "⚠ 提供方路由不可用  禁用 Fast 后继续",
        "⚠ プロバイダーの経路が利用できません  Fast を無効にして続行",
    ];
    pub const NETWORK_INTERRUPTED: Text = [
        "Network interrupted",
        "网络中断",
        "ネットワークが中断されました",
    ];
    pub const CONNECTION_LOST: Text = ["Connection lost", "连接断开", "接続が切断されました"];
    pub const RESPONSE_ENDED: Text = [
        "Response ended early",
        "响应提前结束",
        "応答が途中で終了しました",
    ];
    pub const STREAM_TIMEOUT: Text = [
        "Gateway stream timed out",
        "网关流超时",
        "ゲートウェイのストリームがタイムアウトしました",
    ];
    pub const PROVIDER_UNAVAILABLE: Text = [
        "Provider unavailable",
        "提供方不可用",
        "プロバイダーが利用できません",
    ];
    pub const RATE_LIMITED: Text = ["Rate limited", "触发速率限制", "レート制限に達しました"];
    pub const SYSTEM_RESUMED: Text = [
        "Mac woke from sleep",
        "Mac 已从睡眠中唤醒",
        "Mac がスリープから復帰しました",
    ];
    pub const AUTH_REFRESHED: Text = [
        "Authentication refreshed",
        "认证已刷新",
        "認証を更新しました",
    ];
    pub const REQUEST_LIMIT: Text = [
        "Provider request limit reached",
        "已达到提供方请求限制",
        "プロバイダーへのリクエスト上限に達しました",
    ];
    pub const COMPACTION_RESUMING: Text = [
        "Resuming saved compaction",
        "正在恢复已保存的压缩",
        "保存済みの圧縮を再開中",
    ];
    pub const RETRYING: Text = ["retrying request", "重试请求", "リクエストを再試行"];
    pub const RESTARTING: Text = ["restarting response", "重新生成响应", "応答を再生成"];
    pub const REGENERATING: Text = [
        "regenerating unstarted tool",
        "重新生成尚未启动的工具",
        "未開始のツールを再生成",
    ];
    pub const AFTER_TOOL: Text = [
        "continuing after confirmed tool",
        "已确认工具完成，继续执行",
        "確認済みのツールの後から続行",
    ];
    pub const RECONCILING: Text = [
        "checking uncertain tool state",
        "检查不确定的工具状态",
        "不確かなツールの状態を確認",
    ];
    pub const WAITING: Text = ["waiting for connection", "等待连接", "接続を待機"];
    pub const CHECKING: Text = ["checking the connection", "检查连接", "接続を確認"];
    pub const PAUSED: Text = ["recovery paused", "恢复已暂停", "復旧を一時停止"];
    pub const WAIT_SECONDS: Text = ["⚠ {}  {}  {}s", "⚠ {}  {}  {}秒", "⚠ {}  {}  {}秒"];
    pub const RETRY_DETAIL_SECONDS: Text = [
        "⚠ {}  {}  {} in {}s",
        "⚠ {}  {}  {}，{}秒后执行",
        "⚠ {}  {}  {}まで {}秒",
    ];
    pub const RETRY_SECONDS: Text = [
        "⚠ {}  {} in {}s",
        "⚠ {}  {}，{}秒后执行",
        "⚠ {}  {}まで {}秒",
    ];
    pub const GATEWAY_DEFAULT: Text = [
        "gateway closed the request before the model responded",
        "网关在模型响应前关闭了请求",
        "モデルが応答する前にゲートウェイがリクエストを閉じました",
    ];
    pub const GATEWAY_RETRY_SECONDS: Text = [
        "⚠ {}; retrying (attempt {}/{}) in {}s",
        "⚠ {}；正在重试（第 {}/{} 次），{}秒后执行",
        "⚠ {}；再試行（{}/{} 回目）まで {}秒",
    ];
    pub const GATEWAY_RETRY: Text = [
        "⚠ {}; retrying (attempt {}/{})",
        "⚠ {}；正在重试（第 {}/{} 次）",
        "⚠ {}；再試行（{}/{} 回目）",
    ];
    pub const GATEWAY_CUTOFF: Text = ["Gateway cutoff", "网关中断", "ゲートウェイによる切断"];
    pub const AUTH_EXPIRED: Text = [
        "Authentication expired",
        "认证已过期",
        "認証の有効期限が切れました",
    ];
    pub const COMPACTION_SAVED: Text = ["Saved compaction", "已保存的压缩", "保存済みの圧縮"];
    pub const RESPONSE_FAILED: Text = ["Response failed", "响应失败", "応答に失敗しました"];
    pub const STALL_DETAIL: Text = [
        "⚠ {}  {}  kept failing at the same point  stopped",
        "⚠ {}  {}  在同一位置反复失败  已停止",
        "⚠ {}  {}  同じ箇所で失敗を繰り返したため停止",
    ];
    pub const STALL: Text = [
        "⚠ {}  kept failing at the same point  stopped",
        "⚠ {}  在同一位置反复失败  已停止",
        "⚠ {}  同じ箇所で失敗を繰り返したため停止",
    ];
    pub const GATEWAY_STOPPED: Text = [
        "⚠ Gateway cutoff  {}  stopped after {} attempt{}  lower the effort or shorten the request so the model answers before the gateway deadline",
        "⚠ 网关中断  {}  尝试 {} 次{}后停止  请降低推理强度或缩短请求，使模型在网关截止前响应",
        "⚠ ゲートウェイによる切断  {}  {} 回{}の試行後に停止  推論の強度を下げるかリクエストを短くし、ゲートウェイの期限内に応答できるようにしてください",
    ];
    pub const RATE_PAUSED_DETAIL: Text = [
        "⚠ Rate limited  {}  server requested a longer wait  recovery paused  attempt {}",
        "⚠ 触发速率限制  {}  服务器要求更长的等待时间  恢复已暂停  第 {} 次尝试",
        "⚠ レート制限に達しました  {}  サーバーがより長い待機を要求  復旧を一時停止  {} 回目の試行",
    ];
    pub const RATE_PAUSED: Text = [
        "⚠ Rate limited  server requested a longer wait  recovery paused  attempt {}",
        "⚠ 触发速率限制  服务器要求更长的等待时间  恢复已暂停  第 {} 次尝试",
        "⚠ レート制限に達しました  サーバーがより長い待機を要求  復旧を一時停止  {} 回目の試行",
    ];
    pub const WAKE_PAUSED_DETAIL: Text = [
        "⚠ Mac woke from sleep  {}  connection still unavailable  recovery paused  attempt {}",
        "⚠ Mac 已从睡眠中唤醒  {}  连接仍不可用  恢复已暂停  第 {} 次尝试",
        "⚠ Mac がスリープから復帰しました  {}  接続はまだ利用できません  復旧を一時停止  {} 回目の試行",
    ];
    pub const WAKE_PAUSED: Text = [
        "⚠ Mac woke from sleep  connection still unavailable  recovery paused  attempt {}",
        "⚠ Mac 已从睡眠中唤醒  连接仍不可用  恢复已暂停  第 {} 次尝试",
        "⚠ Mac がスリープから復帰しました  接続はまだ利用できません  復旧を一時停止  {} 回目の試行",
    ];
    pub const TIMEOUT_PAUSED_DETAIL: Text = [
        "⚠ Gateway stream timed out  {}  automatic retry paused  attempt {}",
        "⚠ 网关流超时  {}  自动重试已暂停  第 {} 次尝试",
        "⚠ ゲートウェイのストリームがタイムアウトしました  {}  自動再試行を一時停止  {} 回目の試行",
    ];
    pub const TIMEOUT_PAUSED: Text = [
        "⚠ Gateway stream timed out  automatic retry paused  attempt {}",
        "⚠ 网关流超时  自动重试已暂停  第 {} 次尝试",
        "⚠ ゲートウェイのストリームがタイムアウトしました  自動再試行を一時停止  {} 回目の試行",
    ];
    pub const LIMIT_PAUSED_DETAIL: Text = [
        "⚠ Response paused  {}  {}/{} provider-request safety limit reached",
        "⚠ 响应已暂停  {}  已达到提供方请求安全限制 {}/{}",
        "⚠ 応答を一時停止  {}  プロバイダーへのリクエストの安全上限 {}/{} に到達",
    ];
    pub const LIMIT_PAUSED: Text = [
        "⚠ Response paused  {}/{} provider-request safety limit reached",
        "⚠ 响应已暂停  已达到提供方请求安全限制 {}/{}",
        "⚠ 応答を一時停止  プロバイダーへのリクエストの安全上限 {}/{} に到達",
    ];
    pub const STOPPED: Text = ["stopped", "已停止", "停止"];
    pub const ENDED_DETAIL: Text = [
        "⚠ {}  {}  {} after {} attempt{}",
        "⚠ {}  {}  {}，已尝试 {} 次{}",
        "⚠ {}  {}  {}（{} 回{}の試行後）",
    ];
    pub const ENDED: Text = [
        "⚠ {}  {} after {} attempt{}",
        "⚠ {}  {}，已尝试 {} 次{}",
        "⚠ {}  {}（{} 回{}の試行後）",
    ];
    pub const DIAGNOSTIC_DROPPED: Text = ["connection dropped", "连接断开", "接続が切れました"];
    pub const DIAGNOSTIC_CLOSED: Text = ["connection closed", "连接已关闭", "接続が閉じられました"];
    pub const DIAGNOSTIC_RESET: Text =
        ["connection reset", "连接已重置", "接続がリセットされました"];
    pub const DIAGNOSTIC_REFUSED: Text =
        ["connection refused", "连接被拒绝", "接続が拒否されました"];
    pub const DIAGNOSTIC_CONNECTION_TIMEOUT: Text = [
        "connection timed out",
        "连接超时",
        "接続がタイムアウトしました",
    ];
    pub const DIAGNOSTIC_TIMEOUT: Text = ["timed out", "超时", "タイムアウトしました"];
    pub const DIAGNOSTIC_HEAD_TIMEOUT: Text = [
        "response did not start in time",
        "响应未及时开始",
        "応答が時間内に開始されませんでした",
    ];
    pub const DIAGNOSTIC_STALLED: Text = ["stream stalled", "流已停滞", "ストリームが停止しました"];
    pub const DIAGNOSTIC_RESOLVE: Text = [
        "cannot resolve host",
        "无法解析主机",
        "ホストを解決できません",
    ];
    pub const DIAGNOSTIC_DNS: Text = [
        "DNS lookup failed",
        "DNS 查询失败",
        "DNS 検索に失敗しました",
    ];
    pub const DIAGNOSTIC_NETWORK_UNREACHABLE: Text = [
        "network unreachable",
        "网络不可达",
        "ネットワークに到達できません",
    ];
    pub const DIAGNOSTIC_NETWORK_DOWN: Text = [
        "network is down",
        "网络已断开",
        "ネットワークが停止しています",
    ];
    pub const DIAGNOSTIC_HOST_UNREACHABLE: Text =
        ["host unreachable", "主机不可达", "ホストに到達できません"];
    pub const DIAGNOSTIC_NETWORK_INTERRUPTED: Text = [
        "network interrupted",
        "网络中断",
        "ネットワークが中断されました",
    ];
    pub const DIAGNOSTIC_STREAM_INTERRUPTED: Text =
        ["stream interrupted", "流中断", "ストリームが中断されました"];
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn en(recovery: &Value, remaining_ms: Option<u64>) -> (String, Tone) {
        label(recovery, "en", remaining_ms).expect("known recovery kind")
    }

    /// Wire statuses and the Zig `displayLabel` output for en, zh and ja, generated from
    /// src/core/shared/types.zig: the TUI footer's every-kind table, the Zig localized-label
    /// table, and further branches.
    const ZIG_LABELS: &[(&str, Text)] = &[
        (
            r#"{"kind":"auto_retry","failed_attempt":2,"succeeded_attempt":3,"cause":"response_interrupted","action":"retrying_request","required_action":"surface_stall","diagnostic":"StreamInterrupted"}"#,
            [
                "⚠ Response ended early  stream interrupted  retrying request",
                "⚠ 响应提前结束  流中断  重试请求",
                "⚠ 応答が途中で終了しました  ストリームが中断されました  リクエストを再試行",
            ],
        ),
        (
            r#"{"kind":"auto_recovered","failed_attempt":2,"succeeded_attempt":3,"cause":"response_interrupted","action":"retrying_request","required_action":"surface_stall","diagnostic":"StreamInterrupted"}"#,
            [
                "✓ recovered  succeeded on attempt 3",
                "✓ 已恢复  第 3 次尝试成功",
                "✓ 復旧しました  3 回目の試行で成功",
            ],
        ),
        (
            r#"{"kind":"manual_retry_without_fast","failed_attempt":2,"succeeded_attempt":3,"cause":"response_interrupted","action":"retrying_request","required_action":"surface_stall","diagnostic":"StreamInterrupted"}"#,
            [
                "⚠ Provider route unavailable  StreamInterrupted  continuing without Fast",
                "⚠ 提供方路由不可用  StreamInterrupted  禁用 Fast 后继续",
                "⚠ プロバイダーの経路が利用できません  StreamInterrupted  Fast を無効にして続行",
            ],
        ),
        (
            r#"{"kind":"manual_recovered_without_fast","failed_attempt":2,"succeeded_attempt":3,"cause":"response_interrupted","action":"retrying_request","required_action":"surface_stall","diagnostic":"StreamInterrupted"}"#,
            [
                "✓ recovered  Fast disabled",
                "✓ 已恢复  已禁用 Fast",
                "✓ 復旧しました  Fast 無効",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","failed_attempt":2,"succeeded_attempt":3,"cause":"response_interrupted","action":"retrying_request","required_action":"surface_stall","diagnostic":"StreamInterrupted"}"#,
            [
                "⚠ Response ended early  stream interrupted  kept failing at the same point  stopped",
                "⚠ 响应提前结束  流中断  在同一位置反复失败  已停止",
                "⚠ 応答が途中で終了しました  ストリームが中断されました  同じ箇所で失敗を繰り返したため停止",
            ],
        ),
        (
            r#"{"kind":"unsafe_assistant_output","failed_attempt":2,"succeeded_attempt":3,"cause":"response_interrupted","action":"retrying_request","required_action":"surface_stall","diagnostic":"StreamInterrupted"}"#,
            [
                "⚠ Response interrupted  StreamInterrupted  partial output preserved",
                "⚠ 响应中断  StreamInterrupted  已保留部分输出",
                "⚠ 応答が中断されました  StreamInterrupted  部分的な出力を保持",
            ],
        ),
        (
            r#"{"kind":"unsafe_tool_start","failed_attempt":2,"succeeded_attempt":3,"cause":"response_interrupted","action":"retrying_request","required_action":"surface_stall","diagnostic":"StreamInterrupted"}"#,
            [
                "⚠ Tool state needs review  StreamInterrupted  context preserved",
                "⚠ 工具状态需要检查  StreamInterrupted  已保留上下文",
                "⚠ ツールの状態の確認が必要です  StreamInterrupted  コンテキストを保持",
            ],
        ),
        (
            r#"{"kind":"content_filter","failed_attempt":2,"succeeded_attempt":3,"cause":"response_interrupted","action":"retrying_request","required_action":"surface_stall","diagnostic":"StreamInterrupted"}"#,
            [
                "⚠ blocked  StreamInterrupted  content filter",
                "⚠ 已阻止  StreamInterrupted  内容过滤",
                "⚠ ブロックされました  StreamInterrupted  コンテンツフィルター",
            ],
        ),
        (
            r#"{"kind":"auto_recovered","succeeded_attempt":2}"#,
            [
                "✓ recovered  succeeded on attempt 2",
                "✓ 已恢复  第 2 次尝试成功",
                "✓ 復旧しました  2 回目の試行で成功",
            ],
        ),
        (
            r#"{"kind":"manual_retry_without_fast"}"#,
            [
                "⚠ Provider route unavailable  continuing without Fast",
                "⚠ 提供方路由不可用  禁用 Fast 后继续",
                "⚠ プロバイダーの経路が利用できません  Fast を無効にして続行",
            ],
        ),
        (
            r#"{"kind":"manual_retry_without_fast","diagnostic":"provider detail"}"#,
            [
                "⚠ Provider route unavailable  provider detail  continuing without Fast",
                "⚠ 提供方路由不可用  provider detail  禁用 Fast 后继续",
                "⚠ プロバイダーの経路が利用できません  provider detail  Fast を無効にして続行",
            ],
        ),
        (
            r#"{"kind":"unsafe_assistant_output"}"#,
            [
                "⚠ Response interrupted  partial output preserved",
                "⚠ 响应中断  已保留部分输出",
                "⚠ 応答が中断されました  部分的な出力を保持",
            ],
        ),
        (
            r#"{"kind":"unsafe_tool_start","diagnostic":"provider detail"}"#,
            [
                "⚠ Tool state needs review  provider detail  context preserved",
                "⚠ 工具状态需要检查  provider detail  已保留上下文",
                "⚠ ツールの状態の確認が必要です  provider detail  コンテキストを保持",
            ],
        ),
        (
            r#"{"kind":"content_filter"}"#,
            [
                "⚠ blocked  content filter",
                "⚠ 已阻止  内容过滤",
                "⚠ ブロックされました  コンテンツフィルター",
            ],
        ),
        (
            r#"{"kind":"content_filter","diagnostic":"policy"}"#,
            [
                "⚠ blocked  policy  content filter",
                "⚠ 已阻止  policy  内容过滤",
                "⚠ ブロックされました  policy  コンテンツフィルター",
            ],
        ),
        (
            r#"{"kind":"auto_retry","cause":"network_interrupted","action":"waiting_for_connectivity"}"#,
            [
                "⚠ Network interrupted  waiting for connection",
                "⚠ 网络中断  等待连接",
                "⚠ ネットワークが中断されました  接続を待機",
            ],
        ),
        (
            r#"{"kind":"auto_retry","cause":"connectivity_lost","action":"checking_liveness","delay_seconds":5}"#,
            [
                "⚠ Connection lost  checking the connection  5s",
                "⚠ 连接断开  检查连接  5秒",
                "⚠ 接続が切断されました  接続を確認  5秒",
            ],
        ),
        (
            r#"{"kind":"auto_retry","cause":"authentication","diagnostic":"ReadFailed"}"#,
            [
                "⚠ Authentication refreshed  connection dropped  retrying request",
                "⚠ 认证已刷新  连接断开  重试请求",
                "⚠ 認証を更新しました  接続が切れました  リクエストを再試行",
            ],
        ),
        (
            r#"{"kind":"auto_retry","cause":"provider_unavailable","delay_seconds":5}"#,
            [
                "⚠ Provider unavailable  retrying request in 5s",
                "⚠ 提供方不可用  重试请求，5秒后执行",
                "⚠ プロバイダーが利用できません  リクエストを再試行まで 5秒",
            ],
        ),
        (
            r#"{"kind":"auto_retry","cause":"response_interrupted","delay_seconds":5,"diagnostic":"ReadFailed"}"#,
            [
                "⚠ Response ended early  connection dropped  retrying request in 5s",
                "⚠ 响应提前结束  连接断开  重试请求，5秒后执行",
                "⚠ 応答が途中で終了しました  接続が切れました  リクエストを再試行まで 5秒",
            ],
        ),
        (
            r#"{"kind":"auto_retry","failed_attempt":2,"attempt_limit":3,"cause":"gateway_cutoff","delay_seconds":5}"#,
            [
                "⚠ gateway closed the request before the model responded; retrying (attempt 2/3) in 5s",
                "⚠ 网关在模型响应前关闭了请求；正在重试（第 2/3 次），5秒后执行",
                "⚠ モデルが応答する前にゲートウェイがリクエストを閉じました；再試行（2/3 回目）まで 5秒",
            ],
        ),
        (
            r#"{"kind":"auto_retry","failed_attempt":1,"attempt_limit":4,"cause":"gateway_cutoff","diagnostic":"504 after 60s"}"#,
            [
                "⚠ 504 after 60s; retrying (attempt 1/4)",
                "⚠ 504 after 60s；正在重试（第 1/4 次）",
                "⚠ 504 after 60s；再試行（1/4 回目）",
            ],
        ),
        (
            r#"{"kind":"auto_retry","cause":"rate_limited","action":"continuing_response","diagnostic":"HTTP 429"}"#,
            [
                "⚠ Rate limited  HTTP 429  restarting response",
                "⚠ 触发速率限制  HTTP 429  重新生成响应",
                "⚠ レート制限に達しました  HTTP 429  応答を再生成",
            ],
        ),
        (
            r#"{"kind":"auto_retry","action":"regenerating_tool"}"#,
            [
                "⚠ Provider unavailable  regenerating unstarted tool",
                "⚠ 提供方不可用  重新生成尚未启动的工具",
                "⚠ プロバイダーが利用できません  未開始のツールを再生成",
            ],
        ),
        (
            r#"{"kind":"auto_retry","cause":"system_resumed","action":"continuing_after_tool","delay_seconds":2}"#,
            [
                "⚠ Mac woke from sleep  continuing after confirmed tool in 2s",
                "⚠ Mac 已从睡眠中唤醒  已确认工具完成，继续执行，2秒后执行",
                "⚠ Mac がスリープから復帰しました  確認済みのツールの後から続行まで 2秒",
            ],
        ),
        (
            r#"{"kind":"auto_retry","cause":"request_limit_reached","action":"reconciling_tool"}"#,
            [
                "⚠ Provider request limit reached  checking uncertain tool state",
                "⚠ 已达到提供方请求限制  检查不确定的工具状态",
                "⚠ プロバイダーへのリクエスト上限に達しました  不確かなツールの状態を確認",
            ],
        ),
        (
            r#"{"kind":"auto_retry","cause":"compaction_prepared","action":"paused"}"#,
            [
                "⚠ Resuming saved compaction  recovery paused",
                "⚠ 正在恢复已保存的压缩  恢复已暂停",
                "⚠ 保存済みの圧縮を再開中  復旧を一時停止",
            ],
        ),
        (
            r#"{"kind":"auto_retry","cause":"provider_stream_timeout","diagnostic":"ConnectionResetByPeer"}"#,
            [
                "⚠ Gateway stream timed out  connection reset  retrying request",
                "⚠ 网关流超时  连接已重置  重试请求",
                "⚠ ゲートウェイのストリームがタイムアウトしました  接続がリセットされました  リクエストを再試行",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","required_action":"surface_stall"}"#,
            [
                "⚠ Response failed  kept failing at the same point  stopped",
                "⚠ 响应失败  在同一位置反复失败  已停止",
                "⚠ 応答に失敗しました  同じ箇所で失敗を繰り返したため停止",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","cause":"response_interrupted","required_action":"surface_stall","diagnostic":"ReadFailed"}"#,
            [
                "⚠ Response ended early  connection dropped  kept failing at the same point  stopped",
                "⚠ 响应提前结束  连接断开  在同一位置反复失败  已停止",
                "⚠ 応答が途中で終了しました  接続が切れました  同じ箇所で失敗を繰り返したため停止",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","failed_attempt":1,"cause":"gateway_cutoff"}"#,
            [
                "⚠ Gateway cutoff  gateway closed the request before the model responded  stopped after 1 attempt  lower the effort or shorten the request so the model answers before the gateway deadline",
                "⚠ 网关中断  网关在模型响应前关闭了请求  尝试 1 次后停止  请降低推理强度或缩短请求，使模型在网关截止前响应",
                "⚠ ゲートウェイによる切断  モデルが応答する前にゲートウェイがリクエストを閉じました  1 回の試行後に停止  推論の強度を下げるかリクエストを短くし、ゲートウェイの期限内に応答できるようにしてください",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","failed_attempt":2,"cause":"gateway_cutoff","diagnostic":"504"}"#,
            [
                "⚠ Gateway cutoff  504  stopped after 2 attempts  lower the effort or shorten the request so the model answers before the gateway deadline",
                "⚠ 网关中断  504  尝试 2 次后停止  请降低推理强度或缩短请求，使模型在网关截止前响应",
                "⚠ ゲートウェイによる切断  504  2 回の試行後に停止  推論の強度を下げるかリクエストを短くし、ゲートウェイの期限内に応答できるようにしてください",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","failed_attempt":2,"cause":"rate_limited","diagnostic":"HTTP 429"}"#,
            [
                "⚠ Rate limited  HTTP 429  server requested a longer wait  recovery paused  attempt 2",
                "⚠ 触发速率限制  HTTP 429  服务器要求更长的等待时间  恢复已暂停  第 2 次尝试",
                "⚠ レート制限に達しました  HTTP 429  サーバーがより長い待機を要求  復旧を一時停止  2 回目の試行",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","failed_attempt":1,"cause":"rate_limited"}"#,
            [
                "⚠ Rate limited  server requested a longer wait  recovery paused  attempt 1",
                "⚠ 触发速率限制  服务器要求更长的等待时间  恢复已暂停  第 1 次尝试",
                "⚠ レート制限に達しました  サーバーがより長い待機を要求  復旧を一時停止  1 回目の試行",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","failed_attempt":2,"cause":"system_resumed"}"#,
            [
                "⚠ Mac woke from sleep  connection still unavailable  recovery paused  attempt 2",
                "⚠ Mac 已从睡眠中唤醒  连接仍不可用  恢复已暂停  第 2 次尝试",
                "⚠ Mac がスリープから復帰しました  接続はまだ利用できません  復旧を一時停止  2 回目の試行",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","failed_attempt":1,"cause":"system_resumed","diagnostic":"NetworkDown"}"#,
            [
                "⚠ Mac woke from sleep  NetworkDown  connection still unavailable  recovery paused  attempt 1",
                "⚠ Mac 已从睡眠中唤醒  NetworkDown  连接仍不可用  恢复已暂停  第 1 次尝试",
                "⚠ Mac がスリープから復帰しました  NetworkDown  接続はまだ利用できません  復旧を一時停止  1 回目の試行",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","failed_attempt":2,"cause":"provider_stream_timeout"}"#,
            [
                "⚠ Gateway stream timed out  automatic retry paused  attempt 2",
                "⚠ 网关流超时  自动重试已暂停  第 2 次尝试",
                "⚠ ゲートウェイのストリームがタイムアウトしました  自動再試行を一時停止  2 回目の試行",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","failed_attempt":1,"cause":"provider_stream_timeout","diagnostic":"Timeout"}"#,
            [
                "⚠ Gateway stream timed out  Timeout  automatic retry paused  attempt 1",
                "⚠ 网关流超时  Timeout  自动重试已暂停  第 1 次尝试",
                "⚠ ゲートウェイのストリームがタイムアウトしました  Timeout  自動再試行を一時停止  1 回目の試行",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","failed_attempt":3,"attempt_limit":3,"cause":"request_limit_reached"}"#,
            [
                "⚠ Response paused  3/3 provider-request safety limit reached",
                "⚠ 响应已暂停  已达到提供方请求安全限制 3/3",
                "⚠ 応答を一時停止  プロバイダーへのリクエストの安全上限 3/3 に到達",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","failed_attempt":10,"attempt_limit":10,"cause":"request_limit_reached","diagnostic":"limit"}"#,
            [
                "⚠ Response paused  limit  10/10 provider-request safety limit reached",
                "⚠ 响应已暂停  limit  已达到提供方请求安全限制 10/10",
                "⚠ 応答を一時停止  limit  プロバイダーへのリクエストの安全上限 10/10 に到達",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","failed_attempt":2,"cause":"compaction_prepared","action":"paused"}"#,
            [
                "⚠ Saved compaction  recovery paused after 2 attempts",
                "⚠ 已保存的压缩  恢复已暂停，已尝试 2 次",
                "⚠ 保存済みの圧縮  復旧を一時停止（2 回の試行後）",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","failed_attempt":1,"cause":"authentication"}"#,
            [
                "⚠ Authentication expired  stopped after 1 attempt",
                "⚠ 认证已过期  已停止，已尝试 1 次",
                "⚠ 認証の有効期限が切れました  停止（1 回の試行後）",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","failed_attempt":2,"diagnostic":"UnknownHostName"}"#,
            [
                "⚠ Provider unavailable  cannot resolve host  stopped after 2 attempts",
                "⚠ 提供方不可用  无法解析主机  已停止，已尝试 2 次",
                "⚠ プロバイダーが利用できません  ホストを解決できません  停止（2 回の試行後）",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","failed_attempt":1,"cause":"network_interrupted","diagnostic":"ReadFailed"}"#,
            [
                "⚠ Network interrupted  connection dropped  stopped after 1 attempt",
                "⚠ 网络中断  连接断开  已停止，已尝试 1 次",
                "⚠ ネットワークが中断されました  接続が切れました  停止（1 回の試行後）",
            ],
        ),
        (
            r#"{"kind":"terminal_provider_error","failed_attempt":3,"cause":"network_interrupted","diagnostic":"external provider message"}"#,
            [
                "⚠ Network interrupted  external provider message  stopped after 3 attempts",
                "⚠ 网络中断  external provider message  已停止，已尝试 3 次",
                "⚠ ネットワークが中断されました  external provider message  停止（3 回の試行後）",
            ],
        ),
    ];

    #[test]
    fn recovery_labels_match_the_shared_zig_labels_in_every_locale() {
        for (wire, expected) in ZIG_LABELS {
            let recovery: Value = serde_json::from_str(wire).unwrap();
            for (locale, expected) in ["en", "zh", "ja"].into_iter().zip(expected) {
                let (label, _) = label(&recovery, locale, None).unwrap();
                assert_eq!(&label, expected, "{locale} {wire}");
            }
        }
    }

    #[test]
    fn recovery_tones_follow_kind() {
        for (kind, tone) in [
            ("auto_retry", Tone::Warning),
            ("manual_retry_without_fast", Tone::Warning),
            ("auto_recovered", Tone::Success),
            ("manual_recovered_without_fast", Tone::Success),
            ("terminal_provider_error", Tone::Danger),
            ("unsafe_assistant_output", Tone::Danger),
            ("unsafe_tool_start", Tone::Danger),
            ("content_filter", Tone::Danger),
        ] {
            assert_eq!(en(&json!({"kind":kind}), None).1, tone, "{kind}");
        }
        assert!(label(&json!({"kind":"future_kind"}), "en", None).is_none());
        assert!(label(&Value::Null, "en", None).is_none());
    }

    #[test]
    fn recovery_provider_failure_shows_cause_diagnostic_and_countdown() {
        let recovery = json!({"kind":"auto_retry","cause":"provider_unavailable",
            "action":"retrying_request","failed_attempt":12,"attempt_limit":10,
            "diagnostic":"fake internal error","retry_after_ms":3000,"published_at_ms":123});
        let (text, tone) = en(&recovery, remaining_ms(None, &recovery));
        assert_eq!(
            text,
            "⚠ Provider unavailable  fake internal error  retrying request in 3s"
        );
        assert_eq!(tone, Tone::Warning);
        let terminal = json!({"kind":"terminal_provider_error","cause":"provider_unavailable",
            "failed_attempt":12,"attempt_limit":10,"diagnostic":"fake internal error"});
        assert_eq!(
            en(&terminal, remaining_ms(None, &terminal)),
            (
                "⚠ Provider unavailable  fake internal error  stopped after 12 attempts".into(),
                Tone::Danger
            )
        );
    }

    #[test]
    fn recovery_countdown_anchors_publication_once_and_ticks_each_second() {
        let recovery = json!({"kind":"auto_retry","cause":"response_interrupted",
            "diagnostic":"StreamInterrupted","action":"retrying_request",
            "retry_after_ms":3000,"published_at_ms":123});
        let start = Instant::now();
        let mut slot = None;
        let shown =
            |slot: &Option<Countdown>| en(&recovery, remaining_ms(slot.as_ref(), &recovery)).0;

        let (_, wake) = poll(&mut slot, publication(&recovery), start);
        assert_eq!(wake, Some(Duration::from_millis(1000)));
        assert!(shown(&slot).contains("Response ended early  stream interrupted"));
        assert!(shown(&slot).contains("in 3s"));

        let (ticked, wake) = poll(
            &mut slot,
            publication(&recovery),
            start + Duration::from_millis(500),
        );
        assert!(!ticked);
        assert_eq!(wake, Some(Duration::from_millis(500)));
        assert!(shown(&slot).contains("in 3s"));

        let (ticked, _) = poll(
            &mut slot,
            publication(&recovery),
            start + Duration::from_millis(1000),
        );
        assert!(ticked);
        assert!(shown(&slot).contains("in 2s"));

        let (ticked, wake) = poll(
            &mut slot,
            publication(&recovery),
            start + Duration::from_millis(4000),
        );
        assert!(ticked);
        assert_eq!(wake, None);
        assert_eq!(
            shown(&slot),
            "⚠ Response ended early  stream interrupted  retrying request"
        );

        // A new publication re-anchors at its own receipt; a cleared recovery clears.
        let next = json!({"kind":"auto_retry","retry_after_ms":2000,"published_at_ms":456});
        poll(
            &mut slot,
            publication(&next),
            start + Duration::from_millis(5000),
        );
        assert_eq!(remaining_ms(slot.as_ref(), &next), Some(2000));
        assert_eq!(remaining_ms(slot.as_ref(), &recovery), Some(3000));
        assert!(poll(&mut slot, publication(&Value::Null), start).0);
        assert!(slot.is_none());
    }

    #[test]
    fn recovery_gateway_countdown_names_the_attempt_about_to_run() {
        let recovery = json!({"kind":"auto_retry","cause":"gateway_cutoff","failed_attempt":1,
            "attempt_limit":4,"diagnostic":"504","retry_after_ms":2000,"published_at_ms":1});
        assert_eq!(
            en(&recovery, remaining_ms(None, &recovery)).0,
            "⚠ 504; retrying (attempt 2/4) in 2s"
        );
        let in_flight = json!({"kind":"auto_retry","cause":"gateway_cutoff","failed_attempt":2,
            "attempt_limit":4,"diagnostic":"504"});
        assert_eq!(
            en(&in_flight, remaining_ms(None, &in_flight)).0,
            "⚠ 504; retrying (attempt 2/4)"
        );
    }

    #[test]
    fn recovery_diagnostic_is_bounded_like_the_zig_diagnostic() {
        let long = format!("provider_error: {}", "é".repeat(200));
        let (text, _) = en(
            &json!({"kind":"unsafe_assistant_output","diagnostic":long}),
            None,
        );
        assert_eq!(text.len(), 307);
        assert!(text.ends_with("é...  partial output preserved"));
        let gateway = json!({"kind":"terminal_provider_error","cause":"gateway_cutoff",
            "failed_attempt":3,"diagnostic":"x".repeat(300)});
        let (text, _) = label(&gateway, "ja", None).unwrap();
        assert_eq!(text.len(), 460);
        assert!(text.contains(&format!("{}...  3 回の試行後に停止", "x".repeat(253))));
    }
}
