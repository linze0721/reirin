//! Typed JSON-RPC contract for the daemon protocol (`STANDARD.md`, Desktop Client and Daemon Protocol).
//!
//! Extensible tagged payloads retain unrecognized JSON in `Unknown`, including
//! the original discriminator. Common envelope fields stay directly accessible.

use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::Value;
use std::collections::BTreeMap;
use std::fmt;

pub const REIRIN_PROTOCOL_VERSION: u32 = 1;
pub const MAX_LINE_BYTES: usize = 16 * 1024 * 1024;
pub const COMMAND_OUTPUT_TAIL_BYTES: usize = 1024 * 1024;
pub const APPLICATION_ERROR_CODE: i64 = -32000;
pub type JsonObject = BTreeMap<String, Value>;

// Optional fields are omitted, not fabricated as zero or empty values. A third
// group holds optional fields whose explicit `null` is preserved on re-encode.
macro_rules! data {
    ($name:ident { $($field:ident : $ty:ty),* $(,)? }) => {
        data!($name { $($field: $ty),* } {} {});
    };
    ($name:ident { $($field:ident : $ty:ty),* $(,)? } { $($opt:ident : $oty:ty),* $(,)? }) => {
        data!($name { $($field: $ty),* } { $($opt: $oty),* } {});
    };
    ($name:ident { $($field:ident : $ty:ty),* $(,)? } { $($opt:ident : $oty:ty),* $(,)? }
        { $($nul:ident : $nty:ty),* $(,)? }) => {
        #[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
        pub struct $name {
            $(pub $field: $ty,)*
            $(#[serde(default, skip_serializing_if = "Option::is_none")]
              pub $opt: Option<$oty>,)*
            $(#[serde(default, deserialize_with = "deserialize_optional_nullable", skip_serializing_if = "Option::is_none")]
              pub $nul: Option<Option<$nty>>,)*
        }
    };
}

// Nullable optional fields distinguish omission from an explicit no-override.
macro_rules! nullable_data {
    ($name:ident { $($field:ident : $ty:ty),* $(,)? }) => {
        #[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
        pub struct $name {
            $(#[serde(default, deserialize_with = "deserialize_optional_nullable", skip_serializing_if = "Option::is_none")]
              pub $field: Option<Option<$ty>> ,)*
        }
    };
}

macro_rules! string_enum {
    ($name:ident { $($variant:ident => $wire:literal),* $(,)? }) => {
        #[derive(Clone, Debug, PartialEq, Eq)]
        pub enum $name { $($variant,)* Unknown(String) }
        impl $name {
            pub fn as_str(&self) -> &str {
                match self { $(Self::$variant => $wire,)* Self::Unknown(value) => value }
            }
        }
        impl Serialize for $name {
            fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                serializer.serialize_str(self.as_str())
            }
        }
        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                let value = String::deserialize(deserializer)?;
                Ok(match value.as_str() { $($wire => Self::$variant,)* _ => Self::Unknown(value) })
            }
        }
    };
}

// Deserialize a recognized payload strictly; do not hide malformed known shapes
// behind Unknown. Unknown variants retain their complete remaining JSON object.
macro_rules! tagged_payload {
    ($name:ident, $tag:literal, { $($variant:ident($ty:ty) => $wire:literal),* $(,)? }) => {
        #[derive(Clone, Debug, PartialEq)]
        pub enum $name { $($variant($ty),)* Unknown(Value) }
        impl Serialize for $name {
            fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                #[derive(Serialize)]
                #[serde(tag = $tag)]
                enum Known<'a> { $(#[serde(rename = $wire)] $variant(&'a $ty),)* }
                match self {
                    $(Self::$variant(value) => Known::$variant(value).serialize(serializer),)*
                    Self::Unknown(raw) => raw.serialize(serializer),
                }
            }
        }
        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                let mut raw = Value::deserialize(deserializer)?;
                let tag = raw.get($tag).and_then(Value::as_str)
                    .ok_or_else(|| serde::de::Error::custom(concat!("missing string discriminator ", $tag)))?;
                match tag {
                    $($wire => {
                        if let Some(object) = raw.as_object_mut() { object.remove($tag); }
                        serde_json::from_value(raw).map(Self::$variant).map_err(serde::de::Error::custom)
                    },)*
                    _ => Ok(Self::Unknown(raw)),
                }
            }
        }
    };
}

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(untagged)]
pub enum RequestId {
    Integer(i64),
    Unsigned(u64),
    String(String),
}

data!(RpcRequest { jsonrpc: String, id: RequestId, method: String } { params: Value });
data!(RpcNotification { jsonrpc: String, method: String } { params: Value });
data!(RpcSuccess {
    jsonrpc: String,
    id: RequestId,
    result: Value
});
data!(RpcFailure { jsonrpc: String, error: RpcError, id: Option<RequestId> });

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum RpcMessage {
    Request(RpcRequest),
    Notification(RpcNotification),
    Success(RpcSuccess),
    Failure(RpcFailure),
}

data!(RpcError { code: i64, message: String } { data: Value });
impl fmt::Display for RpcError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{} ({})", self.message, self.code)
    }
}
impl std::error::Error for RpcError {}
impl RpcError {
    pub fn application_code(&self) -> Option<ErrorCode> {
        self.data
            .as_ref()?
            .get("code")?
            .as_str()
            .map(ErrorCode::from)
    }
}
string_enum!(ErrorCode {
    DaemonVersionMismatch => "daemon_version_mismatch", DaemonBusy => "daemon_busy",
    SessionNotFound => "session_not_found", SessionBusy => "session_busy",
    DraftConflict => "draft_conflict", InteractionClosed => "interaction_closed",
    SubmissionSuperseded => "submission_superseded", SubmissionCancelled => "submission_cancelled",
    TurnNotRunning => "turn_not_running", InvalidParams => "invalid_params",
    PermissionDenied => "permission_denied", RemoteSignedOut => "remote_signed_out",
    RemoteForbidden => "remote_forbidden",
    ProviderCredentialUnavailable => "provider_credential_unavailable",
    ProviderSettingsBlocked => "provider_settings_blocked",
    RemoteOffline => "remote_offline", RemoteAuth => "remote_auth",
    BlobTooLarge => "blob_too_large", NotSupported => "not_supported",
    NoRememberedSession => "no_remembered_session",
    RememberedSessionUnavailable => "remembered_session_unavailable",
    NoSavedSessions => "no_saved_sessions",
    InternalError => "internal_error",
});
impl From<&str> for ErrorCode {
    fn from(value: &str) -> Self {
        match value {
            "daemon_version_mismatch" => Self::DaemonVersionMismatch,
            "daemon_busy" => Self::DaemonBusy,
            "session_not_found" => Self::SessionNotFound,
            "session_busy" => Self::SessionBusy,
            "draft_conflict" => Self::DraftConflict,
            "submission_superseded" => Self::SubmissionSuperseded,
            "submission_cancelled" => Self::SubmissionCancelled,
            "interaction_closed" => Self::InteractionClosed,
            "turn_not_running" => Self::TurnNotRunning,
            "invalid_params" => Self::InvalidParams,
            "permission_denied" => Self::PermissionDenied,
            "provider_credential_unavailable" => Self::ProviderCredentialUnavailable,
            "provider_settings_blocked" => Self::ProviderSettingsBlocked,
            "remote_signed_out" => Self::RemoteSignedOut,
            "remote_forbidden" => Self::RemoteForbidden,
            "remote_offline" => Self::RemoteOffline,
            "remote_auth" => Self::RemoteAuth,
            "blob_too_large" => Self::BlobTooLarge,
            "not_supported" => Self::NotSupported,
            "no_remembered_session" => Self::NoRememberedSession,
            "remembered_session_unavailable" => Self::RememberedSessionUnavailable,
            "no_saved_sessions" => Self::NoSavedSessions,
            "internal_error" => Self::InternalError,
            other => Self::Unknown(other.to_owned()),
        }
    }
}

string_enum!(ContextLimitMode { Off => "off" });
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum ContextLimit {
    Bytes(u64),
    Mode(ContextLimitMode),
}

nullable_data!(ConnectionLaunch {
    provider: String,
    model: String,
    effort: String,
    fast: bool,
    reply_style: String,
    language: String
});

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ConnectionConfigureParams {
    pub environment: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub log_file: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_limits: Option<BTreeMap<String, ContextLimit>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub additional_workspace_dirs: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub no_additional_dirs: Option<bool>,
    #[serde(
        default,
        deserialize_with = "deserialize_optional_nullable",
        skip_serializing_if = "Option::is_none"
    )]
    pub locale: Option<Option<Locale>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub launch: Option<ConnectionLaunch>,
}
data!(ConnectionConfigureResult {});
// EOF is a notification with no result, not an RPC request.
data!(ConnectionEofParams {});

// Initialize retains the standard ACP fields while typing the Reirin extension.
string_enum!(ClientKind { Tui => "tui", Desktop => "desktop", Acp => "acp" });
string_enum!(Locale { En => "en", Zh => "zh", Ja => "ja" });
data!(ClientInfo {
    name: String,
    version: String
});
data!(InitializeReirinParams { reirin_protocol: u32, client_kind: ClientKind, capabilities: Vec<String>, locale: Option<Locale> }
    { window_label: String });
data!(InitializeRequestMeta {} { reirin: InitializeReirinParams });
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct InitializeParams {
    #[serde(rename = "protocolVersion")]
    pub protocol_version: u32,
    #[serde(rename = "clientInfo")]
    pub client_info: ClientInfo,
    #[serde(rename = "_meta", default, skip_serializing_if = "Option::is_none")]
    pub meta: Option<InitializeRequestMeta>,
    #[serde(flatten)]
    pub acp: JsonObject,
}
data!(InitializeMachine {
    id: String,
    name: String
});
data!(Profile { language: String, animations: String } { theme_hint: String });
data!(InitializeReirinResult {
    reirin_protocol: u32, daemon_version: String, daemon_pid: u32,
    connection_id: u64, machine: InitializeMachine, profile: Profile
} { locale: Locale });
data!(InitializeResponseMeta {} { reirin: InitializeReirinResult });
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct InitializeResult {
    #[serde(
        rename = "protocolVersion",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub protocol_version: Option<u32>,
    #[serde(rename = "_meta", default, skip_serializing_if = "Option::is_none")]
    pub meta: Option<InitializeResponseMeta>,
    #[serde(flatten)]
    pub acp: JsonObject,
}

data!(Empty {});
data!(DaemonStatusParams {});
data!(RemoteStatus {
    online: bool,
    controllers: u32,
    connections: u32
} { unavailable: String });
string_enum!(UpdateState { Idle => "idle", Checking => "checking", Available => "available", Installing => "installing", Installed => "installed", Failed => "failed" });
string_enum!(UpdateChoice { Install => "install", Later => "later", Skip => "skip" });
data!(UpdateStatus { current_version: String, state: UpdateState } { available_version: String });
data!(UpdateRespondParams {
    choice: UpdateChoice
});
data!(DaemonStatusResult {
    version: String,
    pid: u32,
    started_at_ms: u64,
    connections: u32,
    sessions_open: u32,
    turns_running: u32,
    interactions_pending: u32,
    remote: RemoteStatus,
    autostart: bool,
    update: UpdateStatus
} { autostart_unavailable: String, shared_endpoint_unavailable: bool });
data!(DaemonStopParams {} { force: bool });
data!(DaemonSubscribeParams {});
data!(DaemonSubscribeResult { seq: u64 });
data!(DaemonAutostartParams {} { enabled: bool });
data!(DaemonAutostartResult {
    enabled: bool,
    unit_path: String
});
data!(SessionSummary {
    session_id: String, title: String, workspace_root: String,
    created_at_ms: u64, updated_at_ms: u64, running: bool, background_turns: u32,
    attention: u32, model: String, attached_clients: u32, history_len: u64
} { parent_session_id: String });

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct DaemonEvent {
    pub seq: u64,
    #[serde(flatten)]
    pub payload: DaemonEventPayload,
}
data!(SessionChanged {
    session: SessionSummary
});
data!(SessionRemoved { session_id: String });
data!(Attention {
    session_id: String,
    interaction_id: String,
    kind: String,
    title: String
});
data!(AttentionCleared {
    session_id: String,
    interaction_id: String
});
data!(RemoteChanged {
    machines: Vec<Machine>,
    signed_in: bool,
    remote_access: bool,
    access_state: RemoteAccessState
});
data!(ProfileChanged {
    language: String,
    animations: String,
    theme_hint: String,
    locale: String
});
data!(AuthChanged { signed_in: bool } { account: String });
data!(UpdateChanged {
    update: UpdateStatus
});
data!(DaemonStopping {} { reason: String });
tagged_payload!(DaemonEventPayload, "type", {
    SessionChanged(SessionChanged) => "session_changed", SessionRemoved(SessionRemoved) => "session_removed",
    Attention(Attention) => "attention", AttentionCleared(AttentionCleared) => "attention_cleared",
    RemoteChanged(RemoteChanged) => "remote_changed", ProfileChanged(ProfileChanged) => "profile_changed",
    AuthChanged(AuthChanged) => "auth_changed", UpdateChanged(UpdateChanged) => "update_changed",
    DaemonStopping(DaemonStopping) => "daemon_stopping",
});

data!(SessionListParams {} { workspace_root: String, query: String, limit: u32, cursor: String, actionable_for: String });
data!(SessionListResult { sessions: Vec<SessionSummary> } { next_cursor: String });
data!(SessionCreateParams { workspace_root: String }
    { environment: BTreeMap<String, String>, model: String, permission_mode: String });
data!(SessionCreateResult {
    session: SessionSummary
});
string_enum!(ResumeTarget { Remembered => "remembered", Last => "last" });
data!(SessionAttachParams {} {
    session_id: String, since_seq: u64, resume_target: ResumeTarget, workspace_root: String
});
data!(SessionAttachResult { session_id: String } {
    snapshot: SessionSnapshot, replay_from: u64, crew: CrewSnapshot,
    snapshot_seq: u64, snapshot_blob: BlobRef
});
data!(SessionChildSnapshotParams {
    session_id: String,
    child_session_id: String
});
data!(SessionChildSnapshotBlob {
    child_session_id: String,
    snapshot_seq: u64,
    snapshot_blob: BlobRef
});
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum SessionChildSnapshotResult {
    Inline(Box<SessionSnapshot>),
    Blob(SessionChildSnapshotBlob),
}
data!(SessionBackgroundSnapshotParams {
    session_id: String,
    turn_id: u64
} { subscribe: bool });
data!(BackgroundSnapshot {
    turn_id: u64,
    seq: u64,
    blocks: Vec<Block>
});
data!(SessionBackgroundSnapshotBlob {
    turn_id: u64,
    snapshot_seq: u64,
    snapshot_blob: BlobRef
});
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum SessionBackgroundSnapshotResult {
    Inline(Box<BackgroundSnapshot>),
    Blob(SessionBackgroundSnapshotBlob),
}
data!(SessionBackgroundUnsubscribeParams {
    session_id: String,
    turn_id: u64
});
data!(SessionBackgroundUnsubscribeResult {});
data!(SessionDetachParams { session_id: String } { resume_handoff: bool, close: bool });

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SessionDetachResult {
    /// Absent for ordinary detach; present-null for a pristine handoff; present
    /// with an id when the handoff remembers a saved session.
    #[serde(
        default,
        deserialize_with = "deserialize_optional_nullable",
        skip_serializing_if = "Option::is_none"
    )]
    pub resume_session_id: Option<Option<String>>,
}

fn deserialize_optional_nullable<'de, D, T>(deserializer: D) -> Result<Option<Option<T>>, D::Error>
where
    D: Deserializer<'de>,
    T: Deserialize<'de>,
{
    Option::<T>::deserialize(deserializer).map(Some)
}
data!(SessionRenameParams {
    session_id: String,
    title: String
});
data!(SessionRemoveParams { session_id: String });
data!(SessionForkParams { session_id: String } { entry_id: u64 });
data!(SessionForkResult {
    session: SessionSummary
});
data!(SessionTreeParams { session_id: String });
string_enum!(TreeAction { Select => "select", Label => "label", Unlabel => "unlabel", Restore => "restore", Recover => "recover" });
data!(SessionTreeActionParams { session_id: String, action: TreeAction } { entry_id: u64, text: String, backup_id: String });
// Additional accessible folders of a session (`_reirin/workspace/*`), as `/workspace` reports them.
data!(WorkspaceFoldersParams { session_id: String });
data!(WorkspaceFolderParams {
    session_id: String,
    path: String
});
data!(WorkspaceFolder {
    path: String,
    saved: bool,
    command_line: bool,
    available: bool,
    active: bool
});
data!(WorkspaceSnapshot {
    kind: String, action: String, changed: bool, primary_directory: String, saved_suppressed: bool,
    limit: u32, additional_directories: Vec<WorkspaceFolder>
} { path: String, saved_changed: bool, runtime_changed: bool, launch_flag_can_restore: bool });
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum SessionTreeActionResult {
    Interaction(Box<Interaction>),
    Empty(Empty),
}
data!(SessionTreeEntry {
    id: u64, parent_id: u64, kind: String, timestamp_ms: i64, text: String, selected: bool,
    label: Option<String>, checkpoint: Option<String>, before_checkpoint: Option<String>
});
string_enum!(SessionBackupState { Incomplete => "incomplete", Completed => "completed", Recovered => "recovered" });
data!(SessionBackup { journal_name: String, target_id: String, backup_id: String, state: SessionBackupState, recovered_by: Option<String> });
data!(SessionTree { revision: u64, selected: u64, entries: Vec<SessionTreeEntry>, backups: Vec<SessionBackup>, root_checkpoint: Option<String> });
data!(SessionSnapshot {
    session: SessionSummary, seq: u64, blocks: Vec<Block>, draft: Draft,
    interactions: Vec<Interaction>, status: Status, progress: Progress,
    activity: Vec<Activity>, children: Vec<Child>, background: Vec<BackgroundTurn>,
    usage: Usage, config: SessionConfig
} { crew: CrewSnapshot });
data!(SessionNotifications {
    turn_end: bool,
    attention_required: bool,
    max: bool
});
data!(SessionConfig {
    model: String, provider: String, fast_mode: bool, permission_mode: String, full_access_acknowledged: bool,
    notifications: SessionNotifications, workspaces: Vec<String>
} { effort: String, credential_ready: bool });

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SessionEvent {
    pub session_id: String,
    pub seq: u64,
    #[serde(flatten)]
    pub payload: SessionEventPayload,
}
data!(BlockAdded { block: Block } { after: String });
data!(BlockUpdated { block: Block });
string_enum!(BlockTextField { Text => "text", Thinking => "thinking", Output => "output" });
data!(BlockTextDelta {
    block_id: String,
    field: BlockTextField,
    delta: String
});
data!(BlockRemoved { block_id: String });
data!(BlocksReset { blocks: Vec<Block> });
data!(StatusEvent { status: Status });
data!(ProgressEvent { progress: Progress });
data!(ActivityEvent { activity: Vec<Activity> });
data!(ChildrenEvent { children: Vec<Child> });
data!(BackgroundEvent { background: Vec<BackgroundTurn> });
data!(CrewEvent { crew: CrewSnapshot });
data!(UsageEvent { usage: Usage });
data!(ConfigEvent {
    config: SessionConfig
});
data!(DraftEvent {
    draft: Draft,
    origin_connection_id: u64
});
data!(InteractionOpened {
    interaction: Interaction
});
string_enum!(InteractionResolution { Answered => "answered", Cancelled => "cancelled", Expired => "expired" });
data!(InteractionResolved { interaction_id: String, resolution: InteractionResolution } { by_connection_id: u64 });
data!(Suggestion { text: Option<String> });
string_enum!(NoticeLevel { Info => "info", Warning => "warning", Error => "error", Cancel => "cancel" });
// Absent `visibility` means `compact_and_full`; `full_only` appears only in full transcripts.
string_enum!(NoticeVisibility { CompactAndFull => "compact_and_full", FullOnly => "full_only" });
data!(Notice { level: NoticeLevel, text: String } { code: String, visibility: NoticeVisibility });
string_enum!(TurnRoot { Foreground => "foreground", Background => "background" });
data!(TurnStarted {
    turn_id: String,
    root: TurnRoot
});
string_enum!(TurnOutcome { Completed => "completed", Cancelled => "cancelled", Failed => "failed" });
data!(TurnFinished { turn_id: String, outcome: TurnOutcome } { usage: Usage });
data!(SessionClosed { reason: String });
// The authoritative state of a visual after a dispatch, tick, patch, or close.
// Omitted fields leave the block's current value in place.
data!(VisualStateChangedEvent { visual_id: String, state_rev: u64 } {
    scene: Value, scene_blob_id: String, state: Value, closed: bool, error: String
});
data!(WhiteboardEvent { whiteboard: Value });
tagged_payload!(SessionEventPayload, "type", {
    BlockAdded(BlockAdded) => "block_added", BlockUpdated(BlockUpdated) => "block_updated",
    BlockTextDelta(BlockTextDelta) => "block_text_delta", BlockRemoved(BlockRemoved) => "block_removed",
    BlocksReset(BlocksReset) => "blocks_reset", Status(StatusEvent) => "status",
    Progress(ProgressEvent) => "progress", Activity(ActivityEvent) => "activity",
    Children(ChildrenEvent) => "children", Background(BackgroundEvent) => "background",
    Crew(CrewEvent) => "crew",
    Usage(UsageEvent) => "usage", Config(ConfigEvent) => "config", Draft(DraftEvent) => "draft",
    InteractionOpened(InteractionOpened) => "interaction_opened", InteractionResolved(InteractionResolved) => "interaction_resolved",
    Suggestion(Suggestion) => "suggestion", Notice(Notice) => "notice", TurnStarted(TurnStarted) => "turn_started",
    TurnFinished(TurnFinished) => "turn_finished", SessionClosed(SessionClosed) => "session_closed",
    VisualStateChanged(VisualStateChangedEvent) => "visual_state_changed",
    Whiteboard(WhiteboardEvent) => "whiteboard",
});
string_enum!(StatusPhase {
    Idle => "idle", Planning => "planning", Thinking => "thinking", Answering => "answering",
    RunningTool => "running_tool", Compacting => "compacting", Waiting => "waiting",
    Cancelling => "cancelling",
});
data!(StatusSegments {} { context_used: u64, context_size: u64, workspace: String });
data!(RouteRecoveryStatus { kind: String } {
    failed_attempt: u64, succeeded_attempt: u64, attempt_limit: u64,
    cause: String, action: String, required_action: String, delay_seconds: u64,
    diagnostic: String, retry_after_ms: u64, published_at_ms: i64
});
// Background command services in fixed order; absent when none is running.
string_enum!(ServiceKind {
    Review => "review", Plan => "plan",
    Comic => "comic", Retro => "retro",
});
// `stage` is the kind's own stage name; a review `outcome` means settled, not running.
data!(ServiceProgress { kind: ServiceKind, elapsed_ms: u64 } {
    stage: String, scanned_files: u64, page: u64, total_pages: u64, waiting: bool, outcome: String
});
data!(Status { phase: StatusPhase, label: String }
    { target: String, step: u64, elapsed_ms: u64, elapsed_running: bool, provider: String, route_recovery: RouteRecoveryStatus, api_status: String, segments: StatusSegments, services: Vec<ServiceProgress> });
string_enum!(ProgressState { Done => "done", Active => "active", Pending => "pending", Failed => "failed", Blocked => "blocked" });
data!(ProgressNode { id: String, title: String, state: ProgressState } { parent: String, detail: String, kind: String, started_ms: i64, deps: Vec<String>, layer: u16, readiness: String, ended_ms: i64, points: u8 });
data!(Progress { nodes: Vec<ProgressNode> } { plan_status: String });
// `child_wait` is a running `subagent` wait call; its children are `subagent` items.
string_enum!(ActivityKind { Tool => "tool", ChildWait => "child_wait", Subagent => "subagent" });
data!(Activity { id: String, kind: ActivityKind, title: String, elapsed_ms: u64 }
    { target: String, tokens: u64, cost: f64, steps: u64, failed_steps: u64, last_sentence: String, phase: String });
data!(Child { child_id: String, session_id: String, state: String, title: String } { name: String, outcome: String });
string_enum!(BackgroundTurnState {
    Running => "running", Waiting => "waiting", Completed => "completed",
    Cancelled => "cancelled", Failed => "failed",
});
data!(BackgroundTurn {
    turn_id: String,
    title: String,
    state: BackgroundTurnState,
    started_at_ms: Option<u64>
});
data!(Usage {} {
    input_tokens: u64, input_exact: bool, output_tokens: u64, cache_read_tokens: u64, cache_write_tokens: u64,
    reasoning_tokens: u64, context_used: u64, context_size: u64, cost_usd: f64
});

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Block {
    pub block_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    pub created_at_ms: u64,
    #[serde(flatten)]
    pub payload: BlockPayload,
}
data!(BlobRef { blob_id: String, mime_type: String, size: u64 } { name: String, source_path: String });
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct UserImage {
    #[serde(flatten)]
    pub blob: BlobRef,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub image_id: Option<u64>,
}
string_enum!(QueueMode { Steer => "steer", FollowUp => "follow_up" });
data!(PromptCorrectionEdit {
    from: String,
    to: String
});
data!(PromptCorrection { original: String, edits: Vec<PromptCorrectionEdit> });
// A structured submission from an interactive visual, pinned to the state revision it saw.
// `values` carries a blocking visual's form inputs; secret ones never enter events.
data!(VisualAction { visual_id: String, state_rev: u64, action_id: String, label: String } { payload: Value, values: JsonObject });
data!(UserBlock { text: String, images: Vec<UserImage>, skills: Vec<String>, steering: bool, queued: Option<QueueMode> }
    { correction: PromptCorrection, skill_tokens: Vec<SkillToken>, visual_action: VisualAction });
data!(AssistantBlock { text: String, streaming: bool } { thinking: String, model: String, review_correction: Value });
string_enum!(ToolKind { Read => "read", Search => "search", Fetch => "fetch", Think => "think", Edit => "edit", Execute => "execute", Other => "other" });
string_enum!(ToolStatus { Pending => "pending", InProgress => "in_progress", Completed => "completed", Failed => "failed", Held => "held" });
string_enum!(ToolOutcomeKind { Completed => "completed", Denied => "denied", Cancelled => "cancelled", Failed => "failed", Deferred => "deferred" });
string_enum!(TerminalToolAction { Run => "run", Interact => "interact", Stop => "stop" });
string_enum!(ToolProcessKind { ExitCode => "exit_code", Signal => "signal", TimedOut => "timed_out", OutputCaptureFailed => "output_capture_failed" });
data!(ToolProcessPresentation { kind: ToolProcessKind } { code: i64 });
string_enum!(ToolActivityKind { Read => "read", List => "list", Write => "write", Edit => "edit", Open => "open", Visual => "visual", Command => "command", Subagent => "subagent", Ask => "ask", Desktop => "desktop" });
string_enum!(SubagentToolAction { Run => "run", Message => "message" });
string_enum!(SubagentToolOutcome { Running => "running", Completed => "completed", Background => "background", Failed => "failed", Cancelled => "cancelled", NotExecuted => "not_executed" });
data!(SubagentToolPresentation {
    name: String,
    action: SubagentToolAction,
    outcome: SubagentToolOutcome
});
data!(ToolPresentation { title: String } { summary: String, activity_kind: ToolActivityKind, terminal_action: TerminalToolAction, command: String, process: ToolProcessPresentation, subagent: SubagentToolPresentation });
data!(ToolPresentationGroupId {
    turn_id: u64,
    anchor_step_id: u64
});
data!(ToolBlock {
    tool_call_id: String, name: String, title: String, tool_kind: ToolKind,
    status: ToolStatus, args_summary: String, output_truncated: bool
} { outcome: ToolOutcomeKind, output: String, exit_code: i32, duration_ms: u64, collapsed_group: String, presentation_group_id: ToolPresentationGroupId, child_session_id: String, presentation: ToolPresentation });
data!(CommandOutputBlock { command: String, cwd: String, output: String, streaming: bool } { tool_call_id: String, exit_code: i32, elided_bytes: u64 });
string_enum!(DiffStatus { Added => "added", Modified => "modified", Deleted => "deleted", Renamed => "renamed" });
data!(DiffBlock { path: String, status: DiffStatus, patch: String, additions: u64, deletions: u64 } { old_path: String });
data!(SubagentBlock { child_id: String, session_id: String, title: String, state: String } { name: String, outcome: String });
string_enum!(EvidenceVerdict { Evidenced => "evidenced", Failed => "failed", NoEvidence => "no_evidence" });
data!(EvidenceDoneCondition { condition: String, proof_commands: Vec<String>, verdict: EvidenceVerdict });
data!(EvidenceExitCode { code: i32 });
tagged_payload!(EvidenceExit, "kind", {
    Code(EvidenceExitCode) => "code", Signal(Empty) => "signal", Timeout(Empty) => "timeout",
});
data!(EvidenceCommandRun {
    command: String,
    exit: EvidenceExit,
    after_last_edit: bool
});
string_enum!(EvidenceDecisionKind { Default => "default", ScopeCut => "scope_cut", Reading => "reading", Conflict => "conflict" });
data!(EvidenceDecision {
    kind: EvidenceDecisionKind,
    decision: String,
    reason: String
});
data!(EvidenceCard {
    done: Option<EvidenceDoneCondition>, commands: Vec<EvidenceCommandRun>,
    files_changed: Vec<String>, decisions: Vec<EvidenceDecision>
});
data!(TurnSummaryBlock { elapsed_ms: u64, usage: Usage } { evidence: EvidenceCard });
data!(ChecklistItem {
    text: String,
    state: String
});
data!(ChecklistBlock { items: Vec<ChecklistItem> });
data!(ContextBlock {
    text: String,
    compacted: bool
});
data!(WelcomeBlock { version: String, workspace_root: String, tips: Vec<String> });
// A settled question batch. Secret and password answers arrive as the host's
// localized provided marker, never the value.
data!(ResolvedQuestion { prompt: String } { answers: Vec<String>, other_text: String });
data!(QuestionResolutionBlock { questions: Vec<ResolvedQuestion>, cancelled: bool } { tool_call_id: String, name: String });
// One code-mode action card. `source` is the action's full response for the
// full transcript; inline views show only the title row.
data!(CodeActionBlock { tool_call_id: String, name: String, title: String, status: ToolStatus }
    { outcome: ToolOutcomeKind, presentation_group_id: ToolPresentationGroupId, source: String });
string_enum!(VisualPlacement { Inline => "inline", Inspector => "inspector", Fullscreen => "fullscreen" });
string_enum!(VisualMode { Passive => "passive", Interactive => "interactive", Blocking => "blocking" });
// A Scene IR visual. `scene` is inline below the encoded threshold, else
// `scene_blob_id` names an `application/json` blob holding the scene.
data!(VisualBlock {
    visual_id: String, title: String, summary: String, placement: VisualPlacement, mode: VisualMode,
    state_rev: u64, has_script: bool, closed: bool
} {
    scene: Value, scene_blob_id: String, state: Value, interaction_id: String, tick_ms: u64,
    streaming: bool, data_sources: Vec<String>
});
tagged_payload!(BlockPayload, "kind", {
    User(UserBlock) => "user", Assistant(AssistantBlock) => "assistant", Tool(Box<ToolBlock>) => "tool",
    CommandOutput(CommandOutputBlock) => "command_output", Diff(DiffBlock) => "diff", Notice(Notice) => "notice",
    Subagent(SubagentBlock) => "subagent", TurnSummary(TurnSummaryBlock) => "turn_summary",
    Checklist(ChecklistBlock) => "checklist", Context(ContextBlock) => "context",
    Welcome(WelcomeBlock) => "welcome",
    QuestionResolution(QuestionResolutionBlock) => "question_resolution",
    CodeAction(CodeActionBlock) => "code_action", Visual(Box<VisualBlock>) => "visual",
});
data!(SessionBlockDetailParams {
    session_id: String,
    block_id: String
});
data!(SessionBlockDetailResult {} {
    output: String, raw_input: String, raw_result: String,
    output_blob: BlobRef, raw_input_blob: BlobRef, raw_result_blob: BlobRef,
    raw_result_unavailable: bool
});

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Interaction {
    pub interaction_id: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    pub origin: InteractionOrigin,
    pub created_at_ms: u64,
    /// Facts to review before answering (for example a provider's Name, Protocol, Base URL),
    /// rendered as label/value rows. Credentials arrive masked; there is no prose summary.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub review_rows: Option<Vec<ReviewRow>>,
    #[serde(flatten)]
    pub scope: InteractionScope,
    #[serde(flatten)]
    pub payload: InteractionPayload,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "scope", rename_all = "snake_case")]
pub enum InteractionScope {
    Turn,
    App { purpose: InteractionPurpose },
}
string_enum!(InteractionPurpose {
    SignIn => "sign_in", UpdateOffer => "update_offer", ProviderCredential => "provider_credential",
    ProviderAddition => "provider_addition", McpTrust => "mcp_trust", McpConfirm => "mcp_confirm",
    McpResource => "mcp_resource", RetroScope => "retro_scope", RestoreConfirm => "restore_confirm",
    AdmissionSkip => "admission_skip", Plan => "plan", PermissionRule => "permission_rule",
    WorkspacePairing => "workspace_pairing"
});
data!(AppInteractionsChanged { session_id: String, interactions: Vec<Interaction> });
data!(AppInteractionNotice {
    session_id: String,
    r#type: String,
    text: String,
    level: NoticeLevel,
    code: String,
    visibility: NoticeVisibility
});
data!(ReviewRow {
    label: String,
    value: String
});
string_enum!(InteractionOriginKind { Root => "root", Background => "background", Child => "child" });
data!(InteractionOrigin { kind: InteractionOriginKind } { label: String });
data!(PermissionAction { tool: String, summary: String, detail: String, targets: Vec<String> });
string_enum!(PermissionScope { Once => "once", Always => "always", Deny => "deny", DenyAlways => "deny_always" });
data!(PermissionChoice {
    id: String,
    label: String,
    scope: PermissionScope
});
data!(PermissionInteraction { action: PermissionAction, risk_markers: Vec<String>, choices: Vec<PermissionChoice> }
    { presentation: PermissionPresentation });
/// Versioned host presentation of a permission request, independent of the
/// generic `action` and of decision routing. Only version 1 is typed; any other
/// version is retained verbatim so clients fall back to the generic action.
#[derive(Clone, Debug, PartialEq)]
pub enum PermissionPresentation {
    V1(Box<PermissionPresentationV1>),
    Unknown(Value),
}
impl PermissionPresentation {
    pub fn v1(&self) -> Option<&PermissionPresentationV1> {
        match self {
            Self::V1(presentation) => Some(presentation),
            Self::Unknown(_) => None,
        }
    }
}
impl Serialize for PermissionPresentation {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::V1(presentation) => presentation.serialize(serializer),
            Self::Unknown(raw) => raw.serialize(serializer),
        }
    }
}
// A version-1 object is decoded strictly; a malformed known shape is an error,
// never silently reclassified as a future version.
impl<'de> Deserialize<'de> for PermissionPresentation {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = Value::deserialize(deserializer)?;
        if raw.get("version").and_then(Value::as_u64) == Some(1) {
            serde_json::from_value(raw)
                .map(|presentation| Self::V1(Box::new(presentation)))
                .map_err(serde::de::Error::custom)
        } else {
            Ok(Self::Unknown(raw))
        }
    }
}
// `request_id` is a display ordinal (`Turn n / Request m`), stable across clients,
// replay and reattach; `interaction_id` remains the only response routing key.
data!(PermissionPresentationV1 { version: u32, label: String, amendment_allowed: bool, confirmation_only: bool } {} {
    request_id: u64, root_request: String, child_work: PermissionChildWork, explanation: String,
    tool_arguments_preview: String, command: String, file: PermissionFile, desktop: PermissionDesktop
});
// Immutable route of a child approval, independent of the selected root.
data!(PermissionChildWork {
    request_id: String,
    child_id: String,
    work_id: String
});
string_enum!(PermissionFileKind { Write => "write", Edit => "edit" });
string_enum!(PermissionFileIntent { Mutation => "mutation", EqualityDisclosure => "equality_disclosure" });
string_enum!(FileLineOp {
    Context => "context", Addition => "addition", Deletion => "deletion", Elision => "elision", Notice => "notice"
});
data!(FilePreviewLine { op: FileLineOp, text: String } {} { old_line: u32, new_line: u32 });
// The bounded approval preview; `lines` never exceeds the host's preview rows.
data!(FileChangePreview {
    path: String, path_basename_start: u64, path_source_truncated: bool,
    lines: Vec<FilePreviewLine>, additions: u64, deletions: u64, truncated: bool
});
string_enum!(PermissionFileScopeKind { WorkspaceFiles => "workspace_files", ExternalTree => "external_tree" });
// What Always grants: workspace files, or the external tree named by `tail`.
data!(PermissionFileScope { kind: PermissionFileScopeKind } {} { tail: String });
// `row_count` counts the complete immutable review. Root requests always carry
// it; a preview-only child request carries null and has no full review.
data!(PermissionFile {
    kind: PermissionFileKind, intent: PermissionFileIntent, preview: FileChangePreview, scope: PermissionFileScope
} {} { row_count: u64 });
string_enum!(DesktopAccess { Observe => "observe", Input => "input" });
// `grant_target` is the exact machine-qualified target Always installs.
data!(PermissionDesktop {
    access: DesktopAccess,
    grant_target: String
});
impl PermissionDesktop {
    /// The session-grant permission Always installs for this access.
    pub fn permission_name(&self) -> &str {
        match &self.access {
            DesktopAccess::Observe => "desktop(observe)",
            DesktopAccess::Input => "desktop(input)",
            DesktopAccess::Unknown(access) => access,
        }
    }
}
data!(InteractionFileReviewParams {
    session_id: String,
    interaction_id: String
});
// One row of the complete review; `elision_count` counts the unchanged lines an
// elision row stands for.
data!(FileReviewLine { op: FileLineOp, text: String, elision_count: u64 } {} { old_line: u32, new_line: u32 });
data!(InteractionFileReview { lines: Vec<FileReviewLine>, additions: u64, deletions: u64 });
data!(InteractionFileReviewBlob {
    review_blob: BlobRef
});
// Inline up to the encoded threshold, else an `application/json` blob whose
// body is the inline object.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum InteractionFileReviewResult {
    Inline(InteractionFileReview),
    Blob(InteractionFileReviewBlob),
}
data!(ChoiceOption { id: String, label: String } { description: String });
data!(Question { id: String, prompt: String, options: Vec<ChoiceOption>, multi: bool, allow_other: bool });
data!(QuestionInteraction { questions: Vec<Question> });
data!(SecretInteraction {
    prompt: String,
    field_label: String
});
// Only the client holding the exact action intent owns this menu's inline decision.
data!(ConfirmInteraction { prompt: String, confirm_label: String, danger: bool } {
    detail: String, typed_confirmation: String, menu: bool, menu_intent_id: String
});
string_enum!(FormFieldType { Text => "text", Password => "password", Select => "select", Bool => "bool", Number => "number" });
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct FormField {
    pub id: String,
    pub label: String,
    #[serde(rename = "type")]
    pub field_type: FormFieldType,
    pub required: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub options: Option<Vec<ChoiceOption>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default: Option<Value>,
    /// The host's validation message for this field on a retried form.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}
// `actions` names the form's buttons in host order. When present, the response carries the
// chosen `action` id; without them the form submits once with `submit_label`. `retry_of` is
// the opaque id of the settled form this one retries; the client carries its own edits over.
data!(FormInteraction { fields: Vec<FormField>, submit_label: String } { actions: Vec<FormAction>, retry_of: String });
string_enum!(FormActionRole { Submit => "submit", Back => "back", Other => "other" });
data!(FormAction {
    id: String,
    label: String,
    role: FormActionRole
});
data!(ChoiceInteraction { prompt: String, options: Vec<ChoiceOption>, multi: bool } { project_mcp_server: String });
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ElicitationInteraction {
    #[serde(flatten)]
    pub fields: JsonObject,
}
// A blocking visual: the turn waits until the visual submits a `VisualAction`,
// answered through `_reirin/interaction/respond` with that action as `value`.
data!(VisualInteraction { visual_id: String } { state_rev: u64, block_id: String, secret_fields: Vec<String> });
tagged_payload!(InteractionPayload, "kind", {
    Permission(PermissionInteraction) => "permission", Question(QuestionInteraction) => "question",
    Secret(SecretInteraction) => "secret", Confirm(ConfirmInteraction) => "confirm",
    Form(FormInteraction) => "form", Choice(ChoiceInteraction) => "choice",
    Elicitation(ElicitationInteraction) => "elicitation", Visual(VisualInteraction) => "visual",
});
data!(PermissionResponse { choice_id: String } { feedback: String });
data!(QuestionAnswer { id: String, selected: Vec<String> } { other: String });
data!(QuestionResponse { answers: Vec<QuestionAnswer> });
data!(SecretResponse { secret: String });
data!(ConfirmResponse { confirmed: bool } { typed: String });
data!(FormResponse { values: JsonObject } { action: String });
data!(ChoiceResponse { selected: Vec<String> });
// The response has no discriminator; the originating interaction selects its type.
data!(InteractionRespondParams {
    session_id: String,
    interaction_id: String,
    value: Value
});
data!(InteractionCancelParams {
    session_id: String,
    interaction_id: String
});

data!(AttachmentSpan {
    start: u32,
    end: u32
});
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct DraftAttachment {
    #[serde(flatten)]
    pub blob: BlobRef,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub span: Option<AttachmentSpan>,
}
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SkillToken {
    pub start: u32,
    pub end: u32,
    pub name: String,
    pub path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_source: Option<String>,
    #[serde(default)]
    pub owns_trailing_separator: bool,
}
data!(SkillPath {
    name: String,
    path: String
});
data!(Draft { revision: u64, text: String, attachments: Vec<DraftAttachment>, skills: Vec<String> } { skill_tokens: Vec<SkillToken>, skill_paths: Vec<SkillPath> });
data!(DraftUpdateParams { session_id: String, base_revision: u64, text: String, attachments: Vec<DraftAttachment>, skills: Vec<String> } { skill_tokens: Vec<SkillToken>, skill_paths: Vec<SkillPath> });
data!(DraftUpdateResult { revision: u64 });
string_enum!(SubmitMode { Prompt => "prompt", Background => "background", Steer => "steer", FollowUp => "follow_up" });
data!(TurnSubmitParams { session_id: String, draft_revision: u64, mode: SubmitMode } { visual_action: VisualAction });
data!(TurnSubmitResult {} { turn_id: String });
data!(VisualDispatchParams { session_id: String, visual_id: String, event: String } { payload: Value, base_rev: u64 });
data!(VisualDispatchResult { visual_id: String, state_rev: u64 } {
    scene: Value, scene_blob_id: String, state: Value, error: String
});
string_enum!(VisualSortDir { Asc => "asc", Desc => "desc" });
data!(VisualQueryParams { session_id: String, visual_id: String, source: String } {
    filter_field: String, filter_op: String, filter_value: String, search: String, sort_by: String,
    sort_dir: VisualSortDir, group_by: String, offset: u64, limit: u64
});
data!(VisualQueryResult { visual_id: String, source: String, total: u64, offset: u64, limit: u64, rows: Vec<Value> } {
    columns: Vec<String>, groups: Vec<Value>
});
string_enum!(VisualTheme { Light => "light", Dark => "dark" });
string_enum!(VisualRasterEncoding { Png => "png", Sixel => "sixel", Kitty => "kitty" });
data!(VisualRasterParams {
    session_id: String,
    visual_id: String,
    node_id: String,
    width_px: u32,
    height_px: u32,
    theme: VisualTheme,
    encoding: VisualRasterEncoding
});
data!(VisualRasterResult { visual_id: String, node_id: String, width_px: u32, height_px: u32, encoding: String } {
    data_base64: String, blob_id: String
});
data!(TurnCancelParams { session_id: String } { turn_id: String });
data!(RestoredInput { text: String, attachments: Vec<DraftAttachment>, skills: Vec<String> } { skill_tokens: Vec<SkillToken>, skill_paths: Vec<SkillPath> });
data!(TurnCancelResult { restored_draft: Option<Draft>, restored: Vec<RestoredInput> });
data!(TurnRetractParams { session_id: String });
data!(TurnRetractResult { restored_draft: Option<Draft>, restored: Vec<RestoredInput> });
data!(TurnBackgroundParams { session_id: String });
data!(TurnBackgroundResult { turn_id: String });
data!(TurnCancelBackgroundParams {
    session_id: String,
    turn_id: String
});
data!(ChildCancelParams {
    session_id: String,
    child_id: String
});
data!(CommandListParams {} { session_id: String });
data!(CommandDefinition { name: String, aliases: Vec<String>, args: String, description: String, category: String });
data!(CommandListResult { commands: Vec<CommandDefinition> });
data!(CommandExecuteParams { line: String } { session_id: String });
string_enum!(UsageScope { Session => "session", Hours24 => "hours_24", Days7 => "days_7", Days30 => "days_30" });
data!(UsageGetParams { scope: UsageScope } { session_id: String });
string_enum!(OpenTarget {
    ModelPicker => "model_picker", SessionPicker => "session_picker", Settings => "settings",
    Crew => "crew", Whiteboard => "whiteboard", Tree => "tree", Help => "help", ProviderAdd => "provider_add",
    Mcp => "mcp", Skills => "skills", Retro => "retro", Usage => "usage",
});
string_enum!(CommandNoticeLevel { Warning => "warning", Error => "error" });
data!(TextOutcome { text: String } { level: CommandNoticeLevel });
data!(SnapshotOutcome { snapshot_type: String, snapshot: Value } { text: String, follow_up_text: String });
data!(OpenOutcome { open: OpenTarget });
data!(InteractionOutcome {
    interaction_id: String
});
tagged_payload!(CommandOutcome, "kind", {
    Text(TextOutcome) => "text", Snapshot(SnapshotOutcome) => "snapshot", Open(OpenOutcome) => "open",
    Interaction(InteractionOutcome) => "interaction", None(Empty) => "none",
});
string_enum!(CompletionKind { File => "file", Command => "command", Skill => "skill", Model => "model" });
data!(CompleteParams { session_id: String, kind: CompletionKind, query: String } { limit: u32, refresh: bool });
data!(MatchSpan {
    byte_start: u16,
    byte_end: u16
});
data!(CompletionItem { label: String, insert: String } { detail: String, path: String, display_source: String, matched_spans: Vec<MatchSpan> });
data!(CompleteResult { items: Vec<CompletionItem> } { loading: bool, unavailable: bool, indexed: bool, generation: u64, source_count: u64 });
data!(SuggestParams { session_id: String });

string_enum!(McpCatalogSection { Servers => "servers", Tools => "tools", Resources => "resources", Prompts => "prompts" });
data!(McpCatalogParams { session_id: String, section: McpCatalogSection }
    { wait_ms: u64 } { server: String, since: String });
string_enum!(McpServerSource { Profile => "profile", Workspace => "workspace", Acp => "acp" });
string_enum!(McpServerScope { Profile => "profile", AcpSession => "acp_session", Workspace => "workspace" });
string_enum!(McpWorkspaceAdmission { Pending => "pending", Approved => "approved", Rejected => "rejected" });
string_enum!(McpTransport { Stdio => "stdio", Http => "http", Sse => "sse" });
string_enum!(McpConnectionState {
    Disconnected => "disconnected", Disabled => "disabled", Connecting => "connecting",
    Ready => "ready", Failed => "failed",
});
string_enum!(McpAuthenticationState {
    None => "none", Configured => "configured", Authenticated => "authenticated", Required => "required",
});
// A null count is unknown; zero means an observed empty capability.
data!(McpCapabilityCounts {} {} {
    tools: u64, resources: u64, resource_templates: u64, prompts: u64
});
data!(McpServer {
    name: String, source: McpServerSource, scope: McpServerScope, required: bool,
    transport: McpTransport, connection: McpConnectionState, reloading: bool,
    authentication: McpAuthenticationState, counts: McpCapabilityCounts
} {} {
    identity: String, workspace_admission: McpWorkspaceAdmission,
    protocol_version: String, failure: String
});
data!(McpServerCatalog { revision: String, servers: Vec<McpServer>, configuration_issues: Vec<String> });
data!(McpToolCatalog { tools: Vec<String> });
data!(McpResource {
    server_name: String, uri: String, name: String, is_template: bool
} {} { title: String, description: String, mime_type: String });
data!(McpResourceCatalog { resources: Vec<McpResource>, templates: Vec<McpResource> });
data!(McpPromptArgument { name: String, required: bool } {} { description: String });
data!(McpPrompt {
    server_name: String, name: String, arguments: Vec<McpPromptArgument>
} {} { title: String, description: String });
data!(McpPromptCatalog { prompts: Vec<McpPrompt> });
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum McpCatalogResult {
    Servers(McpServerCatalog),
    Tools(McpToolCatalog),
    Resources(McpResourceCatalog),
    Prompts(McpPromptCatalog),
}
string_enum!(McpPreviewSection { Tools => "tools", Resources => "resources", Prompts => "prompts" });
data!(McpArgument {
    name: String,
    value: String
});
data!(McpPreviewParams {
    session_id: String, section: McpPreviewSection, identity: String
} { template: bool, arguments: Vec<McpArgument> } { server: String });
// The host bounds insert to 64 KiB; display contains localized, terminal-safe text.
data!(McpPreviewResult {
    display: String,
    insert: String
});
string_enum!(McpCompleteSection { Resources => "resources", Prompts => "prompts" });
data!(McpCompleteParams {
    session_id: String, section: McpCompleteSection, server: String, identity: String,
    argument: McpArgument, context: Vec<McpArgument>
});
data!(McpCompleteResult { values: Vec<String> });
string_enum!(McpAction {
    Reload => "reload", Add => "add", Remove => "remove", Authenticate => "authenticate",
    Logout => "logout", TrustApprove => "trust_approve", TrustReject => "trust_reject",
    TrustApproveAll => "trust_approve_all", TrustReset => "trust_reset",
});
// Add's local spelling is a command transport, not the server catalog's stdio.
string_enum!(McpActionTransport { Local => "local", Http => "http" });
// An opaque client-generated 128-bit hex token, echoed unchanged on its confirmation.
data!(McpActionParams { session_id: String, action: McpAction } { intent_id: String } {
    server: String, transport: McpActionTransport, name: String, target: String, arguments: String,
    env: BTreeMap<String, String>
});
data!(McpActionResult {
    feedback: Option<String>, failed: bool, revision: String,
    servers: Vec<McpServer>, configuration_issues: Vec<String>
});
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind")]
pub enum McpActionResponse {
    #[serde(rename = "interaction")]
    Interaction(InteractionOutcome),
    #[serde(untagged)]
    Result(McpActionResult),
}
data!(McpConfirmParams {
    session_id: String,
    interaction_id: String,
    confirmed: bool
});
string_enum!(SkillSource {
    WorkspaceReirin => "workspace_reirin", WorkspaceShared => "workspace_shared",
    WorkspaceOpencode => "workspace_opencode", WorkspaceCodex => "workspace_codex",
    WorkspaceClaude => "workspace_claude", WorkspaceAgents => "workspace_agents",
    WorkspaceClaw => "workspace_claw", GlobalReirin => "global_reirin",
    GlobalOpencode => "global_opencode", GlobalCodex => "global_codex",
    GlobalClaude => "global_claude", GlobalAgents => "global_agents", GlobalClaw => "global_claw",
});
data!(SkillsListParams { session_id: String });
data!(SkillCatalogEntry {
    name: String,
    description: String,
    path: String,
    source: SkillSource
});
data!(SkillsListResult { skills: Vec<SkillCatalogEntry> });

data!(HistoryListParams { workspace_root: String } { limit: u32 });
data!(HistoryEntry {
    text: String,
    timestamp_ms: i64
});
data!(HistoryListResult { entries: Vec<HistoryEntry> });
data!(HistoryRecordParams { text: String } { session_id: String });
string_enum!(SettingsScope { Profile => "profile", Project => "project" });
data!(SettingsGetParams { scope: SettingsScope } { workspace_root: String });
data!(SettingsSetParams { scope: SettingsScope, id: String, value: Value } { workspace_root: String });
data!(SettingOption { value: String, label: String, description: Option<String> });
data!(SettingRow {
    id: String, category: String, category_label: String, label: String,
    description: String, value: String, display_value: String, enabled: bool,
    gated: bool, options: Vec<SettingOption>,
    unavailable: Option<String>, parent: Option<String>, effective: Option<String>
});
data!(SettingsSnapshot { scope: SettingsScope, workspace_root: String, rows: Vec<SettingRow> } { providers: Vec<String> });
data!(ModelsListParams {} { session_id: String, query: String });
data!(ModelEntry { id: String, source: String } { context_window: u64, max_output_tokens: u64, reasoning_efforts: Vec<String>, fast_supported: bool });
data!(ModelListSnapshot { kind: String, count: u64, shown_count: u64, more_count: u64, private_models_hidden: bool, ids: Vec<String> } { access_level: String, credential_source: String, models: Vec<ModelEntry>, loading: bool });
data!(CrewGetParams {
    workspace_root: String
} { session_id: String, cemetery_offset: u64, cemetery_limit: u64 });
data!(CrewCounters {
    tests_fixed: u64,
    stages_cleared: u64,
    files_committed: u64,
    turns_completed: u64,
    approvals_granted: u64
});
data!(CrewAchievement {
    id: String,
    unlocked_at_ms: i64
});
data!(CrewAward {
    kind: String,
    xp: u32,
    label: String,
    at_ms: i64
});
data!(CrewAchievementCatalogEntry {
    id: String,
    name_id: String,
    condition_id: String
});
string_enum!(CrewEmployeeKind {
    Main => "main", Planner => "planner",
    SubagentNamed => "subagent_named", SubagentRun => "subagent_run",
});
string_enum!(CrewState {
    Idle => "idle", Thinking => "thinking", Tool => "tool", Awaiting => "awaiting",
    Failed => "failed", Done => "done", Off => "off",
});
string_enum!(CrewFacilityId {
    Library => "library", Workshop => "workshop", TerminalLab => "terminal_lab",
    ApprovalDesk => "approval_desk", PlanningBoard => "planning_board", Bullpen => "bullpen",
});
string_enum!(CrewToolFamily {
    None => "none", Read => "read", Edit => "edit", Command => "command",
    Delegate => "delegate", Ask => "ask",
});
data!(CrewEmployee {
    id: String,
    name: String,
    kind: CrewEmployeeKind,
    state: CrewState,
    facility: CrewFacilityId,
    tool: CrewToolFamily,
    task: String,
    activity: String,
    latest: String,
    started_ms: i64,
    ended_ms: i64,
    steps: u32,
    failed_steps: u32,
    tokens: u64
});
data!(CrewFacility { id: CrewFacilityId, occupants: Vec<String>, working: bool });
string_enum!(CrewStageState {
    Cleared => "cleared", InProgress => "in_progress", Pending => "pending", Blocked => "blocked",
});
data!(CrewStage {
    id: String,
    label: String,
    state: CrewStageState
});
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct CrewMission {
    pub active: bool,
    pub goal: String,
    pub stages: Vec<CrewStage>,
    pub started_ms: i64,
    pub xp: u32,
    pub tool_calls: u32,
    pub failed_tools: u32,
    pub tests_fixed: u32,
    pub stages_cleared: u32,
    pub files_committed: u32,
    pub approvals: u32,
}
data!(CrewServices {
    turn_running: bool,
    planner: CrewState,
});
impl Default for CrewServices {
    fn default() -> Self {
        Self {
            turn_running: false,
            planner: CrewState::Off,
        }
    }
}
string_enum!(CrewMemorialOutcome {
    Completed => "completed", Failed => "failed", Cancelled => "cancelled", Interrupted => "interrupted",
});
data!(CrewMemorial {
    cause: String,
    bio: String,
    last_words: String
});
data!(CrewCemeteryRecord {
    id: String, parent_id: String, child_id: String, name: String, root_turn_id: u64,
    work_id: String, work_generation: u64, ended_at_ms: Option<i64>,
    outcome: CrewMemorialOutcome, memorial: Option<CrewMemorial>
});
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct CrewCemetery {
    pub available: bool,
    pub source_error: Option<String>,
    pub incomplete: bool,
    pub offset: u64,
    pub total: u64,
    pub next_offset: Option<u64>,
    pub revision: u64,
    pub records: Vec<CrewCemeteryRecord>,
}
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct CrewSnapshot {
    pub kind: String,
    pub workspace_root: String,
    pub level: u8,
    pub xp: u64,
    pub level_xp: u64,
    pub next_level_xp: Option<u64>,
    pub counters: CrewCounters,
    pub streak: u32,
    pub achievements: Vec<CrewAchievement>,
    pub recent_awards: Vec<CrewAward>,
    #[serde(default)]
    pub sampled_at_ms: i64,
    #[serde(default)]
    pub employees: Vec<CrewEmployee>,
    #[serde(default)]
    pub hidden_employees: u16,
    #[serde(default)]
    pub facilities: Vec<CrewFacility>,
    #[serde(default)]
    pub mission: CrewMission,
    #[serde(default)]
    pub services: CrewServices,
    #[serde(default)]
    pub awaiting_user: bool,
    #[serde(default)]
    pub cemetery: CrewCemetery,
    #[serde(default)]
    pub achievement_catalog: Vec<CrewAchievementCatalogEntry>,
}
data!(ClipboardImageParams {
    session_id: String,
    blob_id: String
});
data!(BlobPutParams { mime_type: String, size: u64, sha256: String } { name: String });
data!(BlobPutResult { blob_id: String });
data!(BlobChunkParams {
    blob_id: String,
    offset: u64,
    data_b64: String
});
data!(BlobGetParams {
    blob_id: String,
    offset: u64,
    length: u64
});
data!(BlobGetResult {
    data_b64: String,
    eof: bool
});

data!(Machine { machine_id: String, name: String, platform: String, online: bool, this_machine: bool } { last_seen_ms: u64 });
// Why this daemon is or is not reachable from the account's other devices.
string_enum!(RemoteAccessState {
    Enabled => "enabled", Disabled => "disabled", SignedOut => "signed_out", Forgotten => "forgotten"
});
data!(RemoteMachinesParams {});
data!(RemoteMachinesResult {
    machines: Vec<Machine>,
    signed_in: bool,
    remote_access: bool,
    access_state: RemoteAccessState
});
data!(RemoteForgetParams { machine_id: String });
data!(RemoteConnectParams { machine_id: String });
data!(RemoteConnectResult { machine: Machine });
string_enum!(RemoteFrameType { Open => "open", Data => "data", Close => "close" });
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RemoteFrame {
    pub ch: u32,
    #[serde(rename = "t")]
    pub frame_type: RemoteFrameType,
    #[serde(rename = "d", default, skip_serializing_if = "Option::is_none")]
    pub data: Option<String>,
}
data!(DaemonVersionMismatchData {
    code: ErrorCode,
    daemon_protocol: u32,
    idle: bool
});
data!(DraftConflictData {
    code: ErrorCode,
    draft: Draft
});
data!(ApplicationErrorData { code: ErrorCode } { notice_block_id: String });

string_enum!(PermissionDecision { Allow => "allow", Deny => "deny", Ask => "ask" });
string_enum!(PermissionRulesView { Effective => "effective", Local => "local", User => "user" });
data!(PermissionRule {
    permission: String,
    pattern: String,
    action: PermissionDecision
});
data!(PermissionGrant {
    tool_name: String,
    target_path: String,
    display_target: String
});
data!(SavedPermissionRule {
    id: u64,
    decision: PermissionDecision,
    display_identity: String,
    generation: u64
});
data!(PermissionsAcknowledgeFullAccessParams {});
data!(PermissionsAcknowledgeFullAccessResult { acknowledged: bool } { message: String });
data!(ProvidersListParams {} { session_id: String, workspace_root: String });
string_enum!(ProviderCredential { Ready => "ready", Missing => "missing", NotRequired => "not_required" });
data!(ProviderEntry { id: String, protocol: String, base_url: String, auth: String, credential: ProviderCredential } { default_model: String });
data!(ProvidersListResult { providers: Vec<ProviderEntry> });
data!(ProvidersAddParams { name: String, protocol: String, base_url: String, auth: String } {
    session_id: String, workspace_root: String, api_key: String
});
data!(ProviderFormErrors {} { name: String, protocol: String, base_url: String, auth: String, api_key: String });
data!(ProvidersAddResult { added: bool } { id: String, errors: ProviderFormErrors, message: String, default_model: String });
data!(ProvidersSetKeyParams { id: String, api_key: String } { session_id: String, workspace_root: String });
data!(ProvidersUseParams {
    session_id: String,
    id: String
});
/// Passwords and invites are request-only. Do not add a value-printing Debug implementation.
#[derive(Clone, PartialEq, Serialize, Deserialize)]
pub struct AuthLoginParams {
    pub account: String,
    pub password: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub device_label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub invite_code: Option<String>,
}
data!(AuthLoginResult {
    signed_in: bool,
    account: String
});
data!(AuthStatusParams {});
data!(AuthStatusResult { signed_in: bool } { account: String, gateway_url: String });
data!(AuthLogoutParams {});
string_enum!(ServiceRun { Review => "review", Retro => "retro" });
data!(ServicesRunParams {
    session_id: String,
    service: ServiceRun
});
data!(PermissionsSnapshot {
    kind: String, mode: String, full_access_acknowledged: bool, grant_count: u64, grant_scope: String,
    runtime_grants_available: bool, rules_scope: String,
    rules: Vec<PermissionRule>, grants: Vec<PermissionGrant>
} { saved_rules: Vec<SavedPermissionRule>, rules_view: PermissionRulesView, user_shadowed_by_local: bool });
string_enum!(UsagePeriod { Session => "session", Hours24 => "24h", Days7 => "7d", Days30 => "30d" });
string_enum!(UsageCoverageStatus { NotStarted => "not_started", Partial => "partial", Full => "full" });
string_enum!(UsageCompleteness { Complete => "complete", Pending => "pending", Incomplete => "incomplete", Legacy => "legacy" });
data!(UsageCoverage { status: UsageCoverageStatus, started_at_ms: Option<i64>, full_window: bool } { status_label: String });
data!(UsageTotals {
    total_tokens: u64, input_tokens: u64, output_tokens: u64,
    cache_read_tokens: u64, cache_write_tokens: u64,
    reasoning_tokens: Option<u64>, request_count: Option<u64>,
    spend: Option<f64>, spend_estimated: bool
});
data!(ModelUsage {
    model: String,
    totals: UsageTotals
});
data!(OriginUsage { origin: String, complete: bool, totals: UsageTotals }
    { invocation_count: u64, unbilled_count: u64, incomplete: bool });
data!(SessionActivity {
    api_duration_complete: bool,
    wall_duration_complete: bool,
    code_complete: bool,
    api_duration_ms: u64,
    wall_duration_ms: u64,
    lines_added: u64,
    lines_removed: u64
});
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct UsageSnapshot {
    pub kind: String,
    pub schema_version: u32,
    pub period: UsagePeriod,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scope_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub history_turns: Option<u64>,
    pub snapshot_time_ms: i64,
    pub window_start_ms: i64,
    pub coverage: UsageCoverage,
    pub completeness: UsageCompleteness,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub completeness_label: Option<String>,
    pub totals: Option<UsageTotals>,
    pub models: Vec<ModelUsage>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origins: Option<Vec<OriginUsage>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_activity: Option<SessionActivity>,
    #[serde(flatten)]
    pub extensions: JsonObject,
}

// Gateway REST timestamps are Unix seconds, unlike daemon event milliseconds.
// The opaque binary daemon-socket routing header is owned by the relay transport;
// it is not a JSON object and must not be encoded through serde.
data!(GatewayEnrollParams {
    public_key_b64: String,
    name: String,
    platform: String
});
data!(GatewayEnrollResult {
    daemon_id: String,
    device_token: String
});
data!(GatewayMachine {
    daemon_id: String, name: String, platform: String, public_key_b64: String,
    online: bool, last_seen: Option<i64>, created_at: i64
});
data!(GatewayMachinesResult { machines: Vec<GatewayMachine> });
data!(GatewayMachineRevokeResult { revoked: String });

#[cfg(test)]
mod model_list_tests {
    use super::ModelListSnapshot;
    use serde_json::json;

    #[test]
    fn model_list_fast_supported_preserves_known_booleans() {
        for supported in [true, false] {
            let raw = json!({
                "kind": "models",
                "count": 1,
                "shown_count": 1,
                "more_count": 0,
                "private_models_hidden": false,
                "ids": ["model"],
                "models": [{
                    "id": "model",
                    "source": "provider",
                    "context_window": 1000,
                    "max_output_tokens": 100,
                    "reasoning_efforts": ["high"],
                    "fast_supported": supported
                }]
            });
            let snapshot: ModelListSnapshot = serde_json::from_value(raw.clone()).unwrap();
            assert_eq!(
                snapshot.models.as_ref().unwrap()[0].fast_supported,
                Some(supported)
            );
            assert_eq!(serde_json::to_value(snapshot).unwrap(), raw);
        }
    }

    #[test]
    fn model_list_fast_supported_omits_unknown() {
        let raw = json!({
            "kind": "models",
            "count": 2,
            "shown_count": 2,
            "more_count": 0,
            "private_models_hidden": false,
            "ids": ["model", "custom"],
            "models": [{
                "id": "model",
                "source": "provider",
                "context_window": 1000,
                "max_output_tokens": 100,
                "reasoning_efforts": ["high"]
            }, {
                "id": "custom",
                "source": "provider"
            }]
        });
        let snapshot: ModelListSnapshot = serde_json::from_value(raw.clone()).unwrap();
        for model in snapshot.models.as_ref().unwrap() {
            assert_eq!(model.fast_supported, None);
        }
        let encoded = serde_json::to_value(snapshot).unwrap();
        for model in encoded["models"].as_array().unwrap() {
            assert!(model.get("fast_supported").is_none());
        }
        assert_eq!(encoded, raw);
    }
}

#[cfg(test)]
mod recovery_status_tests {
    use super::Status;
    use serde_json::json;

    #[test]
    fn status_recovery_preserves_optional_metadata_and_portable_countdown() {
        for recovery in [
            json!({"kind": "auto_retry"}),
            json!({
                "kind": "auto_retry", "failed_attempt": 2, "attempt_limit": 10,
                "cause": "response_interrupted", "action": "retrying_request",
                "required_action": "none", "diagnostic": "StreamInterrupted",
                "delay_seconds": 3, "retry_after_ms": 2500, "published_at_ms": 123
            }),
        ] {
            let raw = json!({"phase": "thinking", "label": "Thinking", "route_recovery": recovery});
            let status: Status = serde_json::from_value(raw.clone()).unwrap();
            assert_eq!(serde_json::to_value(status).unwrap(), raw);
        }
    }

    #[test]
    fn idle_status_preserves_sticky_api_failure_label() {
        let raw = json!({"phase": "idle", "label": "Idle", "api_status": "API access denied"});
        let status: Status = serde_json::from_value(raw.clone()).unwrap();
        assert_eq!(status.api_status.as_deref(), Some("API access denied"));
        assert_eq!(serde_json::to_value(status).unwrap(), raw);
    }

    #[test]
    fn usage_preserves_estimated_and_exact_input_counts() {
        for exact in [false, true] {
            let raw = json!({"input_tokens": 8, "input_exact": exact, "output_tokens": 20});
            let usage: super::Usage = serde_json::from_value(raw.clone()).unwrap();
            assert_eq!(usage.input_exact, Some(exact));
            assert_eq!(serde_json::to_value(usage).unwrap(), raw);
        }
    }
}
