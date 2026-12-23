use std::collections::{BTreeMap, BTreeSet, HashSet, VecDeque};
use std::io::{Read, Seek, SeekFrom};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::time::{Duration, Instant};

use base64::Engine;
use reirin_client::{
    ApplyOutcome, BackgroundStore, Client, ClientDelivery, ClientEvent, ClientOptions, ClientReply,
    DaemonStore, SessionStore,
};
use rune::{Key, KeyEvent, TextEdit, Tx, Waker};
use rune_kit::PaneState;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
const FULL_ACCESS_WARNING_DURATION: Duration = Duration::from_millis(4000);
static FULL_ACCESS_ACK_ATTEMPTED: AtomicBool = AtomicBool::new(false);
pub(crate) const MODEL_SETTING_ERROR: &str = "settings:error:profile:model";
pub(crate) const REIRIN_PATH_SETTING_ERROR: &str = "settings:error:local:reirin_path";
/// The `error_method` of a remote window's tunnel-close cause (`State::tunnel_closed`).
const TUNNEL: &str = "remote:tunnel";
/// Retain at most the active session plus one most-recently-used inactive session.
const MAX_RETAINED_SESSIONS: usize = 2;
/// Bounded decoded-image cache: dropping `rune::Image` handles frees RGBA mips & GPU textures.
const MAX_BLOB_IMAGE_COUNT: usize = 48;
const MAX_BLOB_IMAGE_BYTES: usize = 64 * 1024 * 1024;
/// Upper bound on any single `download_blob` transfer so malformed blobs cannot OOM the client.
const MAX_BLOB_DOWNLOAD_BYTES: usize = 32 * 1024 * 1024;
const MAX_HISTORY_ENTRIES: usize = 500;
const MAX_VISUAL_SCENES: usize = 64;
const MAX_VISUAL_QUERIES: usize = 64;
const MAX_VISUAL_TRANSFORMS: usize = 128;
const MAX_VISUAL_LOCAL: usize = 256;
const MAX_BLOB_FAILURES: usize = 128;
const MAX_CHECKED_BLOBS: usize = 256;

/// Deterministic 64-bit FNV-1a hash so `diff_patches` detects changes without duplicating patches.
fn patch_hash(patch: &str) -> u64 {
    const OFFSET_BASIS: u64 = 0xcbf29ce484222325;
    const PRIME: u64 = 0x100000001b3;
    let mut hash = OFFSET_BASIS;
    for byte in patch.as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(PRIME);
    }
    hash
}

fn key_matches_visual_id(key: &str, vid: &str) -> bool {
    key == vid
        || key
            .strip_prefix(vid)
            .is_some_and(|rest| rest.starts_with(':') || rest.starts_with('/'))
}

fn trim_btree_map<V>(map: &mut BTreeMap<String, V>, cap: usize) {
    while map.len() > cap {
        let Some(first) = map.keys().next().cloned() else {
            break;
        };
        map.remove(&first);
    }
}

#[derive(Default)]
struct FullAccessWarning {
    started: bool,
    elapsed: Duration,
    visible_since: Option<Instant>,
}

impl FullAccessWarning {
    fn remaining(&self, now: Instant) -> Duration {
        let current = self
            .visible_since
            .map_or(Duration::ZERO, |since| now.saturating_duration_since(since));
        FULL_ACCESS_WARNING_DURATION.saturating_sub(self.elapsed.saturating_add(current))
    }

    fn pause(&mut self, now: Instant) -> bool {
        let Some(since) = self.visible_since.take() else {
            return false;
        };
        self.elapsed = self
            .elapsed
            .saturating_add(now.saturating_duration_since(since))
            .min(FULL_ACCESS_WARNING_DURATION);
        true
    }
}

#[derive(Clone, Debug)]
pub enum Action {
    Submit(&'static str),
    DraftChanged,
    Request {
        method: String,
        params: Value,
    },
    Surface(String),
    Command(String),
    Attach(String),
    /// Shows a subagent's read-only conversation (`_reirin/session/child_snapshot`).
    OpenChild(String),
    /// Shows a background root's transcript and follows it (`background_snapshot`).
    OpenBackground(Value),
    Create,
    Respond {
        interaction_id: String,
        value: Value,
    },
    CancelInteraction(String),
    SetField {
        key: String,
        text: String,
    },
    NewWindow,
    ToggleBlock(String),
    Complete,
    PickCompletion(String),
    InsertFileMention(String),
    Refresh,
    Reconnect,
    Upload(Vec<PathBuf>),
    PasteImage(Vec<u8>),
    DragOut(Vec<PathBuf>),
    RebindShortcut,
    CopyText(String),
    CopyBlock {
        session_id: Option<String>,
        block_id: String,
    },
    CopyBlockFence {
        session_id: Option<String>,
        block_id: String,
        field: &'static str,
        start: usize,
    },
    BlockDetail(String),
    ToggleDiff(String),
    OpenBlob(String),
    RemoveAttachment(String),
    DropHover(bool),
    MoveCompletion(i32),
    AcceptSuggestion,
    PickAttachment,
    PasteContent(rune::ClipboardContent),
    SetLocalSetting {
        id: String,
        value: Value,
    },
    /// Fetch (or refetch after a failure) the complete review of a file approval.
    FileReview(String),
    /// Opens the gateway Sign-in sheet over the window (views/account.rs).
    SignIn,
    /// Docks a visual in the inspector's pinned slot and reveals the inspector.
    PinVisual(String),
    UnpinVisual,
    /// Shows a visual over the whole window; Escape closes it, never the turn.
    OpenFullscreenVisual(String),
    CloseFullscreenVisual,
    /// Full-screen image lightbox preview for visual `image` nodes.
    OpenImageLightbox {
        blob_id: String,
        alt: String,
        caption: Option<String>,
    },
    CloseImageLightbox,
    ImageLightboxZoom(f32),
    /// A visual's `dispatch` action: an event for its reducer (`_reirin/visual/dispatch`).
    /// `live` omits `base_rev` so continuous slider drags do not collide with in-flight ticks.
    VisualDispatch {
        visual_id: String,
        event: String,
        payload: Value,
        live: bool,
    },
    /// A page of a visual's bound data source (`_reirin/visual/query`); `params` holds the
    /// sort, search, filter and paging fields.
    VisualQuery {
        visual_id: String,
        source: String,
        params: Value,
    },
    /// A visual's `submit` action: it answers the blocking interaction `interaction_id`
    /// when there is one, else starts a turn carrying the `visual_action`.
    VisualSubmit {
        visual_id: String,
        state_rev: u64,
        action_id: String,
        label: String,
        payload: Value,
        interaction_id: Option<String>,
    },
    /// Client-local visual view state (`State::visual_local`); `null` removes the key.
    VisualLocalSet {
        key: String,
        value: Value,
    },
    /// A canvas camera: `visual_id` names the visual (full screen) or one of its canvases.
    VisualCanvasTransform {
        visual_id: String,
        pan: [f32; 2],
        zoom: f32,
    },
    /// Mutate the shared whiteboard (`_reirin/whiteboard/mutate`).
    WhiteboardMutate(Value),
    /// Invoke the active conversation model as Prototype Co-Drawer (`_reirin/whiteboard/codraw`).
    WhiteboardCodraw {
        instruction: String,
        pointer: Option<[f32; 2]>,
        bound_box_id: Option<String>,
        full_prototype: bool,
    },
    /// Compile whiteboard PNG + Spatial Engineering Brief and launch a coding turn.
    WhiteboardImplement {
        instruction: Option<String>,
    },
    /// Toggle live voice recording on the whiteboard.
    WhiteboardToggleMic,
}

/// The reply context of a visual's structured turn: `_reirin/turn/submit` on the wire, but
/// it never consumes or restores the composer's draft, so it settles apart from `Submission`s.
pub(crate) const VISUAL_SUBMIT: &str = "_reirin/turn/submit:visual";
/// The narrowest and widest visual camera zoom.
const VISUAL_ZOOM: (f32, f32) = (0.25, 4.0);

pub(crate) const FILE_REVIEW_METHOD: &str = "_reirin/interaction/file_review";

/// A submitted form's local edits, keyed by field id, awaiting a possible `retry_of` reopen.
struct RetainedForm {
    interaction_id: String,
    fields: Vec<(String, TextEdit)>,
    selected: Vec<(String, Vec<String>)>,
}

/// The complete review of one pending file approval, keyed by interaction id. The
/// affirmative choices stay unavailable until it is `Ready`.
#[derive(Clone, Debug)]
pub enum FileReviewState {
    Loading,
    Ready(reirin_protocol::InteractionFileReview),
    Failed(String),
}

enum Work {
    Request(String, Value),
    Explorer(crate::views::explorer::Request),
    /// Asks the local daemon, not the closed tunnel, for the account's machines.
    CheckTunnel,
    Submit {
        session: String,
        draft: Value,
        mode: String,
        /// A visual's structured action: submitted at the draft's current revision, which
        /// it leaves as it is, without a draft update first.
        visual_action: Option<Value>,
    },
    Upload {
        session: String,
        paths: Vec<PathBuf>,
    },
    PasteImage {
        session: String,
        bytes: Vec<u8>,
    },
    RejectServerRequest(Value),
    PasteClipboard {
        session: String,
    },
    OpenBlob(String),
    /// A visual's scene stored as an `application/json` blob.
    VisualScene(String),
    CheckBlob(String),
    CopyTrace(String),
    Detach(String),
    Reconnect,
}
// Wire payloads stay in their non-cloneable envelopes until the UI reducer runs.
// Only original request metadata and genuinely worker-consumed resource state
// travel outside those envelopes.
struct ReplyContext {
    method: String,
    session: Option<String>,
    query: Option<String>,
    kind: Option<String>,
    interaction: Option<String>,
    background_turn: Option<String>,
    model_setting: bool,
    explorer: Option<crate::views::explorer::Request>,
}

impl ReplyContext {
    fn new(method: impl Into<String>, session: Option<String>) -> Self {
        Self {
            method: method.into(),
            session,
            query: None,
            kind: None,
            interaction: None,
            background_turn: None,
            model_setting: false,
            explorer: None,
        }
    }

    /// The interaction whose review this reply carries, for `file_review` only.
    fn file_review(&self) -> Option<&str> {
        (self.method == FILE_REVIEW_METHOD)
            .then_some(self.interaction.as_deref())
            .flatten()
    }

    fn annotate(&self, value: &mut Value) {
        let Some(object) = value.as_object_mut() else {
            return;
        };
        for (key, value) in [
            ("__client_session_id", &self.session),
            ("__client_query", &self.query),
            ("__client_kind", &self.kind),
            ("__client_interaction_id", &self.interaction),
        ] {
            if let Some(value) = value {
                object.insert(key.into(), json!(value));
            }
        }
    }
}

enum WorkFailure {
    Rpc {
        method: &'static str,
        reply: ClientReply,
    },
    Local(String),
    /// The connection dropped before the answer: the offline banner reports it, and the
    /// outcome of a request with side effects is unknown.
    Disconnected(String),
    Stale,
}

enum TraceCopyFailure {
    Blob(WorkFailure),
    Clipboard(String),
}

impl From<String> for WorkFailure {
    fn from(error: String) -> Self {
        Self::Local(error)
    }
}

impl From<reirin_client::Error> for WorkFailure {
    fn from(error: reirin_client::Error) -> Self {
        match error {
            reirin_client::Error::Disconnected => Self::Disconnected(error.to_string()),
            error => Self::Local(error.to_string()),
        }
    }
}

struct UploadedAttachment {
    blob_id: String,
    mime_type: String,
    name: Option<String>,
    size: u64,
}

enum ReplyPayload {
    Rpc(ClientReply),
    Complete,
    Attachments(Vec<UploadedAttachment>),
    Failed(WorkFailure),
}

enum Incoming {
    Client(ClientDelivery),
    Reply(ReplyContext, ReplyPayload),
    Blob(String, Result<(rune::Image, usize), WorkFailure>),
    VisualScene(String, Result<Value, WorkFailure>),
    BlobChecked(String, Result<(), WorkFailure>),
    TraceCopy(String, Result<(), TraceCopyFailure>),
    /// The local daemon's account list after this remote window's tunnel closed.
    TunnelChecked(Result<Value, WorkFailure>),
}

pub struct State {
    pub daemon: DaemonStore,
    pub sessions: BTreeMap<String, SessionStore>,
    pub active: Option<String>,
    pub surface: String,
    pub view_data: Value,
    pub composer: TextEdit,
    pub search: TextEdit,
    pub fields: BTreeMap<String, TextEdit>,
    pub selected: BTreeMap<String, Vec<String>>,
    pub error: Option<String>,
    pub error_code: Option<String>,
    pub error_method: Option<String>,
    pub local_machine: Value,
    pub in_flight: BTreeSet<String>,
    pub connected: bool,
    pub daemon_stopped: bool,
    /// Why the daemon connection is down, shown in the reconnecting banner rather than as
    /// an error: the connection loop retries on its own and `Connected` clears it.
    pub offline_reason: Option<String>,
    /// The Cmd/Ctrl+K action palette while it is open (views/palette.rs).
    pub palette: Option<crate::views::palette::PaletteState>,
    pub locale: String,
    pub dark: Option<bool>,
    pub split_diff: bool,
    pub expanded: HashSet<String>,
    pub sidebar: PaneState,
    pub(crate) explorer: crate::views::explorer::Explorer,
    pub inspector: PaneState,
    /// Window breakpoint and open overlay drawer (views/shell.rs).
    pub shell: crate::views::ShellLayout,
    pub demo: bool,
    pub completions: Value,
    pub commands: Value,
    /// The daemon's remote account state: `{signed_in, remote_access, access_state}` from the
    /// last `_reirin/remote/machines` result or `remote_changed` event (views/remote.rs);
    /// the machines themselves live in `daemon.machines`.
    pub remote: Value,
    /// The active session's model catalog (`_reirin/models/list`), for the composer's model,
    /// effort and Fast controls and Settings.
    pub models: Value,
    /// Configured providers (`_reirin/providers/list`).
    pub providers: Value,
    /// The active session's `/permissions` snapshot, shown in place in Settings.
    pub permissions: Value,
    /// The last `_reirin/usage/get` report, shown by the usage surface and inspector tab.
    pub usage_report: Value,
    pub completion_index: usize,
    pub composer_drop_hover: bool,
    /// Whether the transcript shows its end, as Rune last reported; "Jump to latest" shows
    /// only when it doesn't.
    pub transcript_at_bottom: bool,
    pub blob_images: BTreeMap<String, rune::Image>,
    blob_image_lru: VecDeque<String>,
    blob_image_bytes: BTreeMap<String, usize>,
    pending_blobs: HashSet<String>,
    pub blob_failures: BTreeMap<String, String>,
    checked_blobs: HashSet<String>,
    session_lru: VecDeque<String>,
    pub file_reviews: BTreeMap<String, FileReviewState>,
    /// The last submitted form's own edit buffers (secure ones still masked), kept only until
    /// the host shows whether it reopened that form as a `retry_of` form.
    retained_form: Option<RetainedForm>,
    completion_query: Option<String>,
    completion_kind: Option<&'static str>,
    completion_refresh_due: Option<Instant>,
    pub history: Vec<String>,
    pub history_index: usize,
    pub settings: LocalSettings,
    pub uploads_in_flight: usize,
    pending_attachments: BTreeMap<String, Vec<Value>>,
    interaction_input_ids: HashSet<String>,
    pub window: Option<rune::WindowHandle>,
    pub wayland_drop: Option<reirin_platform::WaylandFileDrop>,
    pub tray: Option<std::sync::Arc<rune::Tray>>,
    pub status_item: Option<reirin_platform::StatusItem>,
    pub app_handle: Option<rune::AppHandle<State>>,
    pub shortcut: Option<rune::ShortcutId>,
    pub diffs: BTreeMap<String, rune_kit::diff::DiffState>,
    diff_patches: BTreeMap<String, u64>,
    tx: Option<Sender<Work>>,
    rx: Option<Receiver<Incoming>>,
    last_escape: Option<Instant>,
    draft_due: Option<Instant>,
    crew_refresh_due: Option<Instant>,
    crew_refresh_in_flight: bool,
    full_access_warning: FullAccessWarning,
    sound: crate::sound::SoundController,
    pending_submit: Option<&'static str>,
    live_started: Option<Instant>,
    /// The local countdown of the active status's `route_recovery` retry delay.
    pub recovery_countdown: Option<crate::recovery::Countdown>,
    /// When the active status's automatic retry was first seen, across its republications.
    retry_since: Option<Instant>,
    /// Whether that retry has lasted [`RETRY_QUIET`]; only then does the status line say
    /// `Reconnecting…` (views/transcript.rs).
    pub retry_visible: bool,
    /// The active session's daemon draft text this composer last reconciled with: the base of
    /// the three-way merge that keeps edits from this window and from another client.
    draft_base: String,
    /// This connection's id from `initialize`; `draft` events it originated echo this window.
    connection_id: Option<u64>,
    /// Texts this window sent as the active session's draft whose `draft` events have not
    /// come back yet, oldest first: such an event echoes this window, not another client.
    draft_sent: std::collections::VecDeque<String>,
    /// Submissions in flight, oldest first. Each cleared the composer at its keypress;
    /// anything typed since follows it once the host answers.
    submitting: std::collections::VecDeque<Submission>,
    /// The read-only child conversation the detail view shows (`child_snapshot`).
    pub detail_child: Option<Value>,
    /// The background root the detail view shows and is subscribed to.
    pub detail_background: Option<BackgroundDetail>,
    /// Sessions whose projection diverged from the host stream and that are being attached
    /// afresh; at most one such attach per session is in flight.
    reattaching: BTreeSet<String>,
    /// Restarts the daemon connection when the `reirin` path changes.
    waker: Option<Waker>,
    /// This remote window's tunnel closed and the local daemon was asked why; reset when
    /// the tunnel connects again, so each close asks once.
    tunnel_checked: bool,
    null: Value,
    /// The visual docked in the inspector's pinned slot (views/visual.rs).
    pub pinned_visual_id: Option<String>,
    /// The visual shown over the whole window.
    pub fullscreen_visual_id: Option<String>,
    /// Active image lightbox modal preview (opened by clicking a visual `image` node).
    pub image_lightbox: Option<ImageLightbox>,
    /// Last live-drag slider dispatch `(timestamp, value)` keyed by `visual_id:control_id`.
    pub visual_slider_dispatch: BTreeMap<String, (Instant, f64)>,
    /// Camera pan and zoom per visual (full screen) or per canvas, graph or chart view.
    pub visual_pan: BTreeMap<String, [f32; 2]>,
    pub visual_zoom: BTreeMap<String, f32>,
    /// Client-local visual view state: open tabs and disclosures, sort, level filters,
    /// selected rows and nodes, control values not yet acknowledged by a new revision.
    pub visual_local: BTreeMap<String, Value>,
    /// `_reirin/visual/query` pages, keyed `visual_id:source`.
    pub visual_queries: BTreeMap<String, Value>,
    /// Scenes downloaded from `scene_blob_id`, keyed by blob id.
    pub visual_scenes: BTreeMap<String, Value>,
    visual_scene_lru: VecDeque<String>,
    /// Shared interactive whiteboard view state (views/whiteboard.rs).
    pub whiteboard: crate::views::whiteboard::WhiteboardLocal,
}

/// Full-screen preview state for a clicked visual `image` node.
#[derive(Clone, Debug, PartialEq)]
pub struct ImageLightbox {
    pub blob_id: String,
    pub alt: String,
    pub caption: Option<String>,
    pub zoom: f32,
}

/// One submission frozen at its keypress.
#[derive(Clone)]
struct Submission {
    mode: &'static str,
    /// The draft as `draft/update` sends it: session, base revision, text and attachments.
    draft: Value,
    /// The shared draft text the frozen text was edited from, to merge it with another
    /// client's edit if that edit lands first.
    base: String,
}

/// How the host answered a submission.
#[derive(Clone, Copy)]
enum Settled {
    /// The host consumed the draft.
    Consumed,
    /// The host did not take it; the frozen text returns.
    Rejected,
    /// The host restored the frozen text into the shared draft (`submission_superseded`).
    Restored,
    /// Another client changed the draft first; the frozen text merges with theirs.
    Conflicted,
}

/// A background root's transcript and the subscription that keeps it live.
pub struct BackgroundDetail {
    pub turn_id: Value,
    pub store: BackgroundStore,
    /// Tagged events received while its snapshot is in flight, applied once it lands.
    buffered: Vec<Value>,
    loading: bool,
}

#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub struct LocalSettings {
    pub reirin_path: Option<PathBuf>,
    pub width: f32,
    pub height: f32,
    pub global_shortcut: String,
    pub notifications: bool,
    pub notify_attention: bool,
    pub notify_turn_finished: bool,
    pub dark: Option<bool>,
    pub sidebar_width: f32,
}
impl Default for LocalSettings {
    fn default() -> Self {
        Self {
            reirin_path: None,
            // Rune exposes no monitor work area before the window opens; this content size
            // plus a title bar and a panel still fits a 1440x900 screen.
            width: 1280.0,
            height: 800.0,
            global_shortcut: if cfg!(target_os = "macos") {
                "cmd+shift+space"
            } else {
                "ctrl+alt+space"
            }
            .into(),
            notifications: true,
            notify_attention: true,
            notify_turn_finished: true,
            dark: None,
            sidebar_width: 236.0,
        }
    }
}
impl LocalSettings {
    pub fn path() -> PathBuf {
        std::env::var_os("USERPROFILE")
            .or_else(|| std::env::var_os("HOME"))
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("."))
            .join(".reirin/desktop/settings.json")
    }
    pub fn load() -> Self {
        std::fs::read(Self::path())
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default()
    }
    pub fn save(&self) -> std::io::Result<()> {
        let path = Self::path();
        if let Some(parent) = path.parent() {
            crate::private_dir(parent)?;
        }
        let temp = path.with_extension(format!("{}.tmp", std::process::id()));
        std::fs::write(&temp, serde_json::to_vec_pretty(self)?)?;
        std::fs::rename(temp, path)
    }
}

impl Default for State {
    fn default() -> Self {
        let settings = LocalSettings::load();
        Self {
            daemon: DaemonStore::default(),
            sessions: BTreeMap::new(),
            active: None,
            surface: "transcript".into(),
            view_data: Value::Null,
            composer: TextEdit::new(""),
            search: TextEdit::new(""),
            fields: BTreeMap::new(),
            selected: BTreeMap::new(),
            palette: None,
            error: None,
            error_code: None,
            error_method: None,
            local_machine: Value::Null,
            in_flight: BTreeSet::new(),
            connected: false,
            daemon_stopped: false,
            offline_reason: None,
            locale: "en".into(),
            dark: settings.dark,
            split_diff: false,
            expanded: HashSet::new(),
            sidebar: PaneState::new(settings.sidebar_width).range(180.0, 400.0),
            explorer: crate::views::explorer::Explorer::default(),
            inspector: PaneState::new(300.0).range(240.0, 520.0).collapsed(),
            shell: crate::views::ShellLayout::new(settings.width),
            demo: false,
            completions: Value::Null,
            commands: Value::Null,
            remote: Value::Null,
            models: Value::Null,
            providers: Value::Null,
            permissions: Value::Null,
            usage_report: Value::Null,
            completion_index: 0,
            composer_drop_hover: false,
            transcript_at_bottom: true,
            blob_images: BTreeMap::new(),
            blob_image_lru: VecDeque::new(),
            blob_image_bytes: BTreeMap::new(),
            pending_blobs: HashSet::new(),
            blob_failures: BTreeMap::new(),
            checked_blobs: HashSet::new(),
            session_lru: VecDeque::new(),
            file_reviews: BTreeMap::new(),
            retained_form: None,
            completion_query: None,
            completion_kind: None,
            completion_refresh_due: None,
            history: Vec::new(),
            draft_sent: std::collections::VecDeque::new(),
            history_index: 0,
            settings,
            tx: None,
            rx: None,
            last_escape: None,
            draft_due: None,
            crew_refresh_due: None,
            crew_refresh_in_flight: false,
            full_access_warning: FullAccessWarning::default(),
            sound: crate::sound::SoundController::default(),
            null: Value::Null,
            window: None,
            wayland_drop: None,
            tray: None,
            status_item: None,
            pending_submit: None,
            app_handle: None,
            shortcut: None,
            diffs: BTreeMap::new(),
            diff_patches: BTreeMap::new(),
            live_started: None,
            recovery_countdown: None,
            retry_since: None,
            retry_visible: false,
            draft_base: String::new(),
            connection_id: None,
            submitting: std::collections::VecDeque::new(),
            detail_child: None,
            detail_background: None,
            reattaching: BTreeSet::new(),
            waker: None,
            tunnel_checked: false,
            uploads_in_flight: 0,
            pending_attachments: BTreeMap::new(),
            interaction_input_ids: HashSet::new(),
            pinned_visual_id: None,
            fullscreen_visual_id: None,
            image_lightbox: None,
            visual_slider_dispatch: BTreeMap::new(),
            visual_pan: BTreeMap::new(),
            visual_zoom: BTreeMap::new(),
            visual_local: BTreeMap::new(),
            visual_queries: BTreeMap::new(),
            visual_scenes: BTreeMap::new(),
            visual_scene_lru: VecDeque::new(),
            whiteboard: crate::views::whiteboard::WhiteboardLocal::default(),
        }
    }
}
impl State {
    pub fn snapshot(&self) -> &Value {
        self.active
            .as_ref()
            .and_then(|id| self.sessions.get(id))
            .and_then(|s| s.snapshot.as_ref())
            .unwrap_or(&self.null)
    }
    pub fn full_access_warning_visible(&self) -> bool {
        self.full_access_warning_visible_at(Instant::now())
    }

    pub fn full_access_needs_visible_frame(&self) -> bool {
        self.full_access_needs_visible_frame_at(Instant::now())
    }

    fn full_access_needs_visible_frame_at(&self, now: Instant) -> bool {
        self.full_access_warning.visible_since.is_none() && self.full_access_warning_visible_at(now)
    }

    fn full_access_warning_visible_at(&self, now: Instant) -> bool {
        let config = &self.snapshot()["config"];
        config["permission_mode"] == "full-access"
            && (self.full_access_warning.started || config["full_access_acknowledged"] == false)
            && !self.full_access_warning.remaining(now).is_zero()
    }

    /// Called only after a native frame actually presented this window's warning.
    pub fn full_access_frame_drawn(&mut self, rendered_warning: bool, tx: &mut Tx) -> bool {
        self.full_access_frame_drawn_at(
            rendered_warning,
            Instant::now(),
            tx,
            &FULL_ACCESS_ACK_ATTEMPTED,
        )
    }

    fn full_access_frame_drawn_at(
        &mut self,
        rendered_warning: bool,
        now: Instant,
        tx: &mut Tx,
        ack_attempted: &AtomicBool,
    ) -> bool {
        if !rendered_warning || !self.full_access_warning_visible_at(now) {
            return self.full_access_warning.pause(now);
        }
        let resumed = self.full_access_warning.visible_since.is_none();
        if resumed {
            self.full_access_warning.started = true;
            self.full_access_warning.visible_since = Some(now);
            // The attempt is process-wide and claimed before sending, including failed sends.
            if !ack_attempted.swap(true, Ordering::AcqRel) {
                self.request("_reirin/permissions/acknowledge_full_access", json!({}));
            }
        }
        tx.wake_after(self.full_access_warning.remaining(now));
        resumed
    }

    pub fn full_access_pause(&mut self) -> bool {
        self.full_access_pause_at(Instant::now())
    }

    fn full_access_pause_at(&mut self, now: Instant) -> bool {
        self.full_access_warning.pause(now)
    }

    fn poll_full_access_warning_at(&mut self, now: Instant, tx: &mut Tx) -> bool {
        if self.full_access_warning.visible_since.is_none() {
            return false;
        }
        if !self.full_access_warning_visible_at(now) {
            return self.full_access_warning.pause(now);
        }
        tx.wake_after(self.full_access_warning.remaining(now));
        false
    }
    pub fn tr<'a>(&self, key: &'a str) -> &'a str {
        crate::i18n::tr(&self.locale, key)
    }
    pub fn session_params(&self) -> Value {
        json!({"session_id":self.active})
    }
    /// Sends the composer as the active session's draft. While a submission is in flight its
    /// settlement sends whatever was typed meanwhile, at the revision the host left.
    pub fn flush_draft(&mut self) {
        self.draft_due = None;
        if self.snapshot().is_null() || !self.submitting.is_empty() {
            return;
        }
        self.request("_reirin/draft/update", self.draft());
    }

    fn poll_explorer(&mut self, tx: &mut Tx) -> bool {
        let session = self
            .active
            .as_deref()
            .filter(|id| !self.reattaching.contains(*id));
        let root = session.and_then(|id| {
            self.sessions.get(id)?.snapshot.as_ref()?["session"]["workspace_root"]
                .as_str()
                .filter(|root| !root.is_empty())
        });
        let visible = (self.connected || self.demo) && self.shell.sidebar_visible(&self.sidebar);
        let Some(request) = self
            .explorer
            .next(visible, session.zip(root), Instant::now(), tx)
        else {
            return false;
        };
        if self.demo {
            let result = crate::fixtures::explorer_completion(&request.params());
            self.explorer.apply(&request, result.as_ref());
            tx.wake_after(Duration::ZERO);
        } else if let Some(sender) = &self.tx {
            if let Err(error) = sender.send(Work::Explorer(request))
                && let Work::Explorer(request) = error.0
            {
                self.explorer.apply(&request, None);
            }
        } else {
            self.explorer.apply(&request, None);
        }
        true
    }
    fn request(&mut self, method: &str, params: Value) {
        if method == "_reirin/draft/update"
            && params["session_id"]
                .as_str()
                .is_some_and(|id| self.active.as_deref() == Some(id))
        {
            // Its `draft` event comes back as this window's own edit.
            self.draft_sent
                .push_back(params["text"].as_str().unwrap_or("").to_owned());
            if self.draft_sent.len() > 16 {
                self.draft_sent.pop_front();
            }
        }
        // Sending the failed method again is its retry: the old error gives way to the
        // new outcome.
        if self.error_method.as_deref() == Some(method) {
            self.error = None;
            self.error_code = None;
            self.error_method = None;
        }
        self.in_flight.insert(method.into());
        if self.demo {
            crate::fixtures::request(self, method, params);
            return;
        }
        if method == "_reirin/crew/get" {
            self.crew_refresh_due = Some(Instant::now() + Duration::from_secs(1));
        }
        if let Some(tx) = &self.tx {
            if let Err(e) = tx.send(Work::Request(method.into(), params)) {
                self.error = Some(e.to_string());
                self.in_flight.remove(method);
            } else if method == "_reirin/crew/get" {
                self.crew_refresh_in_flight = true;
            }
        } else {
            self.error = Some(self.tr("app.disconnected").into());
            self.in_flight.remove(method);
        }
    }
    /// Leaves the background detail view, releasing its live subscription.
    fn close_background_detail(&mut self) {
        if let Some(detail) = self.detail_background.take()
            && self.active.is_some()
            && !self.demo
        {
            self.request(
                "_reirin/session/background_unsubscribe",
                json!({"session_id":self.active,"turn_id":detail.turn_id}),
            );
        }
    }
    /// Applies a live event to the open background detail. A `background_updated` marker or
    /// a missing block refetches the snapshot; events during a fetch wait for it.
    fn background_event(&mut self, params: Value) {
        let Some(detail) = self.detail_background.as_mut() else {
            return;
        };
        if params["turn_id"] != detail.turn_id {
            return;
        }
        if detail.loading {
            detail.buffered.push(params);
            return;
        }
        if !matches!(
            detail.store.apply_event(params),
            Ok(ApplyOutcome::Applied | ApplyOutcome::Ignored)
        ) {
            self.reload_background_detail();
        }
    }
    fn reload_background_detail(&mut self) {
        let Some(detail) = self.detail_background.as_mut() else {
            return;
        };
        if detail.loading {
            return;
        }
        detail.loading = true;
        detail.buffered.clear();
        let turn_id = detail.turn_id.clone();
        self.request(
            "_reirin/session/background_snapshot",
            json!({"session_id":self.active,"turn_id":turn_id,"subscribe":true}),
        );
    }
    fn apply_background_snapshot(&mut self, snapshot: Value) {
        let Some(detail) = self.detail_background.as_mut() else {
            return;
        };
        if snapshot["turn_id"] != detail.turn_id {
            return;
        }
        detail.loading = false;
        if let Err(error) = detail.store.apply_snapshot(snapshot) {
            self.error = Some(error.to_string());
            return;
        }
        let buffered = std::mem::take(&mut detail.buffered);
        let stale = buffered.into_iter().any(|event| {
            !matches!(
                detail.store.apply_event(event),
                Ok(ApplyOutcome::Applied | ApplyOutcome::Ignored)
            )
        });
        if stale {
            self.reload_background_detail();
        }
    }
    fn send_submit(&mut self, submission: Submission) {
        let session = submission.draft["session_id"]
            .as_str()
            .unwrap_or("")
            .to_owned();
        self.submitting.push_back(submission.clone());
        let sent = match &self.tx {
            Some(sender) => sender
                .send(Work::Submit {
                    session,
                    draft: submission.draft,
                    mode: submission.mode.into(),
                    visual_action: None,
                })
                .map_err(|error| error.to_string()),
            None => Err(self.tr("app.disconnected").into()),
        };
        if let Err(error) = sent {
            self.settle_submission(Settled::Rejected);
            self.error = Some(error);
        }
    }
    /// Adopts the daemon's `remote` draft text. A composer unchanged since the draft it last
    /// reconciled with takes it as is; one with local edits keeps them, merged with the remote
    /// change as the shared drafts contract requires (STANDARD.md, Desktop Client and Daemon
    /// Protocol), and sends the result.
    fn reconcile_draft(&mut self, remote: &str) {
        if self.composer.text != remote {
            if self.composer.text == self.draft_base {
                self.composer.replace_text(remote);
            } else {
                let (merged, caret) = crate::draft::merge(
                    &self.draft_base,
                    &self.composer.text,
                    remote,
                    self.composer.focus,
                );
                self.composer.replace_text(merged);
                self.composer.set_caret(caret);
            }
        }
        remote.clone_into(&mut self.draft_base);
        if self.composer.text != remote {
            self.draft_due = Some(Instant::now());
        }
    }
    /// A `draft` event or reply for the active session. This window's own updates come back
    /// as its base; anything else is reconciled with local edits. While a submission is in
    /// flight, its settlement reconciles instead.
    fn observe_draft(&mut self, remote: &str, origin: Option<u64>) {
        if !self.submitting.is_empty() {
            return;
        }
        if origin.is_some()
            && origin == self.connection_id
            && let Some(at) = self.draft_sent.iter().position(|sent| sent == remote)
        {
            self.draft_sent.drain(..=at);
            remote.clone_into(&mut self.draft_base);
            return;
        }
        self.reconcile_draft(remote);
    }
    /// Replaces a session's projected draft with a newer one the host returned in an error.
    fn adopt_draft(&mut self, session: &str, draft: &Value) {
        if let Some(snapshot) = self
            .sessions
            .get_mut(session)
            .and_then(|store| store.snapshot.as_mut())
            && snapshot["draft"]["revision"].as_u64() <= draft["revision"].as_u64()
        {
            snapshot["draft"] = draft.clone();
        }
    }
    /// Settles the oldest submission. The composer keeps what was typed after its keypress;
    /// text the host did not take returns in front of that, separated as the host separates
    /// restored originals, and the result reconciles with the current shared draft.
    fn settle_submission(&mut self, settled: Settled) {
        let Some(submission) = self.submitting.pop_front() else {
            return;
        };
        if submission.draft["session_id"].as_str() != self.active.as_deref() {
            return;
        }
        let frozen = submission.draft["text"].as_str().unwrap_or("");
        let current = self.snapshot()["draft"]["text"]
            .as_str()
            .unwrap_or("")
            .to_owned();
        let restored = match settled {
            Settled::Consumed => String::new(),
            Settled::Rejected => frozen.to_owned(),
            // The host already put the original into the shared draft.
            Settled::Restored => current.clone(),
            // Another client changed the draft first; their edit and the frozen text merge.
            Settled::Conflicted => crate::draft::merge(&submission.base, frozen, &current, 0).0,
        };
        if !restored.is_empty() {
            let newer = std::mem::take(&mut self.composer.text);
            let caret = self.composer.focus.min(newer.len());
            if newer.is_empty() {
                self.composer.replace_text(restored.as_str());
            } else {
                self.composer.replace_text(format!("{restored}\n\n{newer}"));
                self.composer.set_caret(restored.len() + 2 + caret);
            }
        }
        self.draft_sent.clear();
        self.draft_base.clone_from(&current);
        if self.submitting.is_empty() {
            self.reconcile_draft(&current);
        }
    }
    /// Settles the oldest submission's draft conflict or supersession. Returns false for an
    /// error the ordinary failure path handles.
    fn submission_error(&mut self, error: &reirin_protocol::RpcError) -> bool {
        use reirin_protocol::ErrorCode;
        let Some(submission) = self.submitting.front().cloned() else {
            return false;
        };
        let data = error.data.clone().unwrap_or_default();
        let draft = &data["draft"];
        let session = submission.draft["session_id"]
            .as_str()
            .unwrap_or("")
            .to_owned();
        match error.application_code() {
            Some(ErrorCode::DraftConflict) if data["submitted"] == true => {
                // Another window already sent this exact revision.
                self.settle_submission(Settled::Consumed);
                self.error = Some(self.tr("composer.already_sent").into());
            }
            Some(ErrorCode::SubmissionSuperseded) if draft.is_object() => {
                self.adopt_draft(&session, draft);
                self.settle_submission(Settled::Restored);
                self.error = Some(error.to_string());
            }
            Some(ErrorCode::SubmissionSuperseded) => {
                // No restored draft: another window already consumed this revision.
                self.settle_submission(Settled::Consumed);
                self.error = Some(self.tr("composer.already_sent").into());
            }
            Some(ErrorCode::DraftConflict) if draft.is_object() => {
                self.adopt_draft(&session, draft);
                let remote = draft["text"].as_str().unwrap_or("");
                if remote.is_empty() || remote == submission.draft["text"] {
                    // Only the revision moved: an earlier submission consumed the draft. The
                    // same frozen draft goes again at the current revision, after the
                    // submissions already queued behind it.
                    self.submitting.pop_front();
                    let mut submission = submission;
                    submission.draft["base_revision"] = draft["revision"].clone();
                    self.send_submit(submission);
                } else {
                    self.settle_submission(Settled::Conflicted);
                    self.error = Some("draft_conflict".into());
                }
            }
            _ => return false,
        }
        true
    }
    pub fn attachments(&self) -> impl Iterator<Item = &Value> {
        let confirmed = self.snapshot()["draft"]["attachments"]
            .as_array()
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let pending = self
            .active
            .as_ref()
            .and_then(|id| self.pending_attachments.get(id))
            .into_iter()
            .flatten()
            .filter(move |attachment| {
                !confirmed
                    .iter()
                    .any(|existing| existing["blob_id"] == attachment["blob_id"])
            });
        confirmed.iter().chain(pending)
    }
    pub(crate) fn draft(&self) -> Value {
        self.draft_for(self.active.as_deref().unwrap_or(""))
    }
    fn draft_for(&self, session: &str) -> Value {
        let draft = self
            .sessions
            .get(session)
            .and_then(|store| store.snapshot.as_ref())
            .map(|snapshot| &snapshot["draft"])
            .unwrap_or(&self.null);
        let mut attachments = draft["attachments"].as_array().cloned().unwrap_or_default();
        for attachment in self.pending_attachments.get(session).into_iter().flatten() {
            if !attachments
                .iter()
                .any(|existing| existing["blob_id"] == attachment["blob_id"])
            {
                attachments.push(attachment.clone());
            }
        }
        json!({"session_id":session,"base_revision":draft["revision"].as_u64().unwrap_or(0),
            "text":if self.active.as_deref()==Some(session){self.composer.text.as_str()}else{draft["text"].as_str().unwrap_or("")},
            "attachments":attachments,"skills":draft["skills"].as_array().cloned().unwrap_or_default()})
    }
    fn completion_token(&self) -> Option<(usize, usize, &str, &str)> {
        let text = &self.composer.text;
        let cursor = self.composer.focus.min(text.len());
        if self.composer.anchor != self.composer.focus || !text.is_char_boundary(cursor) {
            return None;
        }
        let start = text[..cursor]
            .rfind(char::is_whitespace)
            .map_or(0, |at| at + text[at..].chars().next().unwrap().len_utf8());
        let end = text[cursor..]
            .find(char::is_whitespace)
            .map_or(text.len(), |at| cursor + at);
        let word = &text[start..cursor];
        let marker = if word.starts_with("!$") {
            "!$"
        } else if word.starts_with('@') {
            "@"
        } else if word.starts_with('$') {
            "$"
        } else if word.starts_with('/') {
            "/"
        } else {
            return None;
        };
        Some((start, end, marker, &word[marker.len()..]))
    }
    fn clear_completions(&mut self) {
        self.completions = Value::Null;
        self.completion_index = 0;
        self.completion_query = None;
        self.completion_kind = None;
        self.completion_refresh_due = None;
    }
    fn poll_completion_at(&mut self, now: Instant, tx: &mut Tx) -> bool {
        let Some(due) = self.completion_refresh_due else {
            return false;
        };
        if now < due {
            tx.wake_after(due.saturating_duration_since(now));
            return false;
        }
        self.completion_refresh_due = None;
        self.dispatch(Action::Complete, tx);
        true
    }
    fn open_blob(&mut self, id: String, image: bool) {
        if self.blob_images.contains_key(&id)
            || self.pending_blobs.contains(&id)
            || self.blob_failures.contains_key(&id)
            || self.checked_blobs.contains(&id)
        {
            return;
        }
        if let Some(sender) = &self.tx {
            let work = if image {
                Work::OpenBlob(id.clone())
            } else {
                Work::CheckBlob(id.clone())
            };
            match sender.send(work) {
                Ok(()) => {
                    self.pending_blobs.insert(id);
                }
                Err(error) => self.blob_failure(id, error.to_string()),
            }
        } else if !self.demo {
            self.blob_failure(id, self.tr("app.disconnected").into());
        }
    }
    /// Whether `id` decodes as a picture: an image attachment or an `image` node of a visual
    /// scene. A scene blob itself is JSON (`open_visual_scene`).
    fn blob_is_image(&self, id: &str) -> bool {
        let attached = self
            .attachments()
            .chain(
                self.snapshot()["blocks"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .flat_map(|block| block["images"].as_array().into_iter().flatten()),
            )
            .chain(self.view_data.get("snapshot"))
            .find(|blob| blob["blob_id"].as_str() == Some(id))
            .and_then(|blob| blob["mime_type"].as_str())
            .is_some_and(|mime| mime.starts_with("image/"));
        attached
            || crate::views::visual::blocks(self)
                .filter_map(|block| crate::views::visual::scene(self, block))
                .any(|scene| {
                    crate::views::visual::image_blobs(scene)
                        .iter()
                        .any(|b| b == id)
                })
    }

    fn image_estimated_bytes(image: &rune::Image, fallback_encoded: usize) -> usize {
        if let Some([w, h]) = image.size() {
            // RGBA base level plus ~1/3 for mip chain (~16/3 bytes per pixel).
            ((w as usize).saturating_mul(h as usize).saturating_mul(16) / 3).max(1)
        } else {
            fallback_encoded.max(1)
        }
    }

    fn touch_blob_image(&mut self, id: &str) {
        if self.blob_images.contains_key(id) {
            self.blob_image_lru.retain(|entry| entry != id);
            self.blob_image_lru.push_back(id.to_owned());
        }
    }

    fn insert_blob_image(&mut self, id: String, image: rune::Image, encoded_bytes: usize) {
        self.pending_blobs.remove(&id);
        let estimated = Self::image_estimated_bytes(&image, encoded_bytes);
        self.blob_images.insert(id.clone(), image);
        self.blob_image_bytes.insert(id.clone(), estimated);
        self.blob_image_lru.retain(|entry| entry != &id);
        self.blob_image_lru.push_back(id);
        self.enforce_blob_image_bounds();
    }

    fn remove_blob_image(&mut self, id: &str) {
        self.blob_images.remove(id);
        self.blob_image_bytes.remove(id);
        self.blob_image_lru.retain(|entry| entry != id);
    }

    fn refresh_blob_image_sizes(&mut self) {
        for (id, image) in &self.blob_images {
            let fallback = self.blob_image_bytes.get(id).copied().unwrap_or(1);
            let estimated = Self::image_estimated_bytes(image, fallback);
            self.blob_image_bytes.insert(id.clone(), estimated);
        }
        self.enforce_blob_image_bounds();
    }

    fn enforce_blob_image_bounds(&mut self) {
        self.blob_image_lru
            .retain(|id| self.blob_images.contains_key(id));
        self.blob_image_bytes
            .retain(|id, _| self.blob_images.contains_key(id));
        for id in self.blob_images.keys() {
            if !self.blob_image_lru.iter().any(|entry| entry == id) {
                self.blob_image_lru.push_front(id.clone());
            }
            self.blob_image_bytes.entry(id.clone()).or_insert(1);
        }
        let mut total_bytes = self
            .blob_image_bytes
            .values()
            .copied()
            .fold(0usize, usize::saturating_add);
        while self.blob_images.len() > MAX_BLOB_IMAGE_COUNT
            || (total_bytes > MAX_BLOB_IMAGE_BYTES && self.blob_images.len() > 1)
        {
            let Some(oldest) = self.blob_image_lru.pop_front() else {
                break;
            };
            self.blob_images.remove(&oldest);
            if let Some(removed_bytes) = self.blob_image_bytes.remove(&oldest) {
                total_bytes = total_bytes.saturating_sub(removed_bytes);
            }
        }
    }

    fn retained_visual_scene_blobs(&self) -> HashSet<String> {
        let mut ids = HashSet::new();
        for store in self.sessions.values() {
            let Some(blocks) = store
                .snapshot
                .as_ref()
                .and_then(|snapshot| snapshot["blocks"].as_array())
            else {
                continue;
            };
            for block in blocks {
                if block["kind"] == "visual"
                    && !block["scene"].is_object()
                    && let Some(blob_id) = block["scene_blob_id"].as_str()
                {
                    ids.insert(blob_id.to_owned());
                }
            }
        }
        ids
    }

    fn retained_visual_ids(&self) -> HashSet<String> {
        let mut ids = HashSet::new();
        for store in self.sessions.values() {
            let Some(blocks) = store
                .snapshot
                .as_ref()
                .and_then(|snapshot| snapshot["blocks"].as_array())
            else {
                continue;
            };
            for block in blocks {
                if block["kind"] == "visual"
                    && let Some(vid) = block["visual_id"].as_str()
                {
                    ids.insert(vid.to_owned());
                }
            }
        }
        ids
    }

    fn retained_blob_ids(&self) -> HashSet<String> {
        let mut ids = HashSet::new();
        for store in self.sessions.values() {
            let Some(snapshot) = store.snapshot.as_ref() else {
                continue;
            };
            for attachment in snapshot["draft"]["attachments"]
                .as_array()
                .into_iter()
                .flatten()
            {
                if let Some(id) = attachment["blob_id"].as_str() {
                    ids.insert(id.to_owned());
                }
            }
            for block in snapshot["blocks"].as_array().into_iter().flatten() {
                for image in block["images"].as_array().into_iter().flatten() {
                    if let Some(id) = image["blob_id"].as_str() {
                        ids.insert(id.to_owned());
                    }
                }
                if block["kind"] == "visual" {
                    if !block["scene"].is_object()
                        && let Some(scene_blob_id) = block["scene_blob_id"].as_str()
                    {
                        ids.insert(scene_blob_id.to_owned());
                    }
                    if let Some(scene) = crate::views::visual::scene(self, block) {
                        ids.extend(crate::views::visual::image_blobs(scene));
                    }
                }
            }
        }
        for attachments in self.pending_attachments.values() {
            for attachment in attachments {
                if let Some(id) = attachment["blob_id"].as_str() {
                    ids.insert(id.to_owned());
                }
            }
        }
        if let Some(id) = self.view_data["snapshot"]["blob_id"].as_str() {
            ids.insert(id.to_owned());
        }
        ids
    }

    fn insert_visual_scene(&mut self, id: String, scene: Value) {
        self.visual_scenes.insert(id.clone(), scene);
        self.visual_scene_lru.retain(|entry| entry != &id);
        self.visual_scene_lru.push_back(id);
        self.cap_visual_scenes();
    }

    fn cap_visual_scenes(&mut self) {
        self.visual_scene_lru
            .retain(|id| self.visual_scenes.contains_key(id));
        for id in self.visual_scenes.keys() {
            if !self.visual_scene_lru.iter().any(|entry| entry == id) {
                self.visual_scene_lru.push_front(id.clone());
            }
        }
        while self.visual_scenes.len() > MAX_VISUAL_SCENES {
            let Some(oldest) = self.visual_scene_lru.pop_front() else {
                break;
            };
            self.visual_scenes.remove(&oldest);
        }
    }

    fn prune_visual_scenes(&mut self) {
        if self.visual_scenes.is_empty() {
            return;
        }
        let wanted = self.retained_visual_scene_blobs();
        self.visual_scenes.retain(|id, _| wanted.contains(id));
        self.cap_visual_scenes();
    }

    fn prune_visual_maps(&mut self) {
        self.prune_visual_scenes();
        let retained_vids = self.retained_visual_ids();
        let keep = |key: &str| {
            retained_vids
                .iter()
                .any(|vid| key_matches_visual_id(key, vid))
        };
        self.visual_queries.retain(|k, _| keep(k));
        self.visual_pan.retain(|k, _| keep(k));
        self.visual_zoom.retain(|k, _| keep(k));
        self.visual_local.retain(|k, _| keep(k));
        self.visual_slider_dispatch.retain(|k, _| keep(k));
        if self
            .pinned_visual_id
            .as_deref()
            .is_some_and(|vid| !retained_vids.contains(vid))
        {
            self.pinned_visual_id = None;
        }
        if self
            .fullscreen_visual_id
            .as_deref()
            .is_some_and(|vid| !retained_vids.contains(vid))
        {
            self.fullscreen_visual_id = None;
        }
        trim_btree_map(&mut self.visual_queries, MAX_VISUAL_QUERIES);
        trim_btree_map(&mut self.visual_pan, MAX_VISUAL_TRANSFORMS);
        trim_btree_map(&mut self.visual_zoom, MAX_VISUAL_TRANSFORMS);
        trim_btree_map(&mut self.visual_local, MAX_VISUAL_LOCAL);
        trim_btree_map(&mut self.visual_slider_dispatch, MAX_VISUAL_LOCAL);
    }

    fn prune_unreferenced_blobs(&mut self) {
        let referenced = self.retained_blob_ids();
        self.blob_images.retain(|id, _| referenced.contains(id));
        self.blob_image_lru
            .retain(|id| self.blob_images.contains_key(id));
        self.blob_image_bytes
            .retain(|id, _| self.blob_images.contains_key(id));
        self.blob_failures.retain(|id, _| referenced.contains(id));
        self.checked_blobs.retain(|id| referenced.contains(id));
        if self
            .image_lightbox
            .as_ref()
            .is_some_and(|lb| !referenced.contains(&lb.blob_id))
        {
            self.image_lightbox = None;
        }
    }

    fn prune_expanded_for_store(&mut self, evicted: &SessionStore) {
        let Some(snapshot) = evicted.snapshot.as_ref() else {
            return;
        };
        let mut retained_blocks = HashSet::new();
        let mut retained_nodes = HashSet::new();
        let mut retained_children = HashSet::new();
        for store in self.sessions.values() {
            let Some(snap) = store.snapshot.as_ref() else {
                continue;
            };
            for block in snap["blocks"].as_array().into_iter().flatten() {
                if let Some(id) = block["block_id"].as_str() {
                    retained_blocks.insert(id);
                }
            }
            for node in snap["progress"]["nodes"].as_array().into_iter().flatten() {
                if let Some(id) = node["id"].as_str() {
                    retained_nodes.insert(id);
                }
            }
            for child in snap["children"].as_array().into_iter().flatten() {
                for field in ["child_id", "session_id"] {
                    if let Some(id) = child[field].as_str() {
                        retained_children.insert(id);
                    }
                }
            }
        }
        for block in snapshot["blocks"].as_array().into_iter().flatten() {
            if let Some(id) = block["block_id"].as_str()
                && !retained_blocks.contains(id)
            {
                self.expanded.remove(id);
                for prefix in [
                    "work/",
                    "thinking/",
                    "tool-fold/",
                    "code-source/",
                    "summary/",
                    "unknown-raw/",
                    "prompt-correction/",
                ] {
                    self.expanded.remove(&format!("{prefix}{id}"));
                }
            }
        }
        for node in snapshot["progress"]["nodes"]
            .as_array()
            .into_iter()
            .flatten()
        {
            if let Some(id) = node["id"].as_str()
                && !retained_nodes.contains(id)
            {
                self.expanded.remove(&format!("progress-fold:{id}"));
            }
        }
        for child in snapshot["children"].as_array().into_iter().flatten() {
            for field in ["child_id", "session_id"] {
                if let Some(id) = child[field].as_str()
                    && !retained_children.contains(id)
                {
                    self.expanded.remove(&format!("cancel-child:{id}"));
                }
            }
        }
    }

    pub(crate) fn retire_session_resources(&mut self, id: &str, evicted: Option<&SessionStore>) {
        self.session_lru.retain(|entry| entry != id);
        self.reattaching.remove(id);
        self.explorer.retire(id);
        if let Some(store) = evicted {
            self.prune_expanded_for_store(store);
        }
        self.prune_visual_maps();
        self.prune_unreferenced_blobs();
    }

    fn touch_session(&mut self, id: &str) {
        self.session_lru.retain(|entry| entry != id);
        self.session_lru.push_back(id.to_owned());
    }

    fn session_is_protected(&self, id: &str) -> bool {
        if self.active.as_deref() == Some(id) {
            return true;
        }
        if self
            .pending_attachments
            .get(id)
            .is_some_and(|items| !items.is_empty())
        {
            return true;
        }
        if self
            .submitting
            .iter()
            .any(|sub| sub.draft["session_id"].as_str() == Some(id))
        {
            return true;
        }
        self.sessions
            .get(id)
            .and_then(|store| store.snapshot.as_ref())
            .and_then(|snapshot| snapshot["interactions"].as_array())
            .is_some_and(|interactions| !interactions.is_empty())
    }

    fn evict_inactive_sessions(&mut self) {
        self.session_lru.retain(|id| self.sessions.contains_key(id));
        for id in self.sessions.keys() {
            if !self.session_lru.iter().any(|entry| entry == id) {
                self.session_lru.push_front(id.clone());
            }
        }
        if let Some(active) = self.active.clone()
            && self.sessions.contains_key(&active)
        {
            self.touch_session(&active);
        }
        let max_stores = if self
            .active
            .as_ref()
            .is_some_and(|id| !self.sessions.contains_key(id))
        {
            MAX_RETAINED_SESSIONS.saturating_sub(1)
        } else {
            MAX_RETAINED_SESSIONS
        };
        while self.sessions.len() > max_stores {
            let Some(index) = self
                .session_lru
                .iter()
                .position(|id| !self.session_is_protected(id))
            else {
                break;
            };
            let Some(evicted_id) = self.session_lru.remove(index) else {
                break;
            };
            let evicted = self.sessions.remove(&evicted_id);
            if !self.demo
                && let Some(sender) = &self.tx
            {
                let _ = sender.send(Work::Detach(evicted_id.clone()));
            }
            self.retire_session_resources(&evicted_id, evicted.as_ref());
        }
    }

    fn find_copy_block(&self, session_id: Option<&str>, block_id: &str) -> Option<&Value> {
        fn lookup<'a>(blocks: &'a [Value], block_id: &str) -> Option<&'a Value> {
            blocks
                .iter()
                .find(|block| block["block_id"].as_str() == Some(block_id))
        }
        if self.surface == "detail" {
            if let Some(found) = self
                .detail_child
                .as_ref()
                .and_then(|child| child["blocks"].as_array())
                .and_then(|blocks| lookup(blocks, block_id))
            {
                return Some(found);
            }
            if let Some(found) = self
                .detail_background
                .as_ref()
                .and_then(|detail| lookup(detail.store.blocks(), block_id))
            {
                return Some(found);
            }
        }
        if let Some(found) = session_id
            .and_then(|id| self.sessions.get(id))
            .and_then(|store| store.snapshot.as_ref())
            .and_then(|snapshot| snapshot["blocks"].as_array())
            .and_then(|blocks| lookup(blocks, block_id))
        {
            return Some(found);
        }
        self.snapshot()["blocks"]
            .as_array()
            .and_then(|blocks| lookup(blocks, block_id))
    }

    fn record_blob_failure(&mut self, id: String, detail: String) {
        self.pending_blobs.remove(&id);
        self.remove_blob_image(&id);
        self.checked_blobs.remove(&id);
        self.blob_failures.insert(id, detail);
        trim_btree_map(&mut self.blob_failures, MAX_BLOB_FAILURES);
    }

    fn blob_failure(&mut self, id: String, detail: String) {
        self.error = Some(crate::i18n::trf(
            &self.locale,
            "app.invalid_blob",
            &[("detail", &detail)],
        ));
        self.record_blob_failure(id, detail);
    }

    // Production invokes this only inside the failed ClientReply's apply closure.
    fn apply_blob_rpc_failure(
        &mut self,
        id: String,
        method: &str,
        error: reirin_protocol::RpcError,
    ) {
        self.rpc_error(&error, None);
        self.error_method = Some(method.into());
        self.blob_failure(id, error.to_string());
    }
    fn incoming_blob_failure(&mut self, id: String, failure: WorkFailure) {
        self.pending_blobs.remove(&id);
        match failure {
            WorkFailure::Rpc { method, reply } => {
                reply.apply(|result| {
                    let error = result.expect_err("the worker retained a blob/get RPC error");
                    self.apply_blob_rpc_failure(id, method, error);
                });
            }
            WorkFailure::Local(error) => {
                self.error_code = None;
                self.error_method = Some("_reirin/blob/get".into());
                self.blob_failure(id, error);
            }
            // The fetch died with the connection; the offline banner already says so.
            WorkFailure::Disconnected(error) => self.record_blob_failure(id, error),
            WorkFailure::Stale => (),
        }
    }
    /// Keep a submitted form's own buffers (secure edits stay secure) for a possible retry.
    /// Any earlier retained form is dropped, zeroizing its secrets.
    fn retain_form_edits(&mut self, id: &str) {
        self.retained_form = None;
        let is_form = self.snapshot()["interactions"]
            .as_array()
            .into_iter()
            .flatten()
            .any(|interaction| {
                interaction["interaction_id"] == id && interaction["kind"] == "form"
            });
        if !is_form {
            return;
        }
        let prefix = format!("{id}:");
        let owned = |key: &&String| key.starts_with(&prefix);
        let field_keys: Vec<String> = self.fields.keys().filter(owned).cloned().collect();
        let pick_keys: Vec<String> = self.selected.keys().filter(owned).cloned().collect();
        let fields = field_keys
            .into_iter()
            .filter_map(|key| {
                let edit = self.fields.remove(&key)?;
                Some((key[prefix.len()..].to_owned(), edit))
            })
            .collect();
        let selected = pick_keys
            .into_iter()
            .filter_map(|key| {
                let picks = self.selected.remove(&key)?;
                Some((key[prefix.len()..].to_owned(), picks))
            })
            .collect();
        self.retained_form = Some(RetainedForm {
            interaction_id: id.to_owned(),
            fields,
            selected,
        });
    }
    /// Drops and zeroizes input buffers and picks belonging to one interaction.
    fn clear_interaction_inputs(&mut self, id: &str) {
        let prefix = format!("{id}:");
        // Dropping TextEdit zeroizes secret buffers, including answers resolved in another window.
        self.fields.retain(|key, _| !key.starts_with(&prefix));
        self.selected.retain(|key, _| !key.starts_with(&prefix));
    }
    /// Hand retained edits to the form that retries them. The host resolves the answered form
    /// and opens its retry as separate events, so retention spans that gap and ends at the next
    /// opening: a `retry_of` form adopts the edits, any other opening drops them.
    fn adopt_retained_form(&mut self, interactions: &[Value], opened: bool) {
        let Some(retained) = self.retained_form.take() else {
            return;
        };
        let retry = interactions.iter().find(|interaction| {
            interaction["kind"] == "form" && interaction["retry_of"] == retained.interaction_id
        });
        if let Some(new_id) = retry.and_then(|interaction| interaction["interaction_id"].as_str()) {
            for (field, edit) in retained.fields {
                self.fields.insert(format!("{new_id}:{field}"), edit);
            }
            for (field, picks) in retained.selected {
                self.selected.insert(format!("{new_id}:{field}"), picks);
            }
        } else if !opened {
            self.retained_form = Some(retained);
        }
    }
    /// Mark the review loading and request it from the interaction's session.
    fn request_file_review(&mut self, id: String) {
        self.file_reviews
            .insert(id.clone(), FileReviewState::Loading);
        self.request(
            FILE_REVIEW_METHOD,
            json!({"session_id":self.active,"interaction_id":id}),
        );
    }
    /// A review for an interaction that has since closed or been refetched is dropped.
    pub(crate) fn apply_file_review(&mut self, mut value: Value) {
        let Some(id) = value
            .as_object_mut()
            .and_then(|object| object.remove("__client_interaction_id"))
            .and_then(|id| id.as_str().map(str::to_owned))
        else {
            return;
        };
        if !matches!(self.file_reviews.get(&id), Some(FileReviewState::Loading)) {
            return;
        }
        if let Some(object) = value.as_object_mut() {
            object.retain(|key, _| !key.starts_with("__client_"));
        }
        // The client materializes `review_blob`; an unmaterialized blob here is a defect.
        let state = match serde_json::from_value(value) {
            Ok(reirin_protocol::InteractionFileReviewResult::Inline(review)) => {
                FileReviewState::Ready(review)
            }
            Ok(reirin_protocol::InteractionFileReviewResult::Blob(_)) => {
                FileReviewState::Failed("file_review: unmaterialized review_blob".into())
            }
            Err(error) => FileReviewState::Failed(format!("file_review: {error}")),
        };
        self.file_reviews.insert(id, state);
    }
    pub(crate) fn fail_file_review(&mut self, id: &str, detail: &str) {
        if self.file_reviews.contains_key(id) {
            self.file_reviews
                .insert(id.to_owned(), FileReviewState::Failed(detail.to_owned()));
        }
    }

    pub fn dispatch(&mut self, action: Action, tx: &mut Tx) {
        // An error stays until it is dismissed, retried, or its own action succeeds
        // (`request` and `reply`); unrelated actions leave it in place.
        match action {
            Action::Submit(mode) => {
                if self.composer.preedit.is_some()
                    || (mode == "follow_up" && self.snapshot()["session"]["running"] != true)
                {
                    return;
                }
                let text = self.composer.text.clone();
                let has_pending = self
                    .active
                    .as_ref()
                    .and_then(|id| self.pending_attachments.get(id))
                    .is_some_and(|items| !items.is_empty())
                    || self.uploads_in_flight > 0;
                if text.trim().is_empty()
                    && !has_pending
                    && self.snapshot()["draft"]["attachments"]
                        .as_array()
                        .is_none_or(Vec::is_empty)
                {
                    return;
                }
                if self.active.is_none() {
                    self.pending_submit = Some(mode);
                    self.dispatch(Action::Create, tx);
                    return;
                }
                if self.snapshot().is_null() {
                    self.pending_submit = Some(mode);
                    return;
                }
                if self.uploads_in_flight > 0 {
                    self.pending_submit = Some(mode);
                    return;
                }
                self.history.push(text);
                if self.history.len() > MAX_HISTORY_ENTRIES {
                    let excess = self.history.len() - MAX_HISTORY_ENTRIES;
                    self.history.drain(..excess);
                }
                self.history_index = self.history.len();
                // Freeze the submission at the keypress, as the TUI does: the composer clears
                // now, so text typed while the host admits it becomes the next draft.
                let submission = Submission {
                    mode,
                    draft: self.draft(),
                    base: self.draft_base.clone(),
                };
                self.composer.clear();
                self.clear_completions();
                self.draft_due = None;
                // The sender follows their own turn wherever they had scrolled.
                tx.scroll_to_bottom("transcript/scroll");
                if self.demo {
                    self.submitting.push_back(submission.clone());
                    crate::fixtures::submit(self, submission.mode, submission.draft);
                } else {
                    self.send_submit(submission);
                }
            }
            Action::DraftChanged => {
                self.draft_due = Some(Instant::now() + Duration::from_millis(180));
                tx.wake_after(Duration::from_millis(180));
                self.dispatch(Action::Complete, tx);
            }
            Action::Request { method, params } => {
                if method == "_reirin/turn/background"
                    && self.snapshot()["session"]["running"] != true
                {
                    return;
                }
                if method == "_reirin/remote/connect" && !self.demo {
                    if let Some(machine) = params["machine_id"].as_str() {
                        self.spawn_window(None, Some(machine));
                    }
                } else {
                    if method == "_reirin/services/run" {
                        crate::views::inspector::start_service_run(self, &params);
                    }
                    self.request(&method, params);
                }
            }
            Action::Surface(surface) => {
                if surface != "detail" {
                    self.close_background_detail();
                    self.detail_child = None;
                    self.selected.remove("ui:detail");
                    self.selected.remove("ui:detail_owner");
                    self.fields.remove("ui:detail_session");
                    self.fields.remove("ui:detail_turn");
                }
                // Add provider (`/provider add`, the model popover) is the provider form in
                // Settings → Models & providers.
                if surface == "provider_add" {
                    crate::views::reset_provider_form(self, "");
                    crate::views::open_provider_form(self);
                    self.surface = "settings".into();
                } else {
                    self.surface = surface;
                }
                self.view_data = Value::Null;
                self.search.clear();
                self.clear_completions();
                self.last_escape = None;
                // Surfaces drop a focus their search field no longer shows.
                self.search.focused = false;
                if matches!(self.surface.as_str(), "model_picker" | "settings") {
                    if self.surface == "settings" {
                        self.request("_reirin/models/list", self.session_params());
                    }
                    self.request("_reirin/providers/list", self.session_params());
                }
                if self.surface == "settings" && self.active.is_some() {
                    self.fields
                        .entry(crate::views::PERMISSIONS_IN_PLACE.into())
                        .or_insert_with(|| TextEdit::new(""))
                        .replace_text("1");
                    self.dispatch(Action::Command("/permissions".into()), tx);
                }
                if self.surface == "mcp" {
                    let (method, params) = crate::views::extensions::open_mcp(self);
                    self.request(method, params);
                    return;
                }
                if self.surface == "skills" {
                    self.request("_reirin/skills/list", self.session_params());
                    return;
                }
                if self.surface == "usage" {
                    self.dispatch(
                        Action::Request {
                            method: "_reirin/usage/get".into(),
                            params: crate::views::inspector::usage_params(self),
                        },
                        tx,
                    );
                    return;
                }
                let method = match self.surface.as_str() {
                    "settings" => "_reirin/settings/get",
                    "model_picker" => "_reirin/models/list",
                    "folders" => "_reirin/workspace/folders",
                    "tree" => "_reirin/session/tree",
                    "crew" => "_reirin/crew/get",
                    "whiteboard" => "_reirin/whiteboard/get",
                    "remote" => "_reirin/remote/machines",
                    _ => "",
                };
                if !method.is_empty() {
                    let mut params = self.session_params();
                    params["scope"] = json!("profile");
                    params["workspace_root"] = self.snapshot()["session"]["workspace_root"].clone();
                    if method == "_reirin/crew/get" {
                        params["cemetery_offset"] = json!(
                            self.fields
                                .get("crew:cemetery_offset")
                                .and_then(|field| field.text.parse::<u64>().ok())
                                .unwrap_or(0)
                        );
                        params["cemetery_limit"] = json!(64);
                    }
                    self.request(method, params);
                }
            }
            Action::Command(line) => {
                self.fields
                    .entry("ui.command".into())
                    .or_insert_with(|| TextEdit::new(""))
                    .replace_text(&line);
                if line == "/quit" {
                    self.wayland_drop.take();
                    tx.quit();
                } else if line == "/copy" {
                    tx.copy(copy_transcript_text(self.snapshot()));
                } else if ["/image", "/img"]
                    .iter()
                    .any(|image| line.trim().eq_ignore_ascii_case(image))
                {
                    if let (Some(session), Some(sender)) = (self.active.clone(), &self.tx) {
                        self.uploads_in_flight += 1;
                        if let Err(error) = sender.send(Work::PasteClipboard { session }) {
                            self.uploads_in_flight -= 1;
                            self.error = Some(error.to_string());
                        }
                    }
                } else {
                    self.request(
                        "_reirin/command/execute",
                        json!({"session_id":self.active,"line":line}),
                    );
                }
            }
            Action::Attach(id) => {
                if let Some(prev) = self.active.clone()
                    && prev != id
                {
                    self.request("_reirin/draft/update", self.draft());
                    self.composer.clear();
                    self.draft_due = None;
                    self.clear_completions();
                    self.draft_base.clear();
                    self.draft_sent.clear();
                    if self.sessions.contains_key(&prev) {
                        self.touch_session(&prev);
                    }
                }
                self.close_background_detail();
                self.active = Some(id.clone());
                if self.sessions.contains_key(&id) {
                    self.touch_session(&id);
                }
                self.evict_inactive_sessions();
                self.surface = "transcript".into();
                self.request("_reirin/session/attach", json!({"session_id":id}));
                // The composer's model, effort and Fast controls read this session's catalog.
                self.models = Value::Null;
                self.permissions = Value::Null;
                self.request("_reirin/models/list", json!({"session_id":id}));
            }
            Action::OpenChild(child) => {
                self.close_background_detail();
                self.surface = "detail".into();
                self.view_data = Value::Null;
                self.selected.remove("ui:detail");
                self.fields.remove("ui:detail_turn");
                self.fields
                    .entry("ui:detail_session".into())
                    .or_insert_with(|| TextEdit::new(""))
                    .replace_text(child.as_str());
                self.detail_child = None;
                self.request(
                    "_reirin/session/child_snapshot",
                    json!({"session_id":self.active,"child_session_id":child}),
                );
            }
            Action::OpenBackground(turn_id) => {
                self.close_background_detail();
                self.surface = "detail".into();
                self.view_data = Value::Null;
                self.selected.remove("ui:detail");
                self.fields.remove("ui:detail_session");
                self.fields
                    .entry("ui:detail_turn".into())
                    .or_insert_with(|| TextEdit::new(""))
                    .replace_text(turn_id.as_str().unwrap_or(""));
                self.detail_background = Some(BackgroundDetail {
                    turn_id: turn_id.clone(),
                    store: BackgroundStore::default(),
                    buffered: Vec::new(),
                    loading: true,
                });
                self.request(
                    "_reirin/session/background_snapshot",
                    json!({"session_id":self.active,"turn_id":turn_id,"subscribe":true}),
                );
            }
            Action::Create => {
                let workspace = self
                    .selected
                    .get("ui:workspace")
                    .and_then(|values| values.first())
                    .map(PathBuf::from)
                    .or_else(|| {
                        self.snapshot()["session"]["workspace_root"]
                            .as_str()
                            .map(PathBuf::from)
                    })
                    .unwrap_or_else(|| {
                        std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."))
                    });
                let mut params = json!({"workspace_root":workspace});
                if !rune::extra_args().iter().any(|arg| arg == "--machine") {
                    let environment: BTreeMap<_, _> = std::env::vars().collect();
                    params["environment"] = json!(environment);
                }
                self.request("_reirin/session/create", params);
            }
            Action::Respond {
                interaction_id,
                value,
            } => {
                self.request(
                    "_reirin/interaction/respond",
                    json!({"session_id":self.active,"interaction_id":interaction_id,"value":value}),
                );
                self.retain_form_edits(&interaction_id);
                self.clear_interaction_inputs(&interaction_id);
            }
            Action::CancelInteraction(id) => {
                // A cancelled form is never retried; dropping its edits zeroizes secrets.
                self.retained_form = None;
                self.clear_interaction_inputs(&id);
                self.request(
                    "_reirin/interaction/cancel",
                    json!({"session_id":self.active,"interaction_id":id}),
                )
            }
            Action::SetField { key, text } => {
                self.fields
                    .entry(key)
                    .or_insert_with(|| TextEdit::new(""))
                    .replace_text(text);
            }
            Action::NewWindow => {
                let active = self.active.clone();
                let machine = window_machine();
                self.spawn_window(active.as_deref(), machine.as_deref());
            }
            Action::ToggleBlock(id) => {
                if !self.expanded.remove(&id) {
                    self.expanded.insert(id);
                }
            }
            Action::Complete => {
                if self.snapshot().is_null() || self.composer.preedit.is_some() {
                    self.clear_completions();
                    return;
                }
                let Some((_, _, marker, query)) = self.completion_token() else {
                    self.clear_completions();
                    return;
                };
                let kind = match marker {
                    "@" => "file",
                    "/" => "command",
                    _ => "skill",
                };
                let query = query.to_owned();
                let kind_changed = self.completion_kind != Some(kind);
                let refresh = kind == "file" && kind_changed;
                if kind_changed {
                    self.clear_completions();
                } else if self.completion_query.as_ref() != Some(&query)
                    && let Some(object) = self.completions.as_object_mut()
                {
                    object.insert("loading".into(), json!(true));
                    object.insert("stale".into(), json!(true));
                }
                self.completion_query = Some(query.clone());
                self.completion_kind = Some(kind);
                self.completion_refresh_due = None;
                if kind == "file" && self.completions.is_null() {
                    self.completions = json!({"items":[],"loading":true});
                }
                self.request(
                    "_reirin/complete",
                    json!({"session_id":self.active,"kind":kind,"query":query,"limit":12,"refresh":refresh}),
                );
            }
            Action::PickCompletion(insert) => {
                if self.composer.preedit.is_some() {
                    return;
                }
                let Some((start, end, marker, _)) = self.completion_token() else {
                    return;
                };
                let insert = match marker {
                    "!$" | "$" => insert
                        .strip_prefix("!$")
                        .or_else(|| insert.strip_prefix('$')),
                    _ => insert.strip_prefix(marker),
                }
                .unwrap_or(&insert);
                let mut text = String::with_capacity(self.composer.text.len() + insert.len() + 2);
                text.push_str(&self.composer.text[..start]);
                text.push_str(marker);
                text.push_str(insert);
                let mut cursor = text.len();
                if let Some(space) = self.composer.text[end..].chars().next() {
                    cursor += space.len_utf8();
                } else {
                    text.push(' ');
                    cursor += 1;
                }
                text.push_str(&self.composer.text[end..]);
                self.composer.replace_text(text);
                self.composer.anchor = cursor;
                self.composer.focus = cursor;
                self.clear_completions();
                self.dispatch(Action::DraftChanged, tx);
            }
            Action::InsertFileMention(mention) => {
                if self.snapshot().is_null() || self.composer.preedit.is_some() {
                    return;
                }
                let (start, end) = (
                    self.composer.anchor.min(self.composer.focus),
                    self.composer.anchor.max(self.composer.focus),
                );
                let text = &self.composer.text;
                let Some(prefix) = text.get(..start) else {
                    return;
                };
                let Some(suffix) = text.get(end..) else {
                    return;
                };
                let mut insert = String::with_capacity(mention.len() + 2);
                if prefix.chars().next_back().is_some_and(|c| {
                    !matches!(
                        c,
                        ' ' | '\t' | '\n' | '\r' | '(' | '[' | '{' | '<' | '\'' | '"' | '`'
                    )
                }) {
                    insert.push(' ');
                }
                insert.push_str(&mention);
                let separator_len = suffix
                    .chars()
                    .next()
                    .filter(|c| matches!(c, ' ' | '\t' | '\n' | '\r'))
                    .map_or(0, char::len_utf8);
                if separator_len == 0 {
                    insert.push(' ');
                }
                self.composer.set_selection(start, end);
                self.composer.insert(&insert);
                if separator_len > 0 {
                    let caret = self.composer.focus + separator_len;
                    self.composer.set_selection(caret, caret);
                }
                self.clear_completions();
                self.dispatch(Action::DraftChanged, tx);
            }
            Action::MoveCompletion(delta) => {
                let count = self.completions["items"].as_array().map_or(0, Vec::len);
                if count > 0 {
                    self.completion_index = (self.completion_index as i64 + i64::from(delta))
                        .rem_euclid(count as i64)
                        as usize;
                }
            }
            Action::AcceptSuggestion => {
                if self.composer.preedit.is_some()
                    || !self.composer.text.is_empty()
                    || self.attachments().next().is_some()
                    || self.uploads_in_flight > 0
                {
                    return;
                }
                let suggestion = self
                    .active
                    .as_ref()
                    .and_then(|id| self.sessions.get(id))
                    .and_then(|store| store.suggestion.clone());
                if let Some(suggestion) = suggestion {
                    self.composer.replace_text(suggestion);
                    self.dispatch(Action::DraftChanged, tx);
                }
            }
            Action::CopyText(text) => tx.copy(text),
            Action::CopyBlock {
                session_id,
                block_id,
            } => {
                if let Some(block) = self.find_copy_block(session_id.as_deref(), &block_id)
                    && let Some(text) = crate::views::transcript::block_text(block)
                {
                    tx.copy(text);
                }
            }
            Action::CopyBlockFence {
                session_id,
                block_id,
                field,
                start,
            } => {
                if let Some(block) = self.find_copy_block(session_id.as_deref(), &block_id)
                    && let Some(text) =
                        crate::views::transcript::block_fence_text(block, field, start)
                {
                    tx.copy(text);
                }
            }
            Action::BlockDetail(id) => {
                let owner = if self.surface == "detail" {
                    self.fields
                        .get("ui:detail_session")
                        .filter(|field| !field.text.is_empty())
                        .map(|field| field.text.clone())
                        .or_else(|| {
                            self.selected
                                .get("ui:detail_owner")
                                .and_then(|ids| ids.first())
                                .cloned()
                        })
                        .or_else(|| self.active.clone())
                } else {
                    self.active.clone()
                };
                self.selected.insert("ui:detail".into(), vec![id.clone()]);
                if let Some(owner) = &owner {
                    self.selected
                        .insert("ui:detail_owner".into(), vec![owner.clone()]);
                }
                self.fields.remove("ui:detail_session");
                self.fields.remove("ui:detail_turn");
                self.surface = "detail".into();
                self.view_data = Value::Null;
                self.request(
                    "_reirin/session/block_detail",
                    json!({"session_id":owner,"block_id":id}),
                );
            }
            Action::ToggleDiff(id) => {
                if let Some(diff) = self.diffs.get_mut(&id) {
                    diff.set_mode(match diff.mode() {
                        rune_kit::diff::DiffMode::Split => rune_kit::diff::DiffMode::Unified,
                        rune_kit::diff::DiffMode::Unified => rune_kit::diff::DiffMode::Split,
                    });
                }
            }
            Action::FileReview(id) => {
                self.file_reviews.remove(&id);
                self.request_file_review(id);
            }
            Action::OpenBlob(id) => {
                let image = self.blob_is_image(&id);
                let scene = self.visual_scene_blobs().contains(&id);
                self.blob_failures.remove(&id);
                self.checked_blobs.remove(&id);
                self.pending_blobs.remove(&id);
                self.remove_blob_image(&id);
                if scene {
                    self.visual_scenes.remove(&id);
                    self.visual_scene_lru.retain(|entry| entry != &id);
                    self.open_visual_scene(id);
                } else {
                    self.open_blob(id, image);
                }
            }
            Action::RemoveAttachment(id) => {
                let Some(session) = self.active.clone() else {
                    return;
                };
                if let Some(pending) = self.pending_attachments.get_mut(&session) {
                    pending.retain(|item| item["blob_id"].as_str() != Some(&id));
                    if pending.is_empty() {
                        self.pending_attachments.remove(&session);
                    }
                }
                let mut draft = self.draft();
                if let Some(attachments) = draft["attachments"].as_array_mut() {
                    attachments.retain(|item| item["blob_id"].as_str() != Some(&id));
                }
                self.draft_due = None;
                self.request("_reirin/draft/update", draft);
            }
            Action::DropHover(hover) => self.composer_drop_hover = hover,
            Action::PickAttachment => {
                tx.open_file(
                    rune::FileDialogOptions {
                        title: self.tr("composer.attach").into(),
                        ..Default::default()
                    },
                    |state: &mut State, result, tx| match result {
                        Ok(Some(path)) => state.dispatch(Action::Upload(vec![path]), tx),
                        Ok(None) => (),
                        Err(error) => state.error = Some(error.to_string()),
                    },
                );
            }
            Action::PasteContent(content) => {
                if self.composer.preedit.is_some() {
                    return;
                }
                if let Some(image) = content.image() {
                    self.dispatch(Action::PasteImage(image.png().to_vec()), tx);
                } else if !content.files().is_empty() {
                    self.dispatch(Action::Upload(content.files().to_vec()), tx);
                } else if !content.text().is_empty() {
                    self.composer.paste(content.text());
                    self.dispatch(Action::DraftChanged, tx);
                }
            }
            Action::SetLocalSetting { id, value } => {
                let mut settings = self.settings.clone();
                let valid = match id.as_str() {
                    "reirin_path" => match value.as_str() {
                        Some("") => {
                            settings.reirin_path = None;
                            true
                        }
                        Some(path) => match executable_reirin(std::path::Path::new(path)) {
                            Ok(path) => {
                                settings.reirin_path = Some(path);
                                true
                            }
                            Err(()) => {
                                let message = crate::i18n::trf(
                                    &self.locale,
                                    "settings.reirin_path_invalid",
                                    &[("path", path)],
                                );
                                self.fields.insert(
                                    REIRIN_PATH_SETTING_ERROR.into(),
                                    TextEdit::new(message),
                                );
                                return;
                            }
                        },
                        None => false,
                    },
                    "global_shortcut" => match value.as_str() {
                        Some(shortcut) => {
                            settings.global_shortcut = shortcut.into();
                            true
                        }
                        None => false,
                    },
                    "notifications" | "notify_attention" | "notify_turn_finished" => {
                        match value.as_bool() {
                            Some(enabled) => {
                                match id.as_str() {
                                    "notifications" => settings.notifications = enabled,
                                    "notify_attention" => settings.notify_attention = enabled,
                                    _ => settings.notify_turn_finished = enabled,
                                }
                                true
                            }
                            None => false,
                        }
                    }
                    "appearance" => match value.as_str() {
                        Some("system") => {
                            settings.dark = None;
                            true
                        }
                        Some("light") => {
                            settings.dark = Some(false);
                            true
                        }
                        Some("dark") => {
                            settings.dark = Some(true);
                            true
                        }
                        _ => false,
                    },
                    "sidebar_width" => match value.as_f64() {
                        Some(width) if width.is_finite() && (180.0..=400.0).contains(&width) => {
                            settings.sidebar_width = width as f32;
                            true
                        }
                        _ => false,
                    },
                    _ => false,
                };
                if !valid {
                    self.error = Some(crate::i18n::trf(
                        &self.locale,
                        "app.invalid_local_setting",
                        &[("detail", &id)],
                    ));
                    return;
                }
                if let Err(error) = settings.save() {
                    self.error = Some(error.to_string());
                    return;
                }
                self.dark = settings.dark;
                self.sidebar.set_width(settings.sidebar_width);
                self.settings = settings;
                self.fields.remove(&format!("settings:local:{id}"));
                if id == "reirin_path" {
                    self.fields.remove(REIRIN_PATH_SETTING_ERROR);
                }
                if id == "global_shortcut" {
                    self.dispatch(Action::RebindShortcut, tx);
                }
                if id == "reirin_path"
                    && let Some(waker) = self.waker.clone()
                {
                    // The running connection captured the old path; a new one starts every
                    // later daemon with this path.
                    setup(self, waker);
                }
            }
            Action::Refresh => {
                self.request("_reirin/session/list", json!({}));
                self.request("_reirin/remote/machines", json!({}));
                self.request("_reirin/command/list", self.session_params());
                self.request(crate::views::account::STATUS, json!({}));
                self.request(crate::views::update::STATUS, json!({}));
            }
            Action::SignIn => crate::views::account::open(self),
            Action::Upload(paths) => {
                if let (Some(session), Some(sender)) = (self.active.clone(), &self.tx) {
                    self.uploads_in_flight += 1;
                    if let Err(e) = sender.send(Work::Upload { session, paths }) {
                        self.uploads_in_flight -= 1;
                        self.error = Some(e.to_string());
                    }
                } else {
                    self.error = Some(self.tr("sidebar.no_sessions").into());
                }
            }
            Action::PasteImage(bytes) => {
                if let (Some(session), Some(sender)) = (self.active.clone(), &self.tx) {
                    self.uploads_in_flight += 1;
                    if let Err(e) = sender.send(Work::PasteImage { session, bytes }) {
                        self.uploads_in_flight -= 1;
                        self.error = Some(e.to_string());
                    }
                } else {
                    self.error = Some(self.tr("sidebar.no_sessions").into());
                }
            }
            Action::DragOut(paths) => {
                if let Some(window) = &self.window
                    && let Err(error) =
                        crate::platform::start_file_drag(window, self.wayland_drop.as_mut(), &paths)
                {
                    self.error = Some(error.to_string());
                }
            }
            Action::RebindShortcut => {
                if self.demo {
                    return;
                }
                if let Some(handle) = self.app_handle.clone() {
                    let previous = self.shortcut.take();
                    let accelerator = self.settings.global_shortcut.clone();
                    std::thread::spawn(move || {
                        let result = previous
                            .map_or(Ok(()), |id| handle.unregister_shortcut(id))
                            .and_then(|()| {
                                if accelerator.is_empty() {
                                    Ok(None)
                                } else {
                                    crate::platform::register_summon_shortcut(&handle, &accelerator)
                                        .map(Some)
                                }
                            });
                        handle.update(move |state, _| match result {
                            Ok(id) => state.shortcut = id,
                            Err(error) => state.error = Some(error.to_string()),
                        });
                    });
                }
            }
            Action::PinVisual(id) => {
                self.pinned_visual_id = Some(id);
                crate::views::reveal_inspector(self);
            }
            Action::UnpinVisual => self.pinned_visual_id = None,
            Action::OpenFullscreenVisual(id) => self.fullscreen_visual_id = Some(id),
            Action::CloseFullscreenVisual => self.fullscreen_visual_id = None,
            Action::OpenImageLightbox {
                blob_id,
                alt,
                caption,
            } => {
                self.image_lightbox = Some(ImageLightbox {
                    blob_id,
                    alt,
                    caption,
                    zoom: 1.0,
                });
            }
            Action::CloseImageLightbox => self.image_lightbox = None,
            Action::ImageLightboxZoom(zoom) => {
                if let Some(lb) = &mut self.image_lightbox
                    && zoom.is_finite()
                {
                    lb.zoom = zoom.clamp(VISUAL_ZOOM.0, VISUAL_ZOOM.1);
                }
            }
            Action::VisualDispatch {
                visual_id,
                event,
                payload,
                live,
            } => {
                let mut params = json!({"session_id":self.active,"visual_id":visual_id,
                    "event":event,"payload":payload});
                if !live {
                    let base_rev = crate::views::visual::find(self, &visual_id)
                        .and_then(|block| block["state_rev"].as_u64());
                    if let Some(rev) = base_rev {
                        params["base_rev"] = json!(rev);
                    }
                }
                self.request("_reirin/visual/dispatch", params);
            }
            Action::VisualQuery {
                visual_id,
                source,
                params,
            } => self.query_visual(&visual_id, &source, params),
            Action::VisualSubmit {
                visual_id,
                state_rev,
                action_id,
                label,
                payload,
                interaction_id,
            } => {
                let mut action = json!({"visual_id":visual_id,"state_rev":state_rev,
                    "action_id":action_id,"label":label});
                if payload.as_object().is_some_and(|p| !p.is_empty()) {
                    action["payload"] = payload;
                }
                match interaction_id {
                    Some(interaction_id) => {
                        // A blocking visual's form inputs travel only in its answer.
                        let prefix = crate::views::visual::input_prefix(&visual_id);
                        let values: serde_json::Map<String, Value> = self
                            .fields
                            .iter()
                            .filter_map(|(key, edit)| {
                                Some((key.strip_prefix(&prefix)?.to_owned(), json!(edit.text)))
                            })
                            .collect();
                        if !values.is_empty() {
                            action["values"] = Value::Object(values);
                        }
                        self.dispatch(
                            Action::Respond {
                                interaction_id,
                                value: action,
                            },
                            tx,
                        );
                    }
                    None => self.submit_visual(action, tx),
                }
            }
            Action::VisualLocalSet { key, value } => {
                if value.is_null() {
                    self.visual_local.remove(&key);
                } else {
                    self.visual_local.insert(key, value);
                    trim_btree_map(&mut self.visual_local, MAX_VISUAL_LOCAL);
                }
            }
            Action::VisualCanvasTransform {
                visual_id,
                pan,
                zoom,
            } => {
                let zoom = if zoom.is_finite() {
                    zoom.clamp(VISUAL_ZOOM.0, VISUAL_ZOOM.1)
                } else {
                    1.0
                };
                if pan.iter().all(|v| v.is_finite()) {
                    self.visual_pan.insert(visual_id.clone(), pan);
                    trim_btree_map(&mut self.visual_pan, MAX_VISUAL_TRANSFORMS);
                }
                self.visual_zoom.insert(visual_id, zoom);
                trim_btree_map(&mut self.visual_zoom, MAX_VISUAL_TRANSFORMS);
            }
            Action::WhiteboardMutate(mut op) => {
                if self.demo {
                    return;
                }
                if let Some(obj) = op.as_object_mut()
                    && let Some(sid) = &self.active
                {
                    obj.insert("session_id".into(), json!(sid));
                }
                self.request("_reirin/whiteboard/mutate", op);
            }
            Action::WhiteboardCodraw {
                instruction,
                pointer,
                bound_box_id,
                full_prototype,
            } => {
                if self.demo {
                    if full_prototype {
                        self.whiteboard.board["artboard"]["mode"] = json!("prototype");
                        self.whiteboard.board["artboard"]["show_annotations"] = json!(false);
                        if let Some(boxes) = self.whiteboard.board["boxes"].as_array_mut() {
                            for b in boxes {
                                if b["id"] == "ai_box" {
                                    b["fidelity"] = json!("realized");
                                    b["ui_kind"] = json!("chat");
                                    b["title"] = json!("AI 洞察助手");
                                    b["ui_spec"] = json!({
                                        "messages": [
                                            {"role": "user", "text": "本周增长主要来自哪里？"},
                                            {"role": "assistant", "text": "企业版续费贡献了 +18.4% MRR，Linear Studio 和 Arc Design 已完成转化。"}
                                        ],
                                        "placeholder": "继续追问数据洞察..."
                                    });
                                }
                            }
                        }
                        self.whiteboard.board["agent_cursor"]["visible"] = json!(false);
                    }
                    return;
                }
                self.whiteboard.codraw_busy = true;
                self.whiteboard.status_note = Some(if full_prototype {
                    "Rendering full prototype...".into()
                } else {
                    "Co-drawing...".into()
                });
                let mut params = json!({
                    "session_id": self.active,
                    "instruction": instruction,
                    "full_prototype": full_prototype,
                    "record_transcript": !full_prototype,
                });
                if let Some([px, py]) = pointer {
                    params["pointer_x"] = json!(px);
                    params["pointer_y"] = json!(py);
                }
                if let Some(bid) = bound_box_id {
                    params["bound_box_id"] = json!(bid);
                }
                self.request("_reirin/whiteboard/codraw", params);
                tx.wake_after(Duration::from_millis(16));
            }
            Action::WhiteboardImplement { instruction } => {
                if self.demo {
                    return;
                }
                self.whiteboard.implement_busy = true;
                let mut params = json!({
                    "session_id": self.active,
                    "theme": if self.dark == Some(true) { "dark" } else { "light" },
                });
                if let Some(instr) = instruction {
                    params["instruction"] = json!(instr);
                }
                self.request("_reirin/whiteboard/implement", params);
            }
            Action::WhiteboardToggleMic => {
                if self.whiteboard.recording {
                    match self.whiteboard.stop_recording() {
                        Ok(wav) => {
                            let asr_url = self
                                .fields
                                .get(crate::views::whiteboard::ASR_URL_FIELD)
                                .map(|f| f.text.trim().to_owned())
                                .filter(|s| !s.is_empty())
                                .or_else(|| {
                                    self.whiteboard.board["asr_url"].as_str().map(str::to_owned)
                                });
                            let (pointer, bound_box_id) = self.whiteboard.active_pointer_context();
                            let params = crate::views::whiteboard::encode_wav_transcribe_params(
                                self.active.as_deref(),
                                &wav,
                                asr_url.as_deref(),
                                pointer,
                                bound_box_id.as_deref(),
                            );
                            self.whiteboard.transcribe_busy = true;
                            self.whiteboard.status_note = Some("Transcribing voice...".into());
                            self.request("_reirin/whiteboard/transcribe", params);
                            tx.wake_after(Duration::from_millis(16));
                        }
                        Err(msg) => {
                            self.whiteboard.status_note = Some(msg);
                        }
                    }
                } else {
                    match self.whiteboard.start_recording() {
                        Ok(()) => tx.wake_after(Duration::from_millis(16)),
                        Err(msg) => {
                            self.whiteboard.status_note = Some(msg);
                        }
                    }
                }
            }
            Action::Reconnect => {
                if self.connected {
                    return;
                }
                self.daemon_stopped = false;
                self.offline_reason = None;
                self.tunnel_checked = false;
                if let Some(sender) = &self.tx {
                    let _ = sender.send(Work::Reconnect);
                }
            }
        }
    }
    /// Asks for a page of a visual's bound source, keeping the rows shown until it lands.
    fn query_visual(&mut self, visual_id: &str, source: &str, params: Value) {
        let key = crate::views::visual::query_key(visual_id, source);
        let entry = self.visual_queries.entry(key).or_insert_with(|| json!({}));
        entry["loading"] = json!(true);
        if let Some(entry) = entry.as_object_mut() {
            entry.remove("error");
        }
        trim_btree_map(&mut self.visual_queries, MAX_VISUAL_QUERIES);
        let mut request = json!({"session_id":self.active,"visual_id":visual_id,"source":source});
        if let (Some(request), Value::Object(params)) = (request.as_object_mut(), params) {
            request.extend(params);
        }
        self.request("_reirin/visual/query", request);
    }
    /// An interactive visual's structured turn, at the shared draft's current revision. The
    /// draft and the composer stay as they are: the turn's prompt is the action's label.
    fn submit_visual(&mut self, action: Value, tx: &mut Tx) {
        let Some(session) = self.active.clone() else {
            return;
        };
        let Some(revision) = self.snapshot()["draft"]["revision"].as_u64() else {
            return;
        };
        let mode = if self.snapshot()["session"]["running"] == true {
            "steer"
        } else {
            "prompt"
        };
        tx.scroll_to_bottom("transcript/scroll");
        self.in_flight.insert(VISUAL_SUBMIT.into());
        if self.demo {
            crate::fixtures::submit_visual(self, mode, revision, action);
            return;
        }
        let sent = match &self.tx {
            Some(sender) => sender
                .send(Work::Submit {
                    session: session.clone(),
                    draft: json!({"session_id":session,"base_revision":revision}),
                    mode: mode.into(),
                    visual_action: Some(action),
                })
                .map_err(|error| error.to_string()),
            None => Err(self.tr("app.disconnected").into()),
        };
        if let Err(error) = sent {
            self.in_flight.remove(VISUAL_SUBMIT);
            self.error = Some(error);
        }
    }
    /// Fetches a visual's scene blob (`scene_blob_id`) as JSON.
    fn open_visual_scene(&mut self, id: String) {
        if self.visual_scenes.contains_key(&id)
            || self.pending_blobs.contains(&id)
            || self.blob_failures.contains_key(&id)
        {
            return;
        }
        if self.demo {
            match crate::fixtures::visual_scene(&id) {
                Ok(scene) => {
                    self.insert_visual_scene(id, scene);
                }
                Err(error) => self.record_blob_failure(id, error),
            }
            return;
        }
        match &self.tx {
            Some(sender) => match sender.send(Work::VisualScene(id.clone())) {
                Ok(()) => {
                    self.pending_blobs.insert(id);
                }
                Err(error) => self.blob_failure(id, error.to_string()),
            },
            None => self.blob_failure(id, self.tr("app.disconnected").into()),
        }
    }
    /// The scene blobs of the active session's visuals.
    fn visual_scene_blobs(&self) -> Vec<String> {
        crate::views::visual::blocks(self)
            .filter(|block| !block["scene"].is_object())
            .filter_map(|block| block["scene_blob_id"].as_str().map(str::to_owned))
            .collect()
    }
    /// The images, text inputs and bound sources the active session's visual scenes use:
    /// images download, inputs get their fields (secret ones masked), and each bound source
    /// asks for its first page once.
    fn prepare_visuals(&mut self) {
        self.prune_visual_scenes();
        for id in self.visual_scene_blobs() {
            self.open_visual_scene(id);
        }
        let mut images = Vec::new();
        let mut inputs = Vec::new();
        let mut queries = Vec::new();
        for block in crate::views::visual::blocks(self) {
            let Some(scene) = crate::views::visual::scene(self, block) else {
                continue;
            };
            let vid = block["visual_id"].as_str().unwrap_or("");
            images.extend(crate::views::visual::image_blobs(scene));
            inputs.extend(crate::views::visual::text_inputs(vid, scene));
            for source in crate::views::visual::sources(scene) {
                let key = crate::views::visual::query_key(vid, &source);
                if !self.visual_queries.contains_key(&key) {
                    queries.push((vid.to_owned(), source));
                }
            }
        }
        if !self.demo {
            for id in images {
                self.open_blob(id, true);
            }
        }
        for (key, value, secret) in inputs {
            self.fields.entry(key).or_insert_with(|| {
                if secret {
                    TextEdit::new("").secure()
                } else {
                    TextEdit::new(value)
                }
            });
        }
        for (vid, source) in queries {
            self.query_visual(&vid, &source, json!({"offset":0,"limit":100}));
        }
    }
    fn apply_snapshot(&mut self, id: String, snapshot: Value) {
        let remote = snapshot["draft"]["text"].as_str().unwrap_or("").to_owned();
        let first = self
            .sessions
            .get(&id)
            .and_then(|s| s.snapshot.as_ref())
            .is_none();
        if let Err(error) = self
            .sessions
            .entry(id.clone())
            .or_default()
            .apply_snapshot(snapshot)
        {
            self.error = Some(error.to_string());
            return;
        }
        if let Some(snapshot) = self
            .sessions
            .get(&id)
            .and_then(|store| store.snapshot.as_ref())
        {
            self.sound.observe_snapshot(&id, snapshot);
        }
        let is_active = self.active.get_or_insert_with(|| id.clone()) == &id;
        if is_active {
            self.touch_session(&id);
            self.draft_sent.clear();
            if self.pending_submit.is_some() || (first && !self.composer.text.is_empty()) {
                // Text typed before the first attach is this window's draft: it is pushed
                // (or submitted by the waiting submission) as it is.
                self.draft_base = remote;
                if self.pending_submit.is_none() {
                    self.flush_draft();
                }
            } else {
                // On reattach, text typed meanwhile merges with the daemon's draft; an
                // untouched composer takes it.
                self.observe_draft(&remote, None);
            }
        } else {
            self.touch_session(&id);
        }
        self.evict_inactive_sessions();
        self.prepare_fields();
    }
    /// Diff states for the active transcript's diff blocks and its visuals' `diff` nodes.
    fn sync_diffs(&mut self) {
        let Some(blocks) = self
            .active
            .as_ref()
            .and_then(|id| self.sessions.get(id))
            .and_then(|store| store.snapshot.as_ref())
            .and_then(|snapshot| snapshot["blocks"].as_array())
        else {
            self.diffs.clear();
            self.diff_patches.clear();
            return;
        };
        let mut wanted_ids: HashSet<String> = HashSet::new();
        // (state key, path, old path, patch, patch hash) only for new or changed entries.
        let mut updates: Vec<(String, String, String, String, u64)> = Vec::new();
        for block in blocks {
            match block["kind"].as_str() {
                Some("diff") => {
                    let (Some(id), Some(patch)) =
                        (block["block_id"].as_str(), block["patch"].as_str())
                    else {
                        continue;
                    };
                    wanted_ids.insert(id.to_owned());
                    let hash = patch_hash(patch);
                    if self.diffs.contains_key(id)
                        && self
                            .diff_patches
                            .get(id)
                            .is_some_and(|previous| *previous == hash)
                    {
                        continue;
                    }
                    let path = block["path"].as_str().unwrap_or("");
                    let old_path = block["old_path"].as_str().unwrap_or(path);
                    updates.push((id.into(), path.into(), old_path.into(), patch.into(), hash));
                }
                Some("visual") => {
                    let Some(scene) = crate::views::visual::scene(self, block) else {
                        continue;
                    };
                    let vid = block["visual_id"].as_str().unwrap_or("");
                    for (key, path, patch) in crate::views::visual::diff_nodes(vid, scene) {
                        let hash = patch_hash(&patch);
                        let unchanged = self.diffs.contains_key(&key)
                            && self
                                .diff_patches
                                .get(&key)
                                .is_some_and(|previous| *previous == hash);
                        wanted_ids.insert(key.clone());
                        if !unchanged {
                            updates.push((key, path.clone(), path, patch, hash));
                        }
                    }
                }
                _ => {}
            }
        }
        self.diffs.retain(|id, _| wanted_ids.contains(id));
        self.diff_patches.retain(|id, _| wanted_ids.contains(id));
        for (id, path, old_path, patch, hash) in updates {
            if self.diffs.contains_key(&id)
                && self
                    .diff_patches
                    .get(&id)
                    .is_some_and(|previous| *previous == hash)
            {
                continue;
            }
            let mut files = rune_kit::diff::parse(&patch);
            if files.is_empty() && patch.lines().any(|line| line.starts_with("@@ ")) {
                files = rune_kit::diff::parse(&format!("--- a/{old_path}\n+++ b/{path}\n{patch}"));
            }
            let mut diff = rune_kit::diff::DiffState::new(files);
            diff.set_mode(self.diffs.get(&id).map_or_else(
                || {
                    if self.split_diff {
                        rune_kit::diff::DiffMode::Split
                    } else {
                        rune_kit::diff::DiffMode::Unified
                    }
                },
                rune_kit::diff::DiffState::mode,
            ));
            diff.set_highlighter(crate::highlight::highlighter());
            self.diffs.insert(id.clone(), diff);
            self.diff_patches.insert(id, hash);
        }
    }
    pub fn prepare_fields(&mut self) {
        if !self.demo {
            let mut seen = HashSet::new();
            let mut touch = Vec::new();
            let mut blobs = Vec::new();
            let mut image_budget = MAX_BLOB_IMAGE_COUNT;
            // Prioritize composer attachments, then newest transcript blocks first, bounded to the
            // image cache budget so long histories do not thrash LRU eviction and re-downloads.
            for blob in self.attachments().chain(
                self.snapshot()["blocks"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .rev()
                    .flat_map(|block| block["images"].as_array().into_iter().flatten().rev()),
            ) {
                let (Some(id), Some(mime)) = (blob["blob_id"].as_str(), blob["mime_type"].as_str())
                else {
                    continue;
                };
                if !seen.insert(id.to_owned()) {
                    continue;
                }
                let is_image = mime.starts_with("image/");
                if is_image {
                    if image_budget == 0 {
                        continue;
                    }
                    image_budget -= 1;
                }
                if self.blob_images.contains_key(id) {
                    touch.push(id.to_owned());
                } else if !self.pending_blobs.contains(id)
                    && !self.blob_failures.contains_key(id)
                    && !self.checked_blobs.contains(id)
                {
                    blobs.push((id.to_owned(), is_image));
                }
            }
            // Touch oldest-first among the active window so newest attachments/blocks end up MRU.
            for id in touch.into_iter().rev() {
                self.touch_blob_image(&id);
            }
            for (id, image) in blobs {
                self.open_blob(id, image);
            }
        }
        self.prepare_visuals();
        self.sync_diffs();
        let interactions = self.snapshot()["interactions"]
            .as_array()
            .cloned()
            .unwrap_or_default();
        let current: HashSet<String> = interactions
            .iter()
            .filter_map(|interaction| interaction["interaction_id"].as_str().map(str::to_owned))
            .collect();
        let previous = std::mem::take(&mut self.interaction_input_ids);
        for closed in previous.difference(&current) {
            self.clear_interaction_inputs(closed);
        }
        let opened = current.difference(&previous).next().is_some();
        self.interaction_input_ids = current;
        self.adopt_retained_form(&interactions, opened);
        self.file_reviews
            .retain(|id, _| self.interaction_input_ids.contains(id));
        let reviews: Vec<String> = interactions
            .iter()
            .filter(|interaction| crate::interactions::needs_file_review(interaction))
            .filter_map(|interaction| interaction["interaction_id"].as_str())
            .filter(|id| !self.file_reviews.contains_key(*id))
            .map(str::to_owned)
            .collect();
        for id in reviews {
            self.request_file_review(id);
        }
        for interaction in interactions {
            let id = interaction["interaction_id"].as_str().unwrap_or("");
            for key in ["secret", "typed", "feedback", "other"] {
                let name = format!("{id}:{key}");
                self.fields.entry(name).or_insert_with(|| {
                    if key == "secret" {
                        TextEdit::new("").secure()
                    } else {
                        TextEdit::new("")
                    }
                });
            }
            for field in interaction["fields"].as_array().into_iter().flatten() {
                let key = format!("{id}:{}", field["id"].as_str().unwrap_or(""));
                self.fields.entry(key).or_insert_with(|| {
                    let value = field["default"]
                        .as_str()
                        .map(str::to_owned)
                        .unwrap_or_else(|| {
                            if field["default"].is_null() {
                                String::new()
                            } else {
                                field["default"].to_string()
                            }
                        });
                    if field["type"] == "password" {
                        TextEdit::new(value).secure()
                    } else {
                        TextEdit::new(value)
                    }
                });
            }
            for q in interaction["questions"].as_array().into_iter().flatten() {
                self.fields
                    .entry(format!("{id}:{}:other", q["id"].as_str().unwrap_or("")))
                    .or_insert_with(|| TextEdit::new(""));
            }
        }
        for key in ["session:title", "tree:label", "settings:value"] {
            self.fields
                .entry(key.into())
                .or_insert_with(|| TextEdit::new(""));
        }
    }
    fn finish_reply(&mut self, method: &str, failed: bool) {
        self.in_flight.remove(method);
        if method == "_reirin/crew/get" {
            self.crew_refresh_in_flight = false;
            self.crew_refresh_due = Some(Instant::now() + Duration::from_secs(1));
        }
        if method == "_reirin/blob/upload" {
            self.uploads_in_flight = self.uploads_in_flight.saturating_sub(1);
            if failed {
                self.pending_submit = None;
            }
        }
    }

    /// A rejected session or folder change: the sidebar row or folder list restores its last
    /// confirmed state and shows `message` next to it.
    fn inline_error(&mut self, method: &str, session: Option<&str>, message: String) {
        if method.starts_with("_reirin/workspace/") {
            self.selected.remove(crate::views::pickers::FOLDER_PENDING);
            self.fields.insert(
                crate::views::pickers::FOLDER_ERROR.into(),
                TextEdit::new(message),
            );
        } else {
            crate::views::sidebar::settle_session_change(self, session, Some(message));
        }
    }

    fn rpc_error(&mut self, error: &reirin_protocol::RpcError, session: Option<&str>) {
        self.error_code = error.application_code().map(|code| {
            if code == reirin_protocol::ErrorCode::RemoteOffline
                && error.data.as_ref().and_then(|data| data["cause"].as_str())
                    == Some("gateway_unreachable")
            {
                // Keep the wire code stable but give the remote page a distinct explanation.
                "gateway_unreachable".to_owned()
            } else {
                code.as_str().to_owned()
            }
        });
        if self.error_code.as_deref() == Some("draft_conflict")
            && let Some(session) = session.map(str::to_owned).or_else(|| self.active.clone())
        {
            self.request("_reirin/session/attach", json!({"session_id":session}));
        }
    }

    fn accepts_background_reply(&self, context: &ReplyContext) -> bool {
        context.method != "_reirin/session/background_snapshot"
            || (self.active == context.session
                && self.detail_background.as_ref().is_some_and(|detail| {
                    detail.turn_id.as_str() == context.background_turn.as_deref()
                }))
    }

    // Called only within ClientReply::apply (or directly by deterministic tests).
    // Metadata injection and stable RPC error inspection therefore happen after
    // the epoch check, while the wire frame still owns its delivery budget.
    fn apply_rpc_reply(
        &mut self,
        context: &ReplyContext,
        rpc_method: &str,
        result: Result<Value, reirin_protocol::RpcError>,
        tx: &mut Tx,
    ) {
        if !self.accepts_background_reply(context) {
            self.finish_reply(&context.method, result.is_err());
            return;
        }
        match result {
            Ok(mut value) => {
                if context.method == "_reirin/session/attach" {
                    // Managed attach already queued Snapshot/Crew siblings. They
                    // apply through event(); the intact blocking reply only acks.
                    self.finish_reply(&context.method, false);
                } else {
                    context.annotate(&mut value);
                    self.reply(&context.method, Ok(value), tx);
                }
            }
            Err(error) => {
                if context.model_setting {
                    self.fields
                        .insert(MODEL_SETTING_ERROR.into(), TextEdit::new(error.message));
                    self.finish_reply(&context.method, true);
                    return;
                }
                if let Some(id) = context.file_review() {
                    if error.application_code()
                        == Some(reirin_protocol::ErrorCode::InteractionClosed)
                    {
                        // Settled elsewhere; the card leaves with the next event.
                        self.file_reviews.remove(id);
                        self.finish_reply(&context.method, true);
                        return;
                    }
                    self.fail_file_review(id, &error.to_string());
                }
                if context.method == "_reirin/turn/submit" && self.submission_error(&error) {
                    self.finish_reply(&context.method, true);
                    if self.error.is_some() {
                        self.error_code = error
                            .application_code()
                            .map(|code| code.as_str().to_owned());
                        self.error_method = Some(rpc_method.into());
                    }
                    return;
                }
                if context.method == "_reirin/draft/update"
                    && error.application_code() == Some(reirin_protocol::ErrorCode::DraftConflict)
                    && let Some(session) = &context.session
                    && let Some(draft) = error.data.as_ref().map(|data| &data["draft"])
                    && draft.is_object()
                {
                    // Another client's edit landed first: keep both and send the merge at
                    // the current revision, without an error.
                    self.finish_reply(&context.method, true);
                    self.adopt_draft(session, draft);
                    if self.active.as_deref() == Some(session.as_str())
                        && self.submitting.is_empty()
                    {
                        self.reconcile_draft(draft["text"].as_str().unwrap_or(""));
                    }
                    return;
                }
                if crate::views::sidebar::session_change(&context.method)
                    || context.method.starts_with("_reirin/workspace/")
                {
                    // Shown next to its cause, not as a window banner.
                    self.finish_reply(&context.method, true);
                    self.inline_error(&context.method, context.session.as_deref(), error.message);
                    return;
                }
                self.rpc_error(&error, context.session.as_deref());
                self.reply(&context.method, Err(error.to_string()), tx);
                self.error_method = Some(rpc_method.into());
            }
        }
    }

    fn incoming_reply(&mut self, context: ReplyContext, payload: ReplyPayload, tx: &mut Tx) {
        if let Some(request) = &context.explorer {
            match payload {
                ReplyPayload::Rpc(reply) | ReplyPayload::Failed(WorkFailure::Rpc { reply, .. }) => {
                    if !reply.apply(|result| self.explorer.apply(request, result.as_ref().ok())) {
                        self.explorer.apply(request, None);
                    }
                }
                _ => self.explorer.apply(request, None),
            }
            return;
        }
        let (rpc_method, reply) = match payload {
            ReplyPayload::Rpc(reply) => (context.method.as_str(), reply),
            ReplyPayload::Failed(WorkFailure::Rpc { method, reply }) => (method, reply),
            ReplyPayload::Failed(WorkFailure::Stale | WorkFailure::Disconnected(_)) => {
                // No reducer or error application, and no retry of a possibly
                // completed side effect. Only retire the UI's pending marker; a dropped
                // connection is reported by the offline banner, not as this request's error.
                // A stale review is fetched again once the session is reattached.
                if let Some(id) = context.file_review() {
                    self.file_reviews.remove(id);
                }
                if crate::views::sidebar::session_change(&context.method) {
                    // Unknown outcome: the row stops waiting; the next list shows the truth.
                    crate::views::sidebar::settle_session_change(
                        self,
                        context.session.as_deref(),
                        None,
                    );
                    self.request("_reirin/session/list", json!({}));
                }
                if context.method == "_reirin/turn/submit" {
                    // Unknown outcome, as for a dropped TUI request: the text returns to the
                    // composer rather than being lost.
                    self.settle_submission(Settled::Rejected);
                }
                self.finish_reply(&context.method, true);
                return;
            }
            ReplyPayload::Failed(WorkFailure::Local(error)) => {
                if !self.accepts_background_reply(&context) {
                    self.finish_reply(&context.method, true);
                    return;
                }
                self.error_code = None;
                if let Some(id) = context.file_review() {
                    self.fail_file_review(id, &error);
                }
                self.reply(&context.method, Err(error), tx);
                return;
            }
            ReplyPayload::Complete => {
                self.reply(&context.method, Ok(Value::Null), tx);
                return;
            }
            ReplyPayload::Attachments(attachments) => {
                let attachments: Vec<_> = attachments
                    .into_iter()
                    .map(|attachment| {
                        json!({
                            "blob_id":attachment.blob_id,"mime_type":attachment.mime_type,
                            "name":attachment.name,"size":attachment.size
                        })
                    })
                    .collect();
                let mut value = json!({"attachments":attachments});
                context.annotate(&mut value);
                self.reply(&context.method, Ok(value), tx);
                return;
            }
        };
        if !reply.apply(|result| self.apply_rpc_reply(&context, rpc_method, result, tx)) {
            self.finish_reply(&context.method, true);
        }
    }

    fn start_trace_copy(&mut self) {
        // Fixtures/render-only sessions retain artifact metadata but must never
        // touch the native clipboard or pretend that a copy occurred.
        if self.demo || rune::is_headless() {
            return;
        }
        let Some(blob_id) = self.view_data["snapshot"]["blob_id"]
            .as_str()
            .map(str::to_owned)
        else {
            self.trace_copy_notice("", Err("trace snapshot: missing blob_id"));
            return;
        };
        self.in_flight.insert("trace_copy".into());
        let result = match &self.tx {
            Some(sender) => sender
                .send(Work::CopyTrace(blob_id.clone()))
                .map_err(|error| error.to_string()),
            None => Err(self.tr("app.disconnected").into()),
        };
        if let Err(error) = result {
            self.error_code = None;
            self.error_method = Some("trace_copy".into());
            self.trace_copy_notice(&blob_id, Err(&error));
        }
    }

    fn trace_copy_notice(&mut self, blob_id: &str, result: Result<(), &str>) {
        self.in_flight.remove("trace_copy");
        match result {
            Ok(()) => {
                if self.surface == "output"
                    && self.view_data["snapshot_type"] == "trace"
                    && self.view_data["snapshot"]["blob_id"].as_str() == Some(blob_id)
                {
                    self.view_data["client_notice"] = json!(self.tr("status.trace_copied"));
                }
            }
            Err(detail) => {
                // A failed native operation is a local error, not a host claim
                // that a copy succeeded. Preserve any RPC code/method supplied
                // by the still-enveloped blob/get failure below.
                self.error = Some(crate::i18n::trf(
                    &self.locale,
                    "status.trace_copy_failed",
                    &[("detail", detail)],
                ));
            }
        }
    }

    fn incoming_trace_copy(&mut self, blob_id: String, result: Result<(), TraceCopyFailure>) {
        self.in_flight.remove("trace_copy");
        match result {
            Ok(()) => self.trace_copy_notice(&blob_id, Ok(())),
            Err(TraceCopyFailure::Clipboard(error)) => {
                self.error_code = None;
                self.error_method = Some("trace_copy".into());
                self.trace_copy_notice(&blob_id, Err(&error));
            }
            Err(TraceCopyFailure::Blob(
                WorkFailure::Local(error) | WorkFailure::Disconnected(error),
            )) => {
                self.error_code = None;
                self.error_method = Some("_reirin/blob/get".into());
                self.trace_copy_notice(&blob_id, Err(&error));
                self.record_blob_failure(blob_id, error);
            }
            Err(TraceCopyFailure::Blob(WorkFailure::Rpc { method, reply })) => {
                reply.apply(|result| {
                    let error = result.expect_err("the worker retained a trace download RPC error");
                    self.rpc_error(&error, None);
                    self.error_method = Some(method.into());
                    let detail = error.to_string();
                    self.trace_copy_notice(&blob_id, Err(&detail));
                    self.record_blob_failure(blob_id, detail);
                });
            }
            Err(TraceCopyFailure::Blob(WorkFailure::Stale)) => (),
        }
    }

    pub(crate) fn reply(&mut self, method: &str, result: Result<Value, String>, tx: &mut Tx) {
        self.finish_reply(method, result.is_err());
        let mut value = match result {
            Ok(value) => value,
            Err(e) => {
                if method == "_reirin/whiteboard/codraw" {
                    self.whiteboard.codraw_busy = false;
                    self.whiteboard.status_note = Some(e.clone());
                } else if method == "_reirin/whiteboard/transcribe" {
                    self.whiteboard.transcribe_busy = false;
                    self.whiteboard.status_note = Some(e.clone());
                } else if method == "_reirin/whiteboard/implement" {
                    self.whiteboard.implement_busy = false;
                }
                if method == "_reirin/session/background_snapshot"
                    && self.detail_background.is_some()
                {
                    self.dispatch(Action::Surface("transcript".into()), tx);
                }
                if method == "_reirin/turn/submit" {
                    // As in the TUI, a prompt the host accepted but failed to admit is not
                    // restored; any other rejection returns its text.
                    self.settle_submission(
                        if self.error_code.as_deref() == Some("internal_error") {
                            Settled::Consumed
                        } else {
                            Settled::Rejected
                        },
                    );
                }
                if method == "_reirin/visual/query" {
                    // Shown beside the table or log whose page it was, with its Retry.
                    for page in self.visual_queries.values_mut() {
                        if page["loading"] == true {
                            page["loading"] = json!(false);
                            page["error"] = json!(e);
                        }
                    }
                    return;
                }
                if crate::views::extensions::fail(self, method, &e)
                    || crate::views::inspector::fail_service_run(self, method, &e)
                    || crate::views::account::fail(self, method, &e)
                    || crate::views::update::fail(self, method, &e)
                {
                    return;
                }
                if crate::views::sidebar::session_change(method)
                    || method.starts_with("_reirin/workspace/")
                {
                    let session = self.active.clone();
                    self.inline_error(method, session.as_deref(), e);
                    return;
                }
                self.error = Some(e);
                self.error_method = Some(method.into());
                return;
            }
        };
        // The action that caused the shown error succeeded: the error is resolved.
        if self.error_method.as_deref() == Some(method) {
            self.error = None;
            self.error_code = None;
            self.error_method = None;
        }
        let response_session = value["__client_session_id"]
            .as_str()
            .map(str::to_owned)
            .or_else(|| self.active.clone());
        match method {
            "_reirin/command/execute" | "_reirin/interaction/respond"
                if value["snapshot_type"] == "session" && response_session == self.active =>
            {
                if let Some(id) = value["snapshot"]["session_id"].as_str() {
                    self.dispatch(Action::Attach(id.into()), tx);
                }
            }
            "_reirin/session/list" => {
                for session in value["sessions"].as_array().into_iter().flatten() {
                    if let Some(id) = session["session_id"].as_str() {
                        self.daemon.sessions.insert(id.into(), session.clone());
                    }
                }
                if self.active.is_none()
                    && let Some(id) = self.daemon.sessions.keys().next().cloned()
                {
                    self.dispatch(Action::Attach(id), tx);
                }
                if let Some(query) = value["__client_query"].as_str() {
                    crate::views::sidebar::apply_results(self, query, &value);
                }
            }
            "_reirin/session/fork" => {
                crate::views::sidebar::settle_session_change(
                    self,
                    response_session.as_deref(),
                    None,
                );
                if let Some(id) = value["session"]["session_id"].as_str() {
                    self.dispatch(Action::Attach(id.into()), tx);
                }
            }
            "_reirin/session/create" => {
                if let Some(id) = value["session"]["session_id"].as_str() {
                    self.dispatch(Action::Attach(id.into()), tx);
                }
            }
            "_reirin/session/attach" => {
                if let Some(snapshot) = value.get_mut("snapshot").map(Value::take)
                    && let Some(id) = snapshot["session"]["session_id"]
                        .as_str()
                        .map(str::to_owned)
                {
                    self.apply_snapshot(id, snapshot);
                }
            }
            "_reirin/remote/machines" => {
                self.daemon.machines = value["machines"].as_array().cloned().unwrap_or_default();
                self.remote = remote_account(&value);
            }
            "_reirin/complete" => {
                if response_session == self.active
                    && self.composer.preedit.is_none()
                    && self
                        .completion_token()
                        .is_some_and(|(_, _, marker, query)| {
                            self.completion_query.as_deref() == Some(query)
                                && value["__client_query"]
                                    .as_str()
                                    .is_none_or(|requested| requested == query)
                                && value["__client_kind"].as_str().is_none_or(|kind| {
                                    kind == match marker {
                                        "@" => "file",
                                        "/" => "command",
                                        _ => "skill",
                                    }
                                })
                        })
                {
                    if self.completions["items"] != value["items"] {
                        self.completion_index = 0;
                    }
                    self.completions = value;
                    self.completion_refresh_due = self.completions["loading"]
                        .as_bool()
                        .unwrap_or(false)
                        .then(|| Instant::now() + Duration::from_millis(50));
                    if self.completion_refresh_due.is_some() {
                        tx.wake_after(Duration::from_millis(50));
                    }
                }
            }
            "_reirin/suggest" => {
                if let Some(id) = response_session
                    && (self.sessions.contains_key(&id) || self.active.as_deref() == Some(&id))
                {
                    self.sessions.entry(id).or_default().suggestion =
                        value["text"].as_str().map(str::to_owned);
                }
            }
            "_reirin/draft/update" => {
                if let Some(id) = response_session
                    && let Some(snapshot) =
                        self.sessions.get_mut(&id).and_then(|s| s.snapshot.as_mut())
                    && snapshot["draft"]["revision"].as_u64() < value["revision"].as_u64()
                {
                    snapshot["draft"]["revision"] = value["revision"].clone();
                }
            }
            "_reirin/session/child_snapshot" => {
                let child = value["session"]["session_id"].as_str();
                if self.surface == "detail"
                    && child.is_some()
                    && self
                        .fields
                        .get("ui:detail_session")
                        .map(|f| f.text.as_str())
                        == child
                {
                    self.detail_child = Some(value);
                }
            }
            "_reirin/session/background_snapshot" => {
                let mut value = value;
                if let Some(object) = value.as_object_mut() {
                    object.retain(|key, _| !key.starts_with("__client_"));
                }
                self.apply_background_snapshot(value);
            }
            "_reirin/turn/submit" => {
                if let Some(id) = &response_session {
                    self.pending_attachments.remove(id);
                }
                // The composer already cleared at the keypress; what was typed since becomes
                // the next draft.
                self.settle_submission(Settled::Consumed);
            }
            "_reirin/turn/cancel" => {
                let restored = &value["restored_draft"];
                if let Some(session) = response_session.as_deref()
                    && Some(session) == self.active.as_deref()
                    && let Some(text) = restored["text"].as_str()
                    && let Some(revision) = restored["revision"].as_u64()
                    && self.snapshot()["draft"]["revision"].as_u64() < Some(revision)
                {
                    // The daemon also broadcasts this revision. Whichever arrives first
                    // reconciles with live edits instead of replacing the composer.
                    self.adopt_draft(session, restored);
                    self.observe_draft(text, None);
                }
            }
            "_reirin/command/execute" | "_reirin/providers/use" => match value["kind"].as_str() {
                Some("open") => {
                    if let Some(surface) = value["open"].as_str() {
                        self.dispatch(Action::Surface(surface.into()), tx);
                    }
                }
                Some("snapshot")
                    if value["snapshot_type"] == "permissions"
                        && self
                            .fields
                            .remove(crate::views::PERMISSIONS_IN_PLACE)
                            .is_some_and(|flag| !flag.text.is_empty()) =>
                {
                    self.permissions = value["snapshot"].clone();
                }
                Some("snapshot" | "text") => {
                    self.view_data = value;
                    self.surface = "output".into();
                    if self.view_data["kind"] == "snapshot"
                        && self.view_data["snapshot_type"] == "trace"
                    {
                        self.start_trace_copy();
                    }
                }
                _ => (),
            },
            "_reirin/blob/upload" => {
                if let (Some(id), Some(attachments)) =
                    (response_session, value["attachments"].as_array())
                {
                    self.pending_attachments
                        .entry(id.clone())
                        .or_default()
                        .extend(attachments.iter().cloned());
                    self.request("_reirin/draft/update", self.draft_for(&id));
                }
            }
            "_reirin/session/tree_action" => {
                self.request("_reirin/session/tree", self.session_params())
            }
            "_reirin/session/rename" => {
                crate::views::sidebar::settle_session_change(
                    self,
                    response_session.as_deref(),
                    None,
                );
                self.request("_reirin/session/list", json!({}));
            }
            "_reirin/session/remove" => {
                // Only now, with the daemon's confirmation, does the session leave the list.
                if let Some(id) = response_session {
                    crate::views::sidebar::settle_session_change(self, Some(&id), None);
                    self.daemon.sessions.remove(&id);
                    if let Some(results) = self.selected.get_mut(crate::views::sidebar::RESULTS) {
                        results.retain(|result| *result != id);
                    }
                    let evicted = self.sessions.remove(&id);
                    self.retire_session_resources(&id, evicted.as_ref());
                    if evicted.is_some() && self.active.as_ref() == Some(&id) {
                        self.active = None;
                        self.composer.clear();
                        if let Some(next) = self.sessions.keys().next().cloned() {
                            self.dispatch(Action::Attach(next), tx);
                        }
                    }
                }
                self.request("_reirin/session/list", json!({}));
            }
            "_reirin/workspace/folders"
            | "_reirin/workspace/add_folder"
            | "_reirin/workspace/remove_folder" => {
                self.selected.remove(crate::views::pickers::FOLDER_PENDING);
                self.fields.remove(crate::views::pickers::FOLDER_ERROR);
                if self.surface == "folders" {
                    self.view_data = value;
                }
            }
            "_reirin/remote/forget" => self.request("_reirin/remote/machines", json!({})),
            "_reirin/remote/connect" => {
                let old_sessions = std::mem::take(&mut self.sessions);
                for (id, store) in &old_sessions {
                    self.retire_session_resources(id, Some(store));
                }
                self.daemon = DaemonStore::default();
                self.active = None;
                self.dispatch(Action::Refresh, tx);
            }
            "_reirin/command/list" => self.commands = value,
            "_reirin/settings/get" | "_reirin/settings/set" => {
                self.fields
                    .retain(|key, _| !key.starts_with("settings:row:"));
                self.fields.remove(MODEL_SETTING_ERROR);
                if self.surface == "settings" {
                    self.view_data = value;
                }
                if method == "_reirin/settings/set" {
                    // A model or provider change can change the catalog and its capabilities.
                    self.request("_reirin/models/list", self.session_params());
                }
            }
            "_reirin/models/list" => {
                // The Models surface reads its catalog as its view data, like every surface.
                if self.surface == "model_picker" {
                    self.view_data = value.clone();
                }
                self.models = value;
            }
            "_reirin/providers/list" => self.providers = value,
            "_reirin/providers/add" | "_reirin/providers/set_key" => {
                self.fields
                    .retain(|key, _| !key.starts_with(crate::views::FORM_ERROR));
                if value["added"] == true {
                    crate::views::reset_provider_form(self, "");
                    self.request("_reirin/providers/list", self.session_params());
                    self.request("_reirin/models/list", self.session_params());
                } else {
                    for (name, message) in value["errors"].as_object().into_iter().flatten() {
                        self.fields.insert(
                            format!("{}{name}", crate::views::FORM_ERROR),
                            TextEdit::new(message.as_str().unwrap_or("")),
                        );
                    }
                    if let Some(message) = value["message"].as_str() {
                        self.fields.insert(
                            format!("{}message", crate::views::FORM_ERROR),
                            TextEdit::new(message),
                        );
                    }
                }
            }
            "_reirin/interaction/respond" if self.surface == "settings" => {
                // A rule revocation confirmed in Settings shows its result in place.
                self.fields
                    .entry(crate::views::PERMISSIONS_IN_PLACE.into())
                    .or_insert_with(|| TextEdit::new(""))
                    .replace_text("1");
                self.dispatch(Action::Command("/permissions".into()), tx);
            }
            "_reirin/crew/get" => {
                if self.surface == "crew" && response_session == self.active {
                    self.view_data = value;
                }
            }
            "_reirin/permissions/acknowledge_full_access" => {
                if value["acknowledged"] == false {
                    self.error = Some(
                        value["message"]
                            .as_str()
                            .map(str::to_owned)
                            .unwrap_or_else(|| value.to_string()),
                    );
                    self.error_method = Some(method.into());
                }
            }
            crate::views::account::LOGIN
            | crate::views::account::STATUS
            | crate::views::account::LOGOUT => crate::views::account::apply(self, method, value),
            crate::views::update::RESPOND => crate::views::update::apply(self, &value),
            // Refresh reads it for the update offer; the status page also shows it whole.
            "_reirin/daemon/status" => {
                crate::views::update::apply(self, &value["update"]);
                if self.surface == "status" {
                    self.view_data = value;
                }
            }
            "_reirin/session/tree" | "_reirin/session/block_detail" => self.view_data = value,
            "_reirin/usage/get" => self.usage_report = value,
            "_reirin/services/run" => crate::views::inspector::apply_service_run(self, &value),
            FILE_REVIEW_METHOD => self.apply_file_review(value),
            "_reirin/visual/dispatch" => {
                if let Some(store) = response_session
                    .as_ref()
                    .and_then(|id| self.sessions.get_mut(id))
                {
                    store.apply_visual_result(&value);
                }
            }
            "_reirin/visual/query" => {
                if let (Some(visual_id), Some(source)) =
                    (value["visual_id"].as_str(), value["source"].as_str())
                {
                    let key = crate::views::visual::query_key(visual_id, source);
                    self.visual_queries.insert(key, value);
                    trim_btree_map(&mut self.visual_queries, MAX_VISUAL_QUERIES);
                }
            }
            "_reirin/whiteboard/get" | "_reirin/whiteboard/mutate" => {
                if value["whiteboard"].is_object() {
                    self.whiteboard
                        .apply_board(value["whiteboard"].take(), &mut self.fields);
                }
            }
            "_reirin/whiteboard/transcribe" => {
                self.whiteboard.transcribe_busy = false;
                self.whiteboard.status_note = value["codraw_error"]
                    .as_str()
                    .map(|e| format!("Co-draw note: {e}"));
                if value["whiteboard"].is_object() {
                    self.whiteboard
                        .apply_board(value["whiteboard"].take(), &mut self.fields);
                }
            }
            "_reirin/whiteboard/codraw" => {
                self.whiteboard.codraw_busy = false;
                self.whiteboard.status_note = None;
                if value["whiteboard"].is_object() {
                    self.whiteboard
                        .apply_board(value["whiteboard"].take(), &mut self.fields);
                }
            }
            "_reirin/whiteboard/implement" => {
                self.whiteboard.implement_busy = false;
                self.whiteboard.status_note = None;
                self.dispatch(Action::Surface("transcript".into()), tx);
            }
            "_reirin/mcp/catalog"
            | "_reirin/mcp/action"
            | "_reirin/mcp/confirm"
            | "_reirin/skills/list" => crate::views::extensions::apply(self, method, value),
            _ => (),
        }
        self.prepare_fields();
    }
    pub(crate) fn event(&mut self, event: ClientEvent, tx: &mut Tx) {
        match event {
            ClientEvent::Connected(value) => {
                self.connected = true;
                self.daemon_stopped = false;
                self.offline_reason = None;
                self.tunnel_checked = false;
                if self.error_method.as_deref() == Some(TUNNEL) {
                    self.error = None;
                    self.error_code = None;
                    self.error_method = None;
                }
                let meta = &value["_meta"]["reirin"];
                self.locale = meta["locale"].as_str().unwrap_or("en").into();
                self.local_machine = meta["machine"].clone();
                self.daemon.profile = meta["profile"].clone();
                self.connection_id = meta["connection_id"].as_u64();
                set_language(&self.locale);
                self.localize_native_menu();
                self.dispatch(Action::Refresh, tx);
                if let Some(id) = self.active.clone() {
                    self.dispatch(Action::Attach(id), tx);
                }
            }
            ClientEvent::Disconnected(error) => {
                // The connection loop reconnects (restarting the daemon if needed); the
                // reconnecting banner carries the reason instead of a lasting error.
                self.connected = false;
                self.daemon_stopped = false;
                self.explorer.disconnected();
                self.offline_reason = Some(error);
                self.in_flight.clear();
                self.reattaching.clear();
                self.crew_refresh_in_flight = false;
                // A remote window's connection is the tunnel; only the local daemon knows
                // whether its target went offline or this machine left the account.
                if !self.tunnel_checked
                    && window_machine().is_some()
                    && let Some(sender) = &self.tx
                {
                    self.tunnel_checked = sender.send(Work::CheckTunnel).is_ok();
                }
            }
            ClientEvent::Reconnecting => {
                self.connected = false;
                self.daemon_stopped = false;
            }
            ClientEvent::Stopped => {
                self.connected = false;
                self.daemon_stopped = true;
                self.offline_reason = None;
                self.explorer.disconnected();
                self.in_flight.clear();
                self.reattaching.clear();
                self.crew_refresh_in_flight = false;
            }
            ClientEvent::DaemonSubscribed { seq } => {
                self.daemon.seq = seq;
                self.dispatch(Action::Refresh, tx);
            }
            ClientEvent::SessionAttachFailed { session_id, error } => {
                self.reattaching.remove(&session_id);
                // A reconnect reattaches every session this window opened. One the user is
                // not looking at reports its failure when it is selected again, rather
                // than leaving a banner over the session that did reattach.
                if self.active.as_deref() == Some(session_id.as_str()) {
                    self.in_flight.remove("_reirin/session/attach");
                    self.rpc_error(&error, Some(&session_id));
                    self.error = Some(error.to_string());
                    self.error_method = Some("_reirin/session/attach".into());
                }
            }
            ClientEvent::SessionSnapshot {
                session_id,
                snapshot,
            } => {
                self.reattaching.remove(&session_id);
                if self.active.is_none() || self.active.as_deref() == Some(session_id.as_str()) {
                    self.in_flight.remove("_reirin/session/attach");
                    if self.error_method.as_deref() == Some("_reirin/session/attach") {
                        self.error = None;
                        self.error_code = None;
                        self.error_method = None;
                    }
                }
                self.apply_snapshot(session_id, snapshot)
            }
            ClientEvent::SessionCrew { session_id, crew } => {
                if !self.sessions.contains_key(&session_id)
                    && self.active.as_deref() != Some(session_id.as_str())
                {
                    return;
                }
                let Some(store) = self
                    .sessions
                    .get_mut(&session_id)
                    .filter(|store| store.snapshot.is_some())
                else {
                    self.request("_reirin/session/attach", json!({"session_id":session_id}));
                    return;
                };
                let visible =
                    self.surface == "crew" && self.active.as_deref() == Some(session_id.as_str());
                let update = visible.then(|| crew.clone());
                if let Err(error) = store.apply_crew(crew) {
                    self.error = Some(error.to_string());
                    return;
                }
                if let Some(mut crew) = update {
                    let offset = self
                        .fields
                        .get("crew:cemetery_offset")
                        .and_then(|field| field.text.parse::<u64>().ok())
                        .unwrap_or(0);
                    if crew["cemetery"]["offset"].as_u64().unwrap_or(0) != offset {
                        if self.view_data["cemetery"]["offset"].as_u64() == Some(offset) {
                            crew["cemetery"] = self.view_data["cemetery"].clone();
                        }
                        self.crew_refresh_due = Some(Instant::now());
                    }
                    self.view_data = crew;
                }
            }
            ClientEvent::Notification { method, mut params } => {
                if method == "_reirin/daemon/event" {
                    let applied = self.daemon.apply_event(params.clone()) == ApplyOutcome::Applied;
                    if applied {
                        let session_attached = params["session_id"]
                            .as_str()
                            .and_then(|id| self.sessions.get(id))
                            .is_some_and(|store| store.snapshot.is_some());
                        self.sound.observe_daemon_event(&params, session_attached);
                        if params["type"] == "remote_changed" {
                            self.remote = remote_account(&params);
                        }
                        if params["type"] == "auth_changed" {
                            crate::views::account::changed(self);
                            // The account behind the machine list changed with it.
                            self.request("_reirin/remote/machines", json!({}));
                        }
                    }
                    if params["type"] == "session_changed"
                        && let Some(id) = params["session"]["session_id"].as_str()
                        && let Some(snapshot) = self
                            .sessions
                            .get_mut(id)
                            .and_then(|store| store.snapshot.as_mut())
                    {
                        snapshot["session"] = params["session"].clone();
                    }
                    if applied
                        && params["type"] == "profile_changed"
                        && let Some(locale) = params["locale"].as_str()
                        && locale != self.locale
                    {
                        self.locale = locale.into();
                        set_language(locale);
                        self.localize_native_menu();
                        if self.surface == "settings" {
                            crate::views::settings::refresh(self, tx);
                        }
                    }
                    if params["type"] == "attention" && self.settings.notify_attention {
                        self.notify(
                            params["title"].as_str().unwrap_or("Reirin"),
                            self.tr("app.attention"),
                        );
                    }
                } else if method == "_reirin/interaction/changed"
                    && let Some(id) = params.get("session_id").and_then(Value::as_str)
                {
                    // Unsequenced: the session's whole app list, outside its event stream.
                    let id = id.to_owned();
                    let list = match params.get_mut("interactions").map(Value::take) {
                        Some(Value::Array(list)) => list,
                        _ => Vec::new(),
                    };
                    let opened = (self.active.as_deref() == Some(id.as_str()))
                        .then(|| {
                            list.iter()
                                .find(|it| {
                                    it["interaction_id"]
                                        .as_str()
                                        .is_some_and(|id| !self.interaction_input_ids.contains(id))
                                })
                                .cloned()
                        })
                        .flatten();
                    if let Some(store) = self.sessions.get_mut(&id)
                        && let Err(error) = store.apply_app_interactions(list)
                    {
                        self.error = Some(error.to_string());
                    } else if let Some(opened) = opened {
                        crate::interactions::reveal_owner(self, &opened, tx);
                    }
                    self.prepare_fields();
                } else if method == "_reirin/interaction/notice" {
                    crate::interactions::app_notice(self, &params);
                } else if method == "_reirin/session/event"
                    && let Some(id) = params.get("session_id").and_then(Value::as_str)
                {
                    let id = id.to_owned();
                    let is_active = self.active.as_deref() == Some(id.as_str());
                    if !is_active && !self.sessions.contains_key(&id) {
                        // Drop late in-flight events for detached/evicted sessions instead of
                        // reviving an empty SessionStore and triggering a zombie reattach.
                        return;
                    }
                    let event_type = params["type"].as_str().unwrap_or("").to_owned();
                    let is_background = params["background"] == true;
                    let sound_event = sound_watches_session_event(&params).then(|| params.clone());
                    let crew_update = (event_type == "crew" && self.surface == "crew" && is_active)
                        .then(|| params["crew"].clone());
                    let whiteboard_update = (event_type == "whiteboard" && is_active)
                        .then(|| params["whiteboard"].clone());
                    if event_type == "draft"
                        && let Some(pending) = self.pending_attachments.get_mut(&id)
                    {
                        pending.retain(|attachment| {
                            !params["draft"]["attachments"]
                                .as_array()
                                .into_iter()
                                .flatten()
                                .any(|confirmed| confirmed["blob_id"] == attachment["blob_id"])
                        });
                        if pending.is_empty() {
                            self.pending_attachments.remove(&id);
                        }
                    }
                    let draft_update = (event_type == "draft" && is_active).then(|| {
                        (
                            params["draft"]["text"].as_str().unwrap_or("").to_owned(),
                            params["origin_connection_id"].as_u64(),
                        )
                    });
                    let background_params = ((is_background || event_type == "background_updated")
                        && is_active
                        && self
                            .detail_background
                            .as_ref()
                            .is_some_and(|detail| params["turn_id"] == detail.turn_id))
                    .then(|| params.clone());
                    let refresh_child = (!is_background
                        && event_type == "children"
                        && is_active
                        && self.detail_child.is_some())
                    .then(|| {
                        self.fields
                            .get("ui:detail_session")
                            .map(|f| f.text.as_str())
                            .filter(|child| {
                                params["children"]
                                    .as_array()
                                    .into_iter()
                                    .flatten()
                                    .any(|row| row["session_id"] == *child)
                            })
                            .map(str::to_owned)
                    })
                    .flatten();
                    let outcome = self
                        .sessions
                        .entry(id.clone())
                        .or_default()
                        .apply_event(params);
                    match outcome {
                        Ok(ApplyOutcome::Applied) => {
                            if let Some(sound_event) = sound_event {
                                self.sound.observe_session_event(&id, &sound_event);
                            }
                        }
                        // The projection no longer matches the host stream (a gap, or a block
                        // it already holds): take a fresh snapshot, as the TUI does, instead of
                        // freezing on the last applied event.
                        Ok(ApplyOutcome::Reattach) if self.reattaching.insert(id.clone()) => {
                            self.request("_reirin/session/attach", json!({"session_id":id}));
                        }
                        _ => {}
                    }
                    if let Some(wb) = whiteboard_update {
                        self.whiteboard.apply_board(wb, &mut self.fields);
                        if self.surface == "whiteboard" {
                            tx.wake_after(Duration::from_millis(16));
                        }
                    }
                    if let Some(mut crew) = crew_update {
                        let offset = self
                            .fields
                            .get("crew:cemetery_offset")
                            .and_then(|field| field.text.parse::<u64>().ok())
                            .unwrap_or(0);
                        if crew["cemetery"]["offset"].as_u64().unwrap_or(0) != offset {
                            if self.view_data["cemetery"]["offset"].as_u64() == Some(offset) {
                                crew["cemetery"] = self.view_data["cemetery"].clone();
                            }
                            self.crew_refresh_due = Some(Instant::now());
                        }
                        self.view_data = crew;
                    }
                    if let Some((text, origin)) = draft_update
                        && matches!(outcome, Ok(ApplyOutcome::Applied))
                    {
                        self.observe_draft(&text, origin);
                    }
                    if let Some(background_params) = background_params {
                        self.background_event(background_params);
                    } else if let Some(child) = refresh_child {
                        // The open child conversation refreshes when its parent reports it.
                        self.request(
                            "_reirin/session/child_snapshot",
                            json!({"session_id":id,"child_session_id":child}),
                        );
                    }
                    if event_type == "turn_finished" && self.settings.notify_turn_finished {
                        self.notify("Reirin", self.tr("app.turn_finished"));
                    }
                    if matches!(outcome, Ok(ApplyOutcome::Applied))
                        && is_active
                        && session_event_needs_prepare(&event_type, is_background)
                    {
                        self.prepare_fields();
                    }
                }
            }
            ClientEvent::Response {
                result: Err(error), ..
            } => self.rpc_error(&error, None),
            ClientEvent::Response { .. } => (),
            ClientEvent::ServerRequest { id, .. } => {
                if let Some(sender) = &self.tx {
                    let _ = sender.send(Work::RejectServerRequest(id));
                }
            }
        }
    }
    /// Why this remote window's tunnel to `target` closed, from the local daemon's account
    /// list: this machine left the account, signed out, or the target went offline are
    /// lasting errors; anything else, including no answer, stays the reconnecting banner.
    fn tunnel_closed(&mut self, target: &str, result: Result<Value, WorkFailure>) {
        let Ok(listed) = result else { return };
        let machines = listed["machines"].as_array().map_or(&[][..], Vec::as_slice);
        let online = machines
            .iter()
            .any(|m| m["machine_id"] == target && m["online"] == true);
        let code = match listed["access_state"].as_str() {
            Some("forgotten") => "remote_forgotten",
            Some("signed_out") => "remote_signed_out",
            _ if !online => "remote_offline",
            _ => return,
        };
        self.error = Some(code.into());
        self.error_code = Some(code.into());
        self.error_method = Some(TUNNEL.into());
    }
    fn spawn_window(&mut self, session: Option<&str>, machine: Option<&str>) {
        let result = std::env::current_exe()
            .and_then(|exe| {
                let mut command = std::process::Command::new(exe);
                if let Some(session) = session {
                    command.args(["--session", session]);
                }
                if let Some(machine) = machine {
                    command.args(["--machine", machine]);
                }
                command.spawn()
            })
            .and_then(|mut child| {
                // Reap the window process when it exits so closed windows do not linger as zombies.
                std::thread::Builder::new()
                    .name("reirin-window-reaper".into())
                    .spawn(move || child.wait())
                    .map(drop)
            });
        if let Err(error) = result {
            self.error = Some(error.to_string());
        }
    }
    pub fn localize_native_menu(&mut self) {
        if let Some(tray) = &self.tray {
            tray.set_menu(vec![
                rune::TrayItem::action("show", "Reirin"),
                rune::TrayItem::action("new", self.tr("app.new_window")),
                rune::TrayItem::Separator,
                rune::TrayItem::action("quit", self.tr("app.quit")),
            ]);
        }
        let new_window = self.tr("app.new_window").to_owned();
        let quit = self.tr("app.quit").to_owned();
        if let Some(status) = self.status_item.as_mut()
            && let Err(error) = status.set_menu(vec![
                reirin_platform::StatusMenuItem::Action {
                    id: "show".into(),
                    label: "Reirin".into(),
                    enabled: true,
                },
                reirin_platform::StatusMenuItem::Action {
                    id: "new".into(),
                    label: new_window,
                    enabled: true,
                },
                reirin_platform::StatusMenuItem::Separator,
                reirin_platform::StatusMenuItem::Action {
                    id: "quit".into(),
                    label: quit,
                    enabled: true,
                },
            ])
        {
            self.error = Some(error.to_string());
        }
    }
    fn notify(&self, title: &str, body: &str) {
        if !self.settings.notifications || self.demo || rune::is_headless() {
            return;
        }
        let title = title.to_owned();
        let body = body.to_owned();
        std::thread::spawn(move || {
            let result = reirin_platform::Notifications::new("dev.reirin.desktop", "Reirin")
                .and_then(|mut service| {
                    service.show(&reirin_platform::Notification {
                        id: format!("reirin-{title}"),
                        title,
                        body,
                    })
                });
            if let Err(error) = result {
                eprintln!("Reirin notification: {error}");
            }
        });
    }
}
/// Resolve an absolute path to an executable without launching it.
fn executable_reirin(path: &std::path::Path) -> Result<PathBuf, ()> {
    if !path.is_absolute() {
        return Err(());
    }
    let path = path.canonicalize().map_err(|_| ())?;
    let metadata = path.metadata().map_err(|_| ())?;
    if !metadata.is_file() {
        return Err(());
    }
    #[cfg(unix)]
    if std::os::unix::fs::PermissionsExt::mode(&metadata.permissions()) & 0o111 == 0 {
        return Err(());
    }
    #[cfg(windows)]
    if !is_windows_executable(&path) {
        return Err(());
    }
    Ok(path)
}

#[cfg(windows)]
fn is_windows_executable(path: &std::path::Path) -> bool {
    use std::os::windows::ffi::OsStrExt;

    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn GetBinaryTypeW(path: *const u16, binary_type: *mut u32) -> i32;
    }

    let wide: Vec<u16> = path.as_os_str().encode_wide().chain([0]).collect();
    let mut binary_type = 0;
    // SAFETY: wide is a live NUL-terminated UTF-16 path and binary_type is writable.
    let found = unsafe { GetBinaryTypeW(wide.as_ptr(), &mut binary_type) };
    const SCS_32BIT_BINARY: u32 = 0;
    const SCS_64BIT_BINARY: u32 = 6;
    found != 0 && matches!(binary_type, SCS_32BIT_BINARY | SCS_64BIT_BINARY)
}

fn clipboard_png() -> Result<Vec<u8>, String> {
    let image = arboard::Clipboard::new()
        .map_err(|e| e.to_string())?
        .get_image()
        .map_err(|e| e.to_string())?;
    let mut bytes = Vec::new();
    {
        let mut encoder = png::Encoder::new(
            &mut bytes,
            u32::try_from(image.width).map_err(|e| e.to_string())?,
            u32::try_from(image.height).map_err(|e| e.to_string())?,
        );
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        encoder
            .write_header()
            .map_err(|e| e.to_string())?
            .write_image_data(&image.bytes)
            .map_err(|e| e.to_string())?;
    }
    Ok(bytes)
}
pub(crate) fn set_language(locale: &str) {
    rune::text::set_language(Some(
        crate::i18n::Locale::from_tag(locale)
            .unwrap_or_default()
            .text_language(),
    ));
}

/// The machine this window is tunnelled to (`--machine`), if any.
fn window_machine() -> Option<String> {
    rune::extra_args()
        .windows(2)
        .find(|pair| pair[0] == "--machine")
        .map(|pair| pair[1].clone())
}

/// The local daemon's `_reirin/remote/machines`, over a short-lived connection of its own:
/// the window's connection is the closed tunnel.
fn check_tunnel(local: &ClientOptions) -> Result<Value, WorkFailure> {
    // Deliveries are applied at once so the connection's epoch stays current for the reply.
    let client = Client::connect(local.clone(), |delivery| {
        delivery.apply(drop);
    })?;
    consume_call(&client, "_reirin/remote/machines", json!({}), Ok)
}

/// The account fields a machines result and a `remote_changed` event share.
fn remote_account(value: &Value) -> Value {
    json!({
        "signed_in": value["signed_in"],
        "remote_access": value["remote_access"],
        "access_state": value["access_state"],
    })
}

pub fn setup(state: &mut State, waker: Waker) {
    if state.demo {
        return;
    }
    state.waker = Some(waker.clone());
    if rune::is_headless() {
        state.live_started = Some(Instant::now());
    }
    let (work_tx, work_rx) = mpsc::channel();
    let (event_tx, event_rx) = mpsc::channel();
    state.tx = Some(work_tx);
    state.rx = Some(event_rx);
    let options = ClientOptions {
        reirin_path: state.settings.reirin_path.clone(),
        window_label: format!("window-{}", std::process::id()),
        machine_id: window_machine(),
        ..Default::default()
    };
    let local = ClientOptions {
        machine_id: None,
        ..options.clone()
    };
    std::thread::spawn(move || {
        let images = rune::ImageCache::new(waker.clone());
        let callback_tx = event_tx.clone();
        let callback_waker = waker.clone();
        let client = match Client::connect(options, move |delivery| {
            let _ = callback_tx.send(Incoming::Client(delivery));
            callback_waker();
        }) {
            Ok(client) => client,
            Err(error) => {
                let _ = event_tx.send(Incoming::Reply(
                    ReplyContext::new("initialize", None),
                    ReplyPayload::Failed(WorkFailure::Local(error.to_string())),
                ));
                waker();
                return;
            }
        };
        let mut revisions: BTreeMap<String, u64> = BTreeMap::new();
        // In particular on Linux, clipboard ownership must outlive set_text.
        // Keep the successful native owner alive for this worker's lifetime.
        let mut clipboard: Option<arboard::Clipboard> = None;
        for work in work_rx {
            let (context, payload) = match work {
                Work::Request(method, mut params) => {
                    // Use managed non-public attach for session_id attaches so reirin-client
                    // moves the inline snapshot and crew directly into SessionSnapshot/SessionCrew
                    // without cloning a duplicate copy into an unused blocking ClientReply.
                    if method == "_reirin/session/attach"
                        && params.get("resume_target").is_none()
                        && params.get("since_seq").is_none()
                        && let Some(session) = params["session_id"].as_str()
                    {
                        if let Err(error) = client.attach(session) {
                            let _ = event_tx.send(Incoming::Reply(
                                ReplyContext::new(method, Some(session.to_owned())),
                                ReplyPayload::Failed(error.into()),
                            ));
                            waker();
                        }
                        continue;
                    }
                    let session = params["session_id"].as_str().map(str::to_owned);
                    if method == "_reirin/draft/update" {
                        params["base_revision"] = json!(
                            params["base_revision"].as_u64().unwrap_or(0).max(
                                session
                                    .as_ref()
                                    .and_then(|id| revisions.get(id))
                                    .copied()
                                    .unwrap_or(0)
                            )
                        );
                    }
                    let mut context = ReplyContext::new(method, session);
                    context.model_setting = context.method == "_reirin/settings/set"
                        && params["scope"] == "profile"
                        && params["id"] == "model";
                    if context.method == "_reirin/complete" {
                        context.query = params["query"].as_str().map(str::to_owned);
                        context.kind = params["kind"].as_str().map(str::to_owned);
                    }
                    if context.method == "_reirin/session/list" {
                        context.query = params["query"].as_str().map(str::to_owned);
                    }
                    if context.method == FILE_REVIEW_METHOD {
                        context.interaction = params["interaction_id"].as_str().map(str::to_owned);
                    }
                    if context.method == "_reirin/session/background_snapshot" {
                        context.background_turn = params["turn_id"].as_str().map(str::to_owned);
                    }
                    let payload =
                        match client.call(&context.method, params, Duration::from_secs(30)) {
                            Ok(reply) => {
                                // Inspect only the scalar needed to serialize later
                                // draft writes. The original payload and its lease
                                // still go intact to the UI; this does not ack it.
                                if context.method == "_reirin/draft/update"
                                    && let Some(session) = &context.session
                                    && let Ok(value) = reply.result()
                                    && let Some(revision) = value["revision"].as_u64()
                                {
                                    revisions.insert(session.clone(), revision);
                                }
                                ReplyPayload::Rpc(reply)
                            }
                            Err(error) => ReplyPayload::Failed(error.into()),
                        };
                    (context, payload)
                }
                Work::Explorer(request) => {
                    let mut context = ReplyContext::new(crate::views::explorer::METHOD, None);
                    let payload = match client.call(
                        &context.method,
                        request.params(),
                        Duration::from_secs(30),
                    ) {
                        Ok(reply) => ReplyPayload::Rpc(reply),
                        Err(error) => ReplyPayload::Failed(error.into()),
                    };
                    context.explorer = Some(request);
                    (context, payload)
                }
                Work::Submit {
                    session,
                    draft,
                    mode,
                    visual_action: Some(action),
                } => {
                    // A visual's action is its own prompt; the shared draft stays untouched.
                    let revision = draft["base_revision"]
                        .as_u64()
                        .unwrap_or(0)
                        .max(*revisions.get(&session).unwrap_or(&0));
                    let result = call_rpc(
                        &client,
                        "_reirin/turn/submit",
                        json!({"session_id":session,"draft_revision":revision,"mode":mode,
                            "visual_action":action}),
                    );
                    (
                        ReplyContext::new(VISUAL_SUBMIT, Some(session)),
                        result
                            .map(ReplyPayload::Rpc)
                            .unwrap_or_else(ReplyPayload::Failed),
                    )
                }
                Work::Submit {
                    session,
                    mut draft,
                    mode,
                    visual_action: None,
                } => {
                    draft["base_revision"] = json!(
                        draft["base_revision"]
                            .as_u64()
                            .unwrap_or(0)
                            .max(*revisions.get(&session).unwrap_or(&0))
                    );
                    let result = (|| {
                        let revision =
                            consume_call(&client, "_reirin/draft/update", draft, |value| {
                                value["revision"]
                                    .as_u64()
                                    .ok_or_else(|| "draft/update: missing revision".into())
                            })?;
                        revisions.insert(session.clone(), revision);
                        call_rpc(
                            &client,
                            "_reirin/turn/submit",
                            json!({"session_id":session,"draft_revision":revision,"mode":mode}),
                        )
                    })();
                    (
                        ReplyContext::new("_reirin/turn/submit", Some(session)),
                        result
                            .map(ReplyPayload::Rpc)
                            .unwrap_or_else(ReplyPayload::Failed),
                    )
                }
                Work::Upload { session, paths } => {
                    let result = upload(&client, paths);
                    (
                        ReplyContext::new("_reirin/blob/upload", Some(session)),
                        result
                            .map(ReplyPayload::Attachments)
                            .unwrap_or_else(ReplyPayload::Failed),
                    )
                }
                Work::PasteImage { session, bytes } => {
                    let result =
                        upload_bytes(&client, &session, "clipboard.png", "image/png", &bytes);
                    (
                        ReplyContext::new("_reirin/blob/upload", Some(session)),
                        result
                            .map(ReplyPayload::Attachments)
                            .unwrap_or_else(ReplyPayload::Failed),
                    )
                }
                Work::RejectServerRequest(id) => {
                    let result = client.respond(
                        id,
                        Err(reirin_protocol::RpcError {
                            code: -32601,
                            message: "Desktop uses _reirin interactions".into(),
                            data: None,
                        }),
                    );
                    let payload = match result {
                        Ok(()) => ReplyPayload::Complete,
                        Err(error) => ReplyPayload::Failed(WorkFailure::Local(error.to_string())),
                    };
                    (ReplyContext::new("server_response", None), payload)
                }
                Work::PasteClipboard { session } => {
                    let result = clipboard_png()
                        .map_err(WorkFailure::Local)
                        .and_then(|bytes| {
                            upload_bytes(&client, &session, "clipboard.png", "image/png", &bytes)
                        });
                    (
                        ReplyContext::new("_reirin/blob/upload", Some(session)),
                        result
                            .map(ReplyPayload::Attachments)
                            .unwrap_or_else(ReplyPayload::Failed),
                    )
                }
                Work::VisualScene(id) => {
                    let result = download_blob(&client, &id).and_then(|bytes| {
                        serde_json::from_slice(&bytes)
                            .map_err(|error| WorkFailure::Local(format!("scene {id}: {error}")))
                    });
                    let _ = event_tx.send(Incoming::VisualScene(id, result));
                    waker();
                    continue;
                }
                Work::OpenBlob(id) => {
                    // Each raw chunk was applied into the resource accumulator
                    // on this worker. Only the derived cache handle crosses UI.
                    let result = download_blob(&client, &id).map(|bytes| {
                        let encoded_bytes = bytes.len();
                        (images.load(bytes), encoded_bytes)
                    });
                    let _ = event_tx.send(Incoming::Blob(id, result));
                    waker();
                    continue;
                }
                Work::CheckTunnel => {
                    let result = check_tunnel(&local);
                    let _ = event_tx.send(Incoming::TunnelChecked(result));
                    waker();
                    continue;
                }
                Work::CheckBlob(id) => {
                    let result = consume_call(
                        &client,
                        "_reirin/blob/get",
                        json!({"blob_id":id,"offset":0,"length":1}),
                        blob_available,
                    );
                    let _ = event_tx.send(Incoming::BlobChecked(id, result));
                    waker();
                    continue;
                }
                Work::CopyTrace(blob_id) => {
                    let result = download_blob(&client, &blob_id)
                        .map_err(TraceCopyFailure::Blob)
                        .and_then(|bytes| {
                            copy_trace_bytes(bytes, |text| {
                                if clipboard.is_none() {
                                    clipboard = Some(
                                        arboard::Clipboard::new()
                                            .map_err(|error| error.to_string())?,
                                    );
                                }
                                clipboard
                                    .as_mut()
                                    .expect("native clipboard initialized")
                                    .set_text(text)
                                    .map_err(|error| error.to_string())
                            })
                            .map_err(TraceCopyFailure::Clipboard)
                        });
                    let _ = event_tx.send(Incoming::TraceCopy(blob_id, result));
                    waker();
                    continue;
                }
                Work::Detach(session) => {
                    let _ = client.detach(session);
                    continue;
                }
                Work::Reconnect => {
                    let _ = client.reconnect();
                    continue;
                }
            };
            let _ = event_tx.send(Incoming::Reply(context, payload));
            waker();
        }
    });
}
fn call_rpc(client: &Client, method: &str, params: Value) -> Result<ClientReply, WorkFailure> {
    client
        .call(method, params, Duration::from_secs(30))
        .map_err(WorkFailure::from)
}

// A workflow may release a successful frame only after its actual worker
// consumer has reduced it to scalar/resource state. RPC errors are never
// flattened here: their original envelope reaches the UI's apply closure.
fn consume_call<T>(
    client: &Client,
    method: &'static str,
    params: Value,
    consume: impl FnOnce(Value) -> Result<T, String>,
) -> Result<T, WorkFailure> {
    let reply = call_rpc(client, method, params)?;
    if reply.result().is_err() {
        return Err(WorkFailure::Rpc { method, reply });
    }
    let mut consumed = None;
    let current = reply.apply(|result| {
        let value = result.expect("the immutable reply was inspected as successful");
        consumed = Some(consume(value).map_err(WorkFailure::Local));
    });
    if !current {
        return Err(WorkFailure::Stale);
    }
    consumed.expect("a current reply invokes its consumer exactly once")
}

fn upload(client: &Client, paths: Vec<PathBuf>) -> Result<Vec<UploadedAttachment>, WorkFailure> {
    let mut attachments = Vec::with_capacity(paths.len());
    let mut buffer = vec![0u8; 192 * 1024];
    for path in paths {
        let mut file = std::fs::File::open(&path).map_err(|e| e.to_string())?;
        let size = file.metadata().map_err(|e| e.to_string())?.len();
        let mut hash = Sha256::new();
        loop {
            let count = file.read(&mut buffer).map_err(|e| e.to_string())?;
            if count == 0 {
                break;
            }
            hash.update(&buffer[..count]);
        }
        file.seek(SeekFrom::Start(0)).map_err(|e| e.to_string())?;
        let mime = match path.extension().and_then(|s| s.to_str()).unwrap_or("") {
            "png" => "image/png",
            "jpg" | "jpeg" => "image/jpeg",
            "webp" => "image/webp",
            _ => "application/octet-stream",
        };
        let name = path.file_name().and_then(|s| s.to_str());
        let blob_id = consume_call(
            client,
            "_reirin/blob/put",
            json!({"mime_type":mime,"name":name,"size":size,"sha256":format!("{:x}",hash.finalize())}),
            |value| {
                value["blob_id"]
                    .as_str()
                    .map(str::to_owned)
                    .ok_or_else(|| "blob/put: missing blob_id".into())
            },
        )?;
        let mut offset = 0u64;
        loop {
            let count = file.read(&mut buffer).map_err(|e| e.to_string())?;
            if count == 0 {
                break;
            }
            consume_call(
                client,
                "_reirin/blob/chunk",
                json!({
                    "blob_id":blob_id,"offset":offset,"data_b64":base64::engine::general_purpose::STANDARD.encode(&buffer[..count])
                }),
                |_| Ok(()),
            )?;
            offset += count as u64;
        }
        attachments.push(UploadedAttachment {
            blob_id,
            mime_type: mime.into(),
            name: name.map(str::to_owned),
            size,
        });
    }
    Ok(attachments)
}

fn upload_bytes(
    client: &Client,
    session: &str,
    name: &str,
    mime: &str,
    bytes: &[u8],
) -> Result<Vec<UploadedAttachment>, WorkFailure> {
    let blob_id = consume_call(
        client,
        "_reirin/blob/put",
        json!({"mime_type":mime,"name":name,"size":bytes.len(),"sha256":format!("{:x}",Sha256::digest(bytes))}),
        |value| {
            value["blob_id"]
                .as_str()
                .map(str::to_owned)
                .ok_or_else(|| "blob/put: missing blob_id".into())
        },
    )?;
    for (index, chunk) in bytes.chunks(192 * 1024).enumerate() {
        consume_call(
            client,
            "_reirin/blob/chunk",
            json!({
                "blob_id":blob_id,"offset":index*192*1024,"data_b64":base64::engine::general_purpose::STANDARD.encode(chunk)
            }),
            |_| Ok(()),
        )?;
    }
    consume_call(
        client,
        "_reirin/clipboard/image",
        json!({"session_id":session,"blob_id":blob_id}),
        |_| Ok(()),
    )?;
    Ok(vec![UploadedAttachment {
        blob_id,
        mime_type: mime.into(),
        name: Some(name.into()),
        size: bytes.len() as u64,
    }])
}

// A successful one-byte probe proves availability, including an empty blob.
// The response is consumed here inside ClientReply::apply, never queued raw.
fn blob_available(value: Value) -> Result<(), String> {
    value["data_b64"]
        .as_str()
        .ok_or("blob/get: missing data_b64")?;
    value["eof"].as_bool().ok_or("blob/get: missing eof")?;
    Ok(())
}

fn decode_blob_chunk(bytes: &mut Vec<u8>, value: Value) -> Result<bool, String> {
    let data = value["data_b64"]
        .as_str()
        .ok_or("blob/get: missing data_b64")?;
    let eof = value["eof"].as_bool().ok_or("blob/get: missing eof")?;
    let before = bytes.len();
    if !data.len().is_multiple_of(4) {
        return Err("blob/get: invalid base64 length".into());
    }
    let padding = data
        .as_bytes()
        .iter()
        .rev()
        .take(2)
        .take_while(|byte| **byte == b'=')
        .count();
    let decoded_len = (data.len() / 4).saturating_mul(3).saturating_sub(padding);
    if before.saturating_add(decoded_len) > MAX_BLOB_DOWNLOAD_BYTES {
        return Err(format!(
            "blob/get: exceeds {} MiB limit",
            MAX_BLOB_DOWNLOAD_BYTES / (1024 * 1024)
        ));
    }
    // Actual resource application, not an unbudgeted raw-payload
    // queue. Applied blob/cache memory has its own lifetime and is
    // not part of the client's pending encoded-frame byte cap.
    base64::engine::general_purpose::STANDARD
        .decode_vec(data, bytes)
        .map_err(|error| error.to_string())?;
    if bytes.len() == before && !eof {
        return Err("blob/get: empty non-final chunk".into());
    }
    Ok(eof)
}

fn download_blob(client: &Client, id: &str) -> Result<Vec<u8>, WorkFailure> {
    let mut bytes = Vec::new();
    loop {
        let eof = consume_call(
            client,
            "_reirin/blob/get",
            json!({"blob_id":id,"offset":bytes.len(),"length":192 * 1024}),
            |value| decode_blob_chunk(&mut bytes, value),
        )?;
        if eof {
            return Ok(bytes);
        }
    }
}
// The downloaded resource is already applied state. Reject invalid UTF-8 rather
// than changing the report bytes with a lossy conversion; inject only the native
// clipboard boundary so tests never need or mutate a desktop clipboard.
fn copy_trace_bytes(
    bytes: Vec<u8>,
    copy: impl FnOnce(String) -> Result<(), String>,
) -> Result<(), String> {
    let text = String::from_utf8(bytes).map_err(|error| error.to_string())?;
    copy(text)
}

/// How long an automatic retry stays out of the status line: most settle well within it.
const RETRY_QUIET: Duration = Duration::from_secs(5);
pub fn poll(state: &mut State, time: f64, tx: &mut Tx) -> bool {
    // Fixture frames use only Rune's deterministic clock. A real daemon is asynchronous,
    // so live headless input is paced to that same clock instead of racing socket I/O.
    if let Some(start) = state.live_started {
        let deadline = start + Duration::from_secs_f64(time.max(0.0));
        if let Some(wait) = deadline.checked_duration_since(Instant::now()) {
            std::thread::sleep(wait);
        }
    }
    let mut changed = false;
    if let Some(guard) = state.wayland_drop.as_mut() {
        if let Err(error) = guard.dispatch_pending() {
            state.error = Some(error.to_string());
            changed = true;
        }
        tx.wake_after(Duration::from_millis(16));
    }
    let events: Vec<_> = state
        .rx
        .as_ref()
        .map(|rx| rx.try_iter().collect())
        .unwrap_or_default();
    for event in events {
        changed = true;
        match event {
            Incoming::Client(delivery) => {
                if !delivery.apply(|event| state.event(event, tx)) {
                    state.in_flight.clear();
                    state.crew_refresh_in_flight = false;
                    state.pending_submit = None;
                }
            }
            Incoming::Reply(context, payload) => state.incoming_reply(context, payload, tx),
            Incoming::Blob(id, result) => {
                state.pending_blobs.remove(&id);
                match result {
                    Ok((image, encoded_bytes)) => {
                        state.blob_failures.remove(&id);
                        state.insert_blob_image(id, image, encoded_bytes);
                    }
                    Err(failure) => state.incoming_blob_failure(id, failure),
                }
            }
            Incoming::VisualScene(id, result) => {
                state.pending_blobs.remove(&id);
                match result {
                    Ok(scene) => {
                        state.blob_failures.remove(&id);
                        state.insert_visual_scene(id, scene);
                        // Its images, inputs, sources and diffs come with it.
                        state.prepare_fields();
                    }
                    Err(failure) => state.incoming_blob_failure(id, failure),
                }
            }
            Incoming::BlobChecked(id, result) => {
                state.pending_blobs.remove(&id);
                match result {
                    Ok(()) => {
                        state.blob_failures.remove(&id);
                        if state.checked_blobs.len() >= MAX_CHECKED_BLOBS
                            && !state.checked_blobs.contains(&id)
                        {
                            let referenced = state.retained_blob_ids();
                            state
                                .checked_blobs
                                .retain(|existing| referenced.contains(existing));
                            while state.checked_blobs.len() >= MAX_CHECKED_BLOBS {
                                let Some(victim) = state.checked_blobs.iter().next().cloned()
                                else {
                                    break;
                                };
                                state.checked_blobs.remove(&victim);
                            }
                        }
                        state.checked_blobs.insert(id);
                    }
                    Err(failure) => state.incoming_blob_failure(id, failure),
                }
            }
            Incoming::TraceCopy(blob_id, result) => state.incoming_trace_copy(blob_id, result),
            Incoming::TunnelChecked(result) => {
                if let Some(target) = window_machine() {
                    state.tunnel_closed(&target, result);
                }
            }
        }
    }
    state.blob_images.retain(|id, image| {
        if let Some(error) = image.error() {
            let detail = error.to_string();
            state.pending_blobs.remove(id);
            state.checked_blobs.remove(id);
            state.blob_image_bytes.remove(id);
            state.blob_image_lru.retain(|entry| entry != id);
            state.error = Some(crate::i18n::trf(
                &state.locale,
                "app.invalid_blob",
                &[("detail", &detail)],
            ));
            state.error_code = None;
            state.error_method = Some("_reirin/blob/get".into());
            state.blob_failures.insert(id.clone(), detail);
            changed = true;
            false
        } else {
            true
        }
    });
    trim_btree_map(&mut state.blob_failures, MAX_BLOB_FAILURES);
    state.refresh_blob_image_sizes();
    if !state.snapshot().is_null()
        && state.uploads_in_flight == 0
        && let Some(mode) = state.pending_submit.take()
    {
        state.dispatch(Action::Submit(mode), tx);
        changed = true;
    }
    if state.draft_due.is_some_and(|due| Instant::now() >= due) {
        state.flush_draft();
        changed = true;
    }
    if let Some(due) = state.draft_due {
        tx.wake_after(due.saturating_duration_since(Instant::now()));
    }
    changed |= state.poll_completion_at(Instant::now(), tx);
    changed |= state.poll_explorer(tx);
    if let Some(title) = state.snapshot()["session"]["title"].as_str() {
        tx.set_title(format!("{title} · Reirin"));
    }
    if state.surface == "whiteboard" {
        changed |= state.whiteboard.tick(Instant::now(), tx);
    }
    if state.surface == "crew" && !state.demo {
        let due = *state
            .crew_refresh_due
            .get_or_insert_with(|| Instant::now() + Duration::from_secs(1));
        if !state.crew_refresh_in_flight {
            if Instant::now() >= due {
                let offset = state
                    .fields
                    .get("crew:cemetery_offset")
                    .and_then(|field| field.text.parse::<u64>().ok())
                    .unwrap_or(0);
                state.request("_reirin/crew/get", json!({"session_id":state.active,
                    "workspace_root":state.snapshot()["session"]["workspace_root"],"cemetery_offset":offset,"cemetery_limit":64}));
            }
            tx.wake_after(
                state
                    .crew_refresh_due
                    .unwrap_or(due)
                    .saturating_duration_since(Instant::now()),
            );
        }
    } else {
        state.crew_refresh_due = None;
    }
    // The controller holds only derived cues. Commit audio after the complete
    // incoming/presentation batch; fixture and render-only runs never touch OS audio.
    if let Err(error) = state.sound.flush(state.demo || rune::is_headless()) {
        state.error = Some(crate::i18n::trf(
            &state.locale,
            "status.sound_error",
            &[("detail", &error.to_string())],
        ));
        state.error_code = None;
        state.error_method = None;
        changed = true;
    }
    if state.error.is_none() {
        state.error_code = None;
        state.error_method = None;
    }
    changed |= state.poll_full_access_warning_at(Instant::now(), tx);
    let recovery = &state.snapshot()["status"]["route_recovery"];
    let publication = crate::recovery::publication(recovery);
    let retrying = matches!(
        recovery["kind"].as_str(),
        Some("auto_retry" | "manual_retry_without_fast")
    );
    let (ticked, wake) =
        crate::recovery::poll(&mut state.recovery_countdown, publication, Instant::now());
    changed |= ticked;
    if let Some(wake) = wake {
        tx.wake_after(wake);
    }
    // A retry that settles within a few seconds is invisible; a lasting one is news.
    let now = Instant::now();
    let since = *state.retry_since.get_or_insert(now);
    if !retrying {
        state.retry_since = None;
    }
    let visible = retrying && now.duration_since(since) >= RETRY_QUIET;
    if retrying && !visible {
        tx.wake_after(RETRY_QUIET - now.duration_since(since));
    }
    changed |= std::mem::replace(&mut state.retry_visible, visible) != visible;
    changed
}
fn copy_transcript_text(snapshot: &Value) -> String {
    snapshot["blocks"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(crate::views::transcript::block_text)
        .filter(|text| !text.trim().is_empty())
        .collect::<Vec<_>>()
        .join("\n\n")
}

fn has_blocking_overlay(state: &State) -> bool {
    state.full_access_warning_visible()
        || state.shell.drawer_open()
        || state
            .selected
            .get("ui:dialog")
            .is_some_and(|values| !values.is_empty())
        || state
            .selected
            .get("ui:popover")
            .is_some_and(|values| !values.is_empty())
        || state
            .selected
            .get("ui:menu")
            .is_some_and(|values| !values.is_empty())
        || state
            .selected
            .get("sidebar:menu")
            .is_some_and(|values| !values.is_empty())
        || (state
            .selected
            .get("ui:renaming")
            .is_some_and(|values| !values.is_empty())
            && state
                .fields
                .get("session:title")
                .is_some_and(|edit| edit.focused))
        || state.expanded.contains(crate::views::update::MENU)
        || state.expanded.contains("inspector:more")
        || state.expanded.iter().any(|key| {
            key.starts_with("mcp-menu:")
                || key.starts_with("provider-menu:")
                || key.starts_with("remote-menu:")
        })
        || state.snapshot()["interactions"]
            .as_array()
            .into_iter()
            .flatten()
            .any(crate::interactions::app_scoped)
}

fn field_non_empty(state: &State, key: &str) -> bool {
    state
        .fields
        .get(key)
        .is_some_and(|edit| !edit.text.is_empty())
}

/// Escape on a sub-page clears local controls (dropdown, sub-form, search) before leaving for
/// `"transcript"`.
fn subpage_escape(state: &mut State, tx: &mut Tx) -> bool {
    if state.surface == "settings" {
        if field_non_empty(state, "settings:shortcut_recording") {
            state.dispatch(
                Action::SetField {
                    key: "settings:shortcut_recording".into(),
                    text: String::new(),
                },
                tx,
            );
            return true;
        }
        if field_non_empty(state, "settings:open") {
            state.dispatch(
                Action::SetField {
                    key: "settings:open".into(),
                    text: String::new(),
                },
                tx,
            );
            return true;
        }
        if field_non_empty(state, "settings:provider_form") {
            crate::views::close_provider_form(state);
            for (key, edit) in &mut state.fields {
                if key.starts_with("provider:") {
                    edit.focused = false;
                }
            }
            return true;
        }
    }
    if state.surface == "mcp" {
        if field_non_empty(state, "mcp:confirm") {
            return false;
        }
        if field_non_empty(state, "mcp:form") {
            state.fields.remove("mcp:form");
            state.fields.remove("mcp:tried");
            for (key, edit) in &mut state.fields {
                if key.starts_with("mcp:") {
                    edit.focused = false;
                }
            }
            return true;
        }
    }
    if state.surface == "remote" && field_non_empty(state, "ui:remote_forget") {
        state.dispatch(
            Action::SetField {
                key: "ui:remote_forget".into(),
                text: String::new(),
            },
            tx,
        );
        return true;
    }
    if !state.search.text.is_empty() {
        state.search.clear();
        return true;
    }
    if state.fields.values().any(|field| field.focused) {
        return false;
    }
    state.dispatch(Action::Surface("transcript".into()), tx);
    true
}

pub fn on_key(state: &mut State, key: &KeyEvent, tx: &mut Tx) -> bool {
    if state.composer.preedit.is_some()
        || state.search.preedit.is_some()
        || state.fields.values().any(|field| field.preedit.is_some())
    {
        return false;
    }
    let shortcut = |letter: char| {
        !key.mods.alt
            && (!key.mods.logo || cfg!(target_os = "macos"))
            && (key.is_command(letter)
                || (key.mods.ctrl
                    && !key.mods.cmd
                    && matches!(&key.key, Key::Text(text) if text.len() == 1 && text.as_bytes()[0].eq_ignore_ascii_case(&(letter as u8)))))
    };
    // Cmd/Ctrl+K opens the action palette anywhere and closes it again; while it is open
    // its own fields take every other key.
    if !key.mods.shift && shortcut('k') {
        if state.palette.is_some() {
            crate::views::palette::close(state);
        } else {
            crate::views::palette::open(state, tx, false);
        }
        return true;
    }
    if state.palette.is_some() {
        return false;
    }
    // Image lightbox owns Escape above the full-screen visual canvas.
    if state.image_lightbox.is_some() {
        if key.key == Key::Escape {
            state.last_escape = None;
            state.dispatch(Action::CloseImageLightbox, tx);
            return true;
        }
        return false;
    }
    // The full-screen visual owns Escape: it closes the canvas, never the running turn.
    if state.fullscreen_visual_id.is_some() {
        if key.key == Key::Escape {
            state.last_escape = None;
            state.dispatch(Action::CloseFullscreenVisual, tx);
            return true;
        }
        return false;
    }
    if has_blocking_overlay(state) {
        return false;
    }
    // `/` typed first into the empty composer opens the palette instead; what follows becomes
    // its query, and the palette can still send the literal text as a message.
    if state.composer.focused
        && state.surface == "transcript"
        && matches!(&key.key, Key::Text(text) if text == "/")
        && !key.mods.cmd
        && !key.mods.ctrl
        && !key.mods.alt
        && state.composer.text.is_empty()
    {
        crate::views::palette::open(state, tx, true);
        return true;
    }
    if state.surface == "crew" {
        return crate::views::crew::on_key(state, key, tx);
    }
    if state.surface == "whiteboard" && crate::views::whiteboard::on_key(state, key, tx) {
        return true;
    }
    let plain =
        !key.mods.cmd && !key.mods.ctrl && !key.mods.alt && !key.mods.logo && !key.mods.shift;
    if state.surface != "transcript" && plain && key.key == Key::Escape {
        return subpage_escape(state, tx);
    }
    let other_editor = state.search.focused || state.fields.values().any(|field| field.focused);
    if other_editor {
        return false;
    }
    if shortcut('n') {
        state.dispatch(
            if key.mods.shift {
                Action::NewWindow
            } else {
                Action::Create
            },
            tx,
        );
        return true;
    }
    if state.surface != "transcript" {
        if !key.mods.shift && shortcut('o') && state.surface == "detail" {
            state.dispatch(Action::Surface("transcript".into()), tx);
            return true;
        }
        if !key.mods.shift && shortcut('g') && state.surface == "progress" {
            state.dispatch(Action::Surface("transcript".into()), tx);
            return true;
        }
        return false;
    }
    if key.key != Key::Escape {
        state.last_escape = None;
    }
    let running = state.snapshot()["session"]["running"] == true;
    if state.composer.focused && plain {
        let count = state.completions["items"].as_array().map_or(0, Vec::len);
        let loading = state.completions["loading"].as_bool().unwrap_or(false);
        let stale = state.completions["stale"].as_bool().unwrap_or(false);
        if ((count == 0 && loading) || stale) && (key.key == Key::Tab || key.key == Key::Enter) {
            return true;
        }
        if key.key == Key::Escape && (count > 0 || state.completion_query.is_some()) {
            state.clear_completions();
            state.last_escape = None;
            return true;
        }
        if count > 0 {
            match key.key {
                Key::Up => {
                    state.dispatch(Action::MoveCompletion(-1), tx);
                    return true;
                }
                Key::Down => {
                    state.dispatch(Action::MoveCompletion(1), tx);
                    return true;
                }
                Key::Tab | Key::Enter => {
                    if let Some(insert) = state.completions["items"]
                        [state.completion_index.min(count - 1)]["insert"]
                        .as_str()
                        .map(str::to_owned)
                    {
                        state.dispatch(Action::PickCompletion(insert), tx);
                        return true;
                    }
                }
                _ => (),
            }
        }
        let has_suggestion = state.composer.text.is_empty()
            && state.attachments().next().is_none()
            && state.uploads_in_flight == 0
            && state
                .active
                .as_ref()
                .and_then(|id| state.sessions.get(id))
                .and_then(|store| store.suggestion.as_ref())
                .is_some_and(|text| !text.is_empty());
        if has_suggestion && matches!(key.key, Key::Tab | Key::Right | Key::Enter) {
            state.dispatch(Action::AcceptSuggestion, tx);
            if key.key == Key::Enter {
                state.dispatch(Action::Submit(if running { "steer" } else { "prompt" }), tx);
            }
            return true;
        }
    }
    let action = if state.composer.focused && !key.mods.shift && shortcut('q') && running {
        Some(Action::Submit("follow_up"))
    } else if state.composer.focused && !key.mods.shift && shortcut('b') && running {
        Some(Action::Submit("background"))
    } else if state.composer.focused && !key.mods.shift && shortcut('r') {
        Some(Action::Request {
            method: "_reirin/suggest".into(),
            params: state.session_params(),
        })
    } else if !key.mods.shift && shortcut('o') {
        Some(Action::Surface("detail".into()))
    } else if !key.mods.shift && shortcut('g') {
        Some(Action::Surface("progress".into()))
    } else if plain && key.key == Key::Escape {
        if running
            && state
                .last_escape
                .is_some_and(|time| time.elapsed() < Duration::from_millis(600))
        {
            state.last_escape = None;
            Some(Action::Request {
                method: "_reirin/turn/cancel".into(),
                params: state.session_params(),
            })
        } else {
            state.last_escape = Some(Instant::now());
            return true;
        }
    } else if state.composer.focused
        && plain
        && key.key == Key::Up
        && !state.history.is_empty()
        && (state.composer.text.is_empty()
            || state
                .history
                .get(state.history_index)
                .is_some_and(|text| *text == state.composer.text))
    {
        state.history_index = state.history_index.saturating_sub(1);
        state
            .composer
            .replace_text(&state.history[state.history_index]);
        Some(Action::DraftChanged)
    } else if state.composer.focused
        && plain
        && key.key == Key::Down
        && state
            .history
            .get(state.history_index)
            .is_some_and(|text| *text == state.composer.text)
    {
        state.history_index = (state.history_index + 1).min(state.history.len());
        state.composer.replace_text(
            state
                .history
                .get(state.history_index)
                .cloned()
                .unwrap_or_default(),
        );
        Some(Action::DraftChanged)
    } else {
        None
    };
    if let Some(action) = action {
        state.dispatch(action, tx);
        true
    } else {
        false
    }
}

/// A test stand-in for the daemon worker that records what views send it.
#[cfg(test)]
pub(crate) struct TestWorker(Receiver<Work>);

#[cfg(test)]
impl TestWorker {
    /// Route `state`'s requests to a new test worker instead of a daemon connection.
    pub(crate) fn attach(state: &mut State) -> TestWorker {
        let (sender, receiver) = mpsc::channel();
        state.tx = Some(sender);
        TestWorker(receiver)
    }

    /// Whether nothing was sent since the last call.
    pub(crate) fn idle(&self) -> bool {
        self.0.try_recv().is_err()
    }

    /// The single request sent since the last call, as `(method, params)`.
    pub(crate) fn take_request(&self) -> (String, Value) {
        let Ok(Work::Request(method, params)) = self.0.try_recv() else {
            panic!("expected one worker request");
        };
        assert!(
            self.0.try_recv().is_err(),
            "expected exactly one worker request"
        );
        (method, params)
    }
}

#[cfg(test)]
mod full_access_warning_tests {
    use super::*;

    fn state() -> (State, Receiver<Work>) {
        let (sender, receiver) = mpsc::channel();
        let mut state = State {
            active: Some("warning-session".into()),
            tx: Some(sender),
            ..State::default()
        };
        let mut store = SessionStore::default();
        store.snapshot = Some(
            json!({"config":{"permission_mode":"full-access","full_access_acknowledged":false}}),
        );
        state.sessions.insert("warning-session".into(), store);
        (state, receiver)
    }

    fn acknowledge_elsewhere(state: &mut State) {
        state
            .sessions
            .get_mut("warning-session")
            .unwrap()
            .snapshot
            .as_mut()
            .unwrap()["config"]["full_access_acknowledged"] = json!(true);
    }

    fn take_ack(receiver: &Receiver<Work>) {
        let Work::Request(method, params) = receiver.try_recv().expect("one acknowledgement")
        else {
            panic!("unexpected worker operation");
        };
        assert_eq!(method, "_reirin/permissions/acknowledge_full_access");
        assert_eq!(params, json!({}));
        assert!(receiver.try_recv().is_err());
    }

    #[test]
    fn warning_does_not_acknowledge_before_a_committed_warning_frame() {
        let (mut state, receiver) = state();
        let now = Instant::now();
        let attempted = AtomicBool::new(false);
        let mut tx = Tx::default();
        assert!(state.full_access_warning_visible_at(now));
        assert!(!state.poll_full_access_warning_at(now + Duration::from_secs(60), &mut tx));
        assert!(!state.full_access_frame_drawn_at(false, now, &mut tx, &attempted));
        assert!(!attempted.load(Ordering::Acquire));
        assert!(receiver.try_recv().is_err());
        assert!(state.full_access_frame_drawn_at(
            true,
            now + Duration::from_secs(60),
            &mut tx,
            &attempted
        ));
        take_ack(&receiver);
        assert!(!state.full_access_frame_drawn_at(
            true,
            now + Duration::from_secs(61),
            &mut tx,
            &attempted
        ));
        assert!(receiver.try_recv().is_err());
    }

    #[test]
    fn warning_pause_and_resume_count_only_visible_time() {
        let (mut state, receiver) = state();
        let now = Instant::now();
        let attempted = AtomicBool::new(false);
        let mut tx = Tx::default();
        assert!(state.full_access_frame_drawn_at(true, now, &mut tx, &attempted));
        take_ack(&receiver);
        assert!(state.full_access_pause_at(now + Duration::from_millis(1250)));
        assert!(!state.full_access_pause_at(now + Duration::from_secs(1)));
        let resumed = now + Duration::from_secs(3600);
        assert!(state.full_access_warning_visible_at(resumed));
        assert!(!state.poll_full_access_warning_at(resumed, &mut tx));
        assert!(state.full_access_frame_drawn_at(true, resumed, &mut tx, &attempted));
        assert!(state.full_access_warning_visible_at(resumed + Duration::from_millis(2749)));
        assert!(state.poll_full_access_warning_at(resumed + Duration::from_millis(2750), &mut tx));
        assert!(!state.full_access_warning_visible_at(resumed + Duration::from_millis(2750)));
        assert!(receiver.try_recv().is_err());
    }

    #[test]
    fn closing_and_reopening_the_same_visible_warning_resumes_its_clock() {
        let (mut state, receiver) = state();
        let now = Instant::now();
        let attempted = AtomicBool::new(false);
        let mut tx = Tx::default();
        let rendered_warning = true;
        assert!(state.full_access_needs_visible_frame_at(now));
        assert!(state.full_access_frame_drawn_at(rendered_warning, now, &mut tx, &attempted));
        take_ack(&receiver);
        assert!(!state.full_access_needs_visible_frame_at(now));
        acknowledge_elsewhere(&mut state);
        assert!(state.full_access_pause_at(now + Duration::from_millis(1000)));
        let reopened = now + Duration::from_secs(3600);
        // The native window's last rendered visibility flag is still true on reopen.
        assert!(state.full_access_warning_visible_at(reopened));
        assert!(state.full_access_needs_visible_frame_at(reopened));
        assert!(state.full_access_frame_drawn_at(rendered_warning, reopened, &mut tx, &attempted));
        assert!(!state.full_access_needs_visible_frame_at(reopened));
        assert!(state.full_access_warning_visible_at(reopened + Duration::from_millis(2999)));
        assert!(state.poll_full_access_warning_at(reopened + Duration::from_millis(3000), &mut tx));
        assert!(!state.full_access_needs_visible_frame_at(reopened + Duration::from_millis(3000)));
        assert!(receiver.try_recv().is_err());
    }

    #[test]
    fn warning_expiry_requests_a_commit_and_cannot_restart() {
        let (mut state, receiver) = state();
        let now = Instant::now();
        let attempted = AtomicBool::new(false);
        let mut tx = Tx::default();
        assert!(state.full_access_frame_drawn_at(true, now, &mut tx, &attempted));
        take_ack(&receiver);
        assert!(!state.poll_full_access_warning_at(now + Duration::from_millis(3999), &mut tx));
        assert!(state.full_access_warning_visible_at(now + Duration::from_millis(3999)));
        assert!(state.poll_full_access_warning_at(now + FULL_ACCESS_WARNING_DURATION, &mut tx));
        assert!(!state.full_access_warning_visible_at(now + FULL_ACCESS_WARNING_DURATION));
        assert!(!state.poll_full_access_warning_at(now + Duration::from_secs(5), &mut tx));
        assert!(!state.full_access_frame_drawn_at(
            true,
            now + Duration::from_secs(5),
            &mut tx,
            &attempted
        ));
        assert!(receiver.try_recv().is_err());
    }

    #[test]
    fn failed_acknowledgement_is_local_and_attempted_once_per_process() {
        let (mut owner, receiver) = state();
        let now = Instant::now();
        let attempted = AtomicBool::new(false);
        let mut tx = Tx::default();
        assert!(owner.full_access_frame_drawn_at(true, now, &mut tx, &attempted));
        take_ack(&receiver);
        owner.reply(
            "_reirin/permissions/acknowledge_full_access",
            Ok(json!({"acknowledged":false,"message":"profile write failed"})),
            &mut tx,
        );
        assert_eq!(owner.error.as_deref(), Some("profile write failed"));
        assert!(owner.full_access_warning_visible_at(now + Duration::from_secs(1)));
        assert!(owner.full_access_pause_at(now + Duration::from_secs(1)));
        assert!(owner.full_access_frame_drawn_at(
            true,
            now + Duration::from_secs(30),
            &mut tx,
            &attempted
        ));
        assert!(receiver.try_recv().is_err());
        let (mut other_window, other_receiver) = state();
        assert!(other_window.full_access_frame_drawn_at(true, now, &mut tx, &attempted));
        assert!(other_receiver.try_recv().is_err());
    }

    #[test]
    fn profile_acknowledgement_hides_unstarted_windows_but_not_the_owning_warning() {
        let (mut owner, receiver) = state();
        let (mut other_window, other_receiver) = state();
        let now = Instant::now();
        let attempted = AtomicBool::new(false);
        let mut tx = Tx::default();
        assert!(owner.full_access_frame_drawn_at(true, now, &mut tx, &attempted));
        take_ack(&receiver);
        assert!(other_window.full_access_warning_visible_at(now));
        acknowledge_elsewhere(&mut owner);
        acknowledge_elsewhere(&mut other_window);
        assert!(owner.full_access_warning_visible_at(now + Duration::from_millis(3999)));
        assert!(!other_window.full_access_warning_visible_at(now));
        assert!(!other_window.full_access_frame_drawn_at(true, now, &mut tx, &attempted));
        assert!(other_receiver.try_recv().is_err());
        assert!(owner.poll_full_access_warning_at(now + FULL_ACCESS_WARNING_DURATION, &mut tx));
        assert!(!owner.full_access_warning_visible_at(now + FULL_ACCESS_WARNING_DURATION));
    }
}

#[cfg(test)]
mod draft_sync_tests {
    use super::*;

    #[test]
    fn remote_changed_carries_the_account_state_with_the_machines() {
        let (mut state, _) = attached("", 1);
        let mut tx = Tx::default();
        let changed = json!({"seq":1,"type":"remote_changed","machines":[],"signed_in":false,
            "remote_access":true,"access_state":"signed_out"});
        state.event(
            ClientEvent::Notification {
                method: "_reirin/daemon/event".into(),
                params: changed,
            },
            &mut tx,
        );
        assert_eq!(
            state.remote,
            json!({"signed_in":false,"remote_access":true,"access_state":"signed_out"})
        );
        let machine = json!({"machine_id":"m","name":"Build","platform":"linux","online":true,
            "this_machine":false});
        let listed = json!({"machines":[machine.clone()],"signed_in":true,
            "remote_access":false,"access_state":"disabled"});
        state.reply("_reirin/remote/machines", Ok(listed), &mut tx);
        assert_eq!(state.daemon.machines, vec![machine]);
        assert_eq!(state.remote["access_state"], "disabled");
    }

    #[test]
    fn a_closed_tunnel_names_its_cause_from_the_local_account_list() {
        let cause = |access: &str, online: Option<bool>| {
            let mut state = State::default();
            let machine = |online| {
                json!({"machine_id":"t","name":"T","platform":"linux","online":online,
                    "this_machine":false})
            };
            let machines: Vec<Value> = online.map(machine).into_iter().collect();
            let listed = json!({"machines":machines,"access_state":access});
            state.tunnel_closed("t", Ok(listed));
            state.error_code
        };
        assert_eq!(
            cause("forgotten", Some(true)).as_deref(),
            Some("remote_forgotten")
        );
        assert_eq!(
            cause("signed_out", None).as_deref(),
            Some("remote_signed_out")
        );
        assert_eq!(
            cause("enabled", Some(false)).as_deref(),
            Some("remote_offline")
        );
        assert_eq!(cause("enabled", None).as_deref(), Some("remote_offline"));
        // Target still online and this machine still listed: a transient drop.
        assert_eq!(cause("enabled", Some(true)), None);
        assert_eq!(cause("disabled", Some(true)), None);
    }

    fn rpc_error(code: &str, data: Value) -> reirin_protocol::RpcError {
        let mut data = data;
        data["code"] = json!(code);
        reirin_protocol::RpcError {
            code: -32000,
            message: code.into(),
            data: Some(data),
        }
    }

    /// An attached session with daemon draft `text` at `revision`, as connection 7.
    fn attached(text: &str, revision: u64) -> (State, Receiver<Work>) {
        let (sender, receiver) = mpsc::channel();
        let mut state = State {
            tx: Some(sender),
            connection_id: Some(7),
            ..State::default()
        };
        let mut store = SessionStore::default();
        store
            .apply_snapshot(json!({
                "session": {"session_id": "s", "title": "S", "workspace_root": "/tmp",
                    "created_at_ms": 1, "updated_at_ms": 1, "running": false,
                    "background_turns": 0, "attention": 0, "model": "m", "attached_clients": 1,
                    "history_len": 0},
                "seq": 1, "blocks": [],
                "draft": {"revision": revision, "text": text, "attachments": [], "skills": []},
                "interactions": [], "status": {"phase": "idle", "label": "Idle"},
                "progress": {"nodes": []}, "activity": [], "children": [], "background": [],
                "usage": {},
                "config": {"model": "m", "provider": "p", "fast_mode": false,
                    "permission_mode": "default", "full_access_acknowledged": false,
                    "notifications": {"turn_end": false, "attention_required": false, "max": false},
                    "workspaces": ["/tmp"]}
            }))
            .unwrap();
        state.sessions.insert("s".into(), store);
        state.active = Some("s".into());
        state.composer.replace_text(text);
        state.draft_base = text.into();
        (state, receiver)
    }

    fn draft_event(state: &mut State, revision: u64, text: &str, origin: u64) {
        let seq = state.snapshot()["seq"].as_u64().unwrap() + 1;
        state.event(
            ClientEvent::Notification {
                method: "_reirin/session/event".into(),
                params: json!({"session_id":"s","seq":seq,"type":"draft","origin_connection_id":origin,
                    "draft":{"revision":revision,"text":text,"attachments":[],"skills":[]}}),
            },
            &mut Tx::default(),
        );
    }

    fn sent_submit(receiver: &Receiver<Work>) -> Value {
        let Ok(Work::Submit { draft, .. }) = receiver.try_recv() else {
            panic!("expected a submit");
        };
        draft
    }

    fn sent_update(receiver: &Receiver<Work>) -> Value {
        let Ok(Work::Request(method, params)) = receiver.try_recv() else {
            panic!("expected a request");
        };
        assert_eq!(method, "_reirin/draft/update");
        params
    }

    #[test]
    fn cancel_reply_preserves_text_typed_before_queueing_a_follow_up() {
        for event_first in [false, true] {
            let (mut state, receiver) = attached("", 3);
            let mut tx = Tx::default();
            let snapshot = state
                .sessions
                .get_mut("s")
                .unwrap()
                .snapshot
                .as_mut()
                .unwrap();
            snapshot["session"]["running"] = json!(true);
            state.dispatch(
                Action::Request {
                    method: "_reirin/turn/cancel".into(),
                    params: state.session_params(),
                },
                &mut tx,
            );
            assert!(
                matches!(receiver.try_recv(), Ok(Work::Request(method, _)) if method == "_reirin/turn/cancel")
            );
            state.composer.replace_text("queued one");
            state.dispatch(Action::DraftChanged, &mut tx);
            if event_first {
                draft_event(&mut state, 4, "interrupted prompt", 7);
            }
            state.reply(
                "_reirin/turn/cancel",
                Ok(json!({"__client_session_id":"s", "restored_draft": {
                    "revision":4,"text":"interrupted prompt","attachments":[],"skills":[]
                }})),
                &mut tx,
            );
            state.dispatch(Action::Submit("follow_up"), &mut tx);
            let draft = sent_submit(&receiver);
            let text = draft["text"].as_str().unwrap();
            assert_eq!(text.matches("queued one").count(), 1, "{text}");
            assert_eq!(text.matches("interrupted prompt").count(), 1, "{text}");
            assert_eq!(draft["base_revision"], 4);
        }
    }

    /// DA-12: a lost daemon shows the reconnecting state with its reason, requests it cut
    /// off leave no error banner, and reattaching clears the offline state.
    #[test]
    fn daemon_loss_shows_offline_until_reattach_without_a_stale_error() {
        let (mut state, _receiver) = attached("", 1);
        state.connected = true;
        let mut tx = Tx::default();
        state.event(
            ClientEvent::Disconnected("daemon disconnected".into()),
            &mut tx,
        );
        state.event(ClientEvent::Reconnecting, &mut tx);
        state.incoming_reply(
            ReplyContext::new("_reirin/session/attach", Some("s".into())),
            ReplyPayload::Failed(reirin_client::Error::Disconnected.into()),
            &mut tx,
        );
        assert!(!state.connected);
        assert_eq!(state.offline_reason.as_deref(), Some("daemon disconnected"));
        assert!(state.error.is_none());
        // A reconnect also reattaches sessions this window is not showing; their failure
        // does not cover the active one.
        state.event(
            ClientEvent::SessionAttachFailed {
                session_id: "other".into(),
                error: rpc_error("internal_error", json!({})),
            },
            &mut tx,
        );
        assert!(state.error.is_none());
        state.event(
            ClientEvent::Connected(json!({"_meta":{"reirin":{}}})),
            &mut tx,
        );
        assert!(state.connected);
        assert!(state.offline_reason.is_none());
        assert!(state.error.is_none());
    }

    #[test]
    fn daemon_stopped_pauses_until_reconnect_action() {
        let (mut state, receiver) = attached("", 1);
        state.connected = true;
        state.offline_reason = Some("stale".into());
        state.in_flight.insert("_reirin/session/list".into());
        state.reattaching.insert("s".into());
        state.crew_refresh_in_flight = true;
        let mut tx = Tx::default();
        state.event(ClientEvent::Stopped, &mut tx);
        assert!(!state.connected);
        assert!(state.daemon_stopped);
        assert!(state.offline_reason.is_none());
        assert!(state.in_flight.is_empty());
        assert!(state.reattaching.is_empty());
        assert!(!state.crew_refresh_in_flight);

        state.dispatch(Action::Reconnect, &mut tx);
        assert!(!state.daemon_stopped);
        assert!(matches!(receiver.try_recv(), Ok(Work::Reconnect)));

        state.daemon_stopped = true;
        state.event(ClientEvent::Reconnecting, &mut tx);
        assert!(!state.daemon_stopped);
        assert!(!state.connected);

        state.daemon_stopped = true;
        state.event(
            ClientEvent::Connected(json!({"_meta":{"reirin":{}}})),
            &mut tx,
        );
        assert!(state.connected);
        assert!(!state.daemon_stopped);
    }

    /// An event the projection cannot apply (here a block it already holds) reattaches the
    /// session once instead of freezing the transcript on the last applied event.
    #[test]
    fn a_diverged_projection_reattaches_once() {
        let (mut state, receiver) = attached("", 1);
        let mut tx = Tx::default();
        let block = json!({"block_id":"b","kind":"notice","level":"info","text":"x",
            "created_at_ms":0});
        for seq in [2, 3, 4] {
            state.event(
                ClientEvent::Notification {
                    method: "_reirin/session/event".into(),
                    params: json!({"session_id":"s","seq":seq,"type":"block_added","block":block}),
                },
                &mut tx,
            );
        }
        let attaches: Vec<_> = receiver
            .try_iter()
            .filter_map(|work| match work {
                Work::Request(method, params) if method == "_reirin/session/attach" => Some(params),
                _ => None,
            })
            .collect();
        assert_eq!(attaches, vec![json!({"session_id":"s"})]);
        assert!(state.reattaching.contains("s"));
    }

    /// DA-2: text typed after Enter while the submit is in flight survives its reply and is
    /// sent after it, at the consumed revision, without a conflict banner.
    #[test]
    fn text_typed_during_a_submit_survives_its_reply() {
        let (mut state, receiver) = attached("", 3);
        let mut tx = Tx::default();
        state.composer.replace_text("hi 1");
        state.dispatch(Action::Submit("prompt"), &mut tx);
        assert_eq!(sent_submit(&receiver)["text"], "hi 1");
        assert_eq!(
            state.composer.text, "",
            "the composer clears at the keypress"
        );
        state.composer.replace_text("ahead1 words");
        state.dispatch(Action::DraftChanged, &mut tx);
        state.flush_draft();
        assert!(
            receiver.try_recv().is_err(),
            "no draft update races the submission"
        );
        // The host consumes revision 4 and publishes the empty draft 5.
        draft_event(&mut state, 4, "hi 1", 7);
        draft_event(&mut state, 5, "", 7);
        state.reply(
            "_reirin/turn/submit",
            Ok(json!({"turn_id":"t1","__client_session_id":"s"})),
            &mut tx,
        );
        assert_eq!(state.composer.text, "ahead1 words");
        assert!(state.error.is_none());
        state.flush_draft();
        let update = sent_update(&receiver);
        assert_eq!(update["text"], "ahead1 words");
        assert_eq!(update["base_revision"], 5);
    }

    /// A rejected submission returns its frozen text in front of newer typing.
    #[test]
    fn rejected_submission_restores_before_newer_text() {
        let (mut state, receiver) = attached("", 3);
        let mut tx = Tx::default();
        state.composer.replace_text("first");
        state.dispatch(Action::Submit("prompt"), &mut tx);
        sent_submit(&receiver);
        state.composer.replace_text("second");
        state.apply_rpc_reply(
            &ReplyContext::new("_reirin/turn/submit", Some("s".into())),
            "_reirin/turn/submit",
            Err(rpc_error("session_busy", json!({}))),
            &mut tx,
        );
        assert_eq!(state.composer.text, "first\n\nsecond");
        assert_eq!(state.error_code.as_deref(), Some("session_busy"));
    }

    /// Shared drafts (STANDARD.md, Desktop Client and Daemon Protocol): `submission_superseded`
    /// installs the host's merged draft and appends only
    /// edits made after freezing.
    #[test]
    fn superseded_submission_installs_the_merged_draft_and_keeps_later_edits() {
        let (mut state, receiver) = attached("", 3);
        let mut tx = Tx::default();
        state.composer.replace_text("frozen");
        state.dispatch(Action::Submit("prompt"), &mut tx);
        sent_submit(&receiver);
        state.composer.replace_text("local after submit");
        state.apply_rpc_reply(
            &ReplyContext::new("_reirin/turn/submit", Some("s".into())),
            "_reirin/turn/submit",
            Err(rpc_error(
                "submission_superseded",
                json!({"draft":{"revision":9,"text":"frozen\n\nother client","attachments":[],"skills":[]}}),
            )),
            &mut tx,
        );
        assert_eq!(
            state.composer.text,
            "frozen\n\nother client\n\nlocal after submit"
        );
        state.flush_draft();
        assert_eq!(sent_update(&receiver)["base_revision"], 9);
    }

    /// `draft_conflict` with `submitted:true`: another window sent it; nothing is restored.
    #[test]
    fn conflict_already_submitted_drops_the_frozen_text() {
        let (mut state, receiver) = attached("", 3);
        let mut tx = Tx::default();
        state.composer.replace_text("sent twice");
        state.dispatch(Action::Submit("prompt"), &mut tx);
        sent_submit(&receiver);
        state.apply_rpc_reply(
            &ReplyContext::new("_reirin/turn/submit", Some("s".into())),
            "_reirin/turn/submit",
            Err(rpc_error(
                "draft_conflict",
                json!({"submitted":true,"draft":{"revision":5,"text":"","attachments":[],"skills":[]}}),
            )),
            &mut tx,
        );
        assert_eq!(state.composer.text, "");
        assert_eq!(
            state.error.as_deref(),
            Some(state.tr("composer.already_sent"))
        );
    }

    /// D9-11: a focused composer with local edits adopts another window's draft by merging,
    /// and sends the merge, so both windows converge.
    #[test]
    fn focused_composer_merges_another_windows_draft() {
        let (mut state, receiver) = attached("draft typed here", 5);
        state.composer.focused = true;
        state.composer.replace_text("draft typed here X");
        draft_event(&mut state, 6, "IMPORTANT draft typed here", 8);
        assert_eq!(state.composer.text, "IMPORTANT draft typed here X");
        state.flush_draft();
        let update = sent_update(&receiver);
        assert_eq!(update["text"], "IMPORTANT draft typed here X");
        assert_eq!(update["base_revision"], 6);
        // Its own echo is not merged again.
        draft_event(&mut state, 7, "IMPORTANT draft typed here X", 7);
        assert_eq!(state.composer.text, "IMPORTANT draft typed here X");
        assert!(state.draft_due.is_none());
    }

    /// A stale `draft/update` merges with the host's current draft and retries silently.
    #[test]
    fn draft_update_conflict_merges_and_retries_without_a_banner() {
        let (mut state, receiver) = attached("base", 5);
        state.composer.replace_text("base mine");
        state.flush_draft();
        sent_update(&receiver);
        state.apply_rpc_reply(
            &ReplyContext::new("_reirin/draft/update", Some("s".into())),
            "_reirin/draft/update",
            Err(rpc_error(
                "draft_conflict",
                json!({"draft":{"revision":8,"text":"theirs base","attachments":[],"skills":[]}}),
            )),
            &mut Tx::default(),
        );
        assert!(state.error.is_none());
        assert_eq!(state.composer.text, "theirs base mine");
        state.flush_draft();
        assert_eq!(sent_update(&receiver)["base_revision"], 8);
    }

    /// DA-7: opening a child reads its `child_snapshot`, never attaches to it.
    #[test]
    fn opening_a_child_reads_its_snapshot_without_attaching() {
        let (mut state, receiver) = attached("", 1);
        state.dispatch(Action::OpenChild("child".into()), &mut Tx::default());
        let Ok(Work::Request(method, params)) = receiver.try_recv() else {
            panic!("expected a request");
        };
        assert_eq!(method, "_reirin/session/child_snapshot");
        assert_eq!(params, json!({"session_id":"s","child_session_id":"child"}));
        state.reply(
            "_reirin/session/child_snapshot",
            Ok(json!({"session":{"session_id":"child"},"blocks":[{"block_id":"b","kind":"assistant","text":"child says"}]})),
            &mut Tx::default(),
        );
        assert_eq!(
            state.detail_child.as_ref().unwrap()["blocks"][0]["text"],
            "child says"
        );
        assert_eq!(state.active.as_deref(), Some("s"));
    }

    /// DA-6: a background root's transcript comes from `background_snapshot` and follows
    /// its tagged events; leaving unsubscribes.
    #[test]
    fn opening_a_background_turn_shows_and_follows_its_transcript() {
        let (mut state, receiver) = attached("", 1);
        let mut tx = Tx::default();
        state.dispatch(Action::OpenBackground(json!("t18")), &mut tx);
        let Ok(Work::Request(method, params)) = receiver.try_recv() else {
            panic!("expected a request");
        };
        assert_eq!(method, "_reirin/session/background_snapshot");
        assert_eq!(params["subscribe"], true);
        state.reply(
            "_reirin/session/background_snapshot",
            Ok(json!({"turn_id":"t18","seq":1,"blocks":[{"block_id":"u","kind":"user","text":"SLOW"}],"__client_session_id":"s"})),
            &mut tx,
        );
        state.event(
            ClientEvent::Notification {
                method: "_reirin/session/event".into(),
                params: json!({"session_id":"s","seq":2,"type":"block_added","background":true,"turn_id":"t18",
                    "block":{"block_id":"a","kind":"assistant","text":"slow0"}}),
            },
            &mut tx,
        );
        let blocks = state.detail_background.as_ref().unwrap().store.blocks();
        assert_eq!(blocks.len(), 2);
        assert_eq!(blocks[1]["text"], "slow0");
        assert_eq!(
            state.snapshot()["blocks"],
            json!([]),
            "foreground blocks are untouched"
        );
        state.dispatch(Action::Surface("transcript".into()), &mut tx);
        let Ok(Work::Request(method, _)) = receiver.try_recv() else {
            panic!("expected an unsubscribe");
        };
        assert_eq!(method, "_reirin/session/background_unsubscribe");
    }

    #[test]
    fn failed_background_snapshot_returns_to_transcript_with_error() {
        let (mut state, receiver) = attached("", 1);
        let mut tx = Tx::default();
        state.dispatch(Action::OpenBackground(json!("t18")), &mut tx);
        let Ok(Work::Request(method, params)) = receiver.try_recv() else {
            panic!("expected a request");
        };
        assert_eq!(method, "_reirin/session/background_snapshot");
        assert_eq!(state.surface, "detail");
        let mut context = ReplyContext::new(method.clone(), Some("s".into()));
        context.background_turn = params["turn_id"].as_str().map(str::to_owned);

        let error = rpc_error("invalid_params", json!({}));
        let message = error.to_string();
        state.apply_rpc_reply(&context, &method, Err(error), &mut tx);

        assert_eq!(state.surface, "transcript");
        assert!(state.detail_background.is_none());
        assert_eq!(state.error.as_deref(), Some(message.as_str()));
        let Ok(Work::Request(method, params)) = receiver.try_recv() else {
            panic!("expected an unsubscribe");
        };
        assert_eq!(method, "_reirin/session/background_unsubscribe");
        assert_eq!(params["turn_id"], "t18");
    }

    /// D9-05: closing with no session sends no `draft/update` with a null session.
    #[test]
    fn flushing_without_a_session_sends_nothing() {
        let (sender, receiver) = mpsc::channel();
        let mut state = State {
            tx: Some(sender),
            ..State::default()
        };
        state.flush_draft();
        assert!(receiver.try_recv().is_err());
    }

    /// Invalid paths are rejected inline without replacing the current executable.
    #[test]
    fn invalid_reirin_path_is_named_and_not_saved() {
        let mut state = State {
            locale: "zh".into(),
            ..State::default()
        };
        let current = std::env::current_exe().unwrap();
        state.settings.reirin_path = Some(current.clone());
        for path in ["bogus/nomodel", "/nonexistent/reirin"] {
            state.dispatch(
                Action::SetLocalSetting {
                    id: "reirin_path".into(),
                    value: json!(path),
                },
                &mut Tx::default(),
            );
            let message = state
                .fields
                .get(REIRIN_PATH_SETTING_ERROR)
                .map_or("", |edit| edit.text.as_str());
            assert!(
                message.contains(path) && message.contains("可执行文件"),
                "{message}"
            );
            assert!(state.error.is_none());
            assert_eq!(state.settings.reirin_path.as_ref(), Some(&current));
        }
        assert!(executable_reirin(current.parent().unwrap()).is_err());
        assert!(
            executable_reirin(&std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("Cargo.toml"))
                .is_err()
        );
        assert!(executable_reirin(&current).is_ok());
    }
}

#[cfg(test)]
mod delivery_reducer_tests {
    use super::*;

    #[test]
    fn remote_reply_distinguishes_gateway_timeout_from_an_offline_machine() {
        let mut state = State::default();
        let method = "_reirin/remote/machines";
        let context = ReplyContext::new(method, None);
        let mut tx = Tx::default();
        for (data, presentation) in [
            (
                json!({"code":"remote_offline", "cause":"gateway_unreachable"}),
                "gateway_unreachable",
            ),
            (json!({"code":"remote_offline"}), "remote_offline"),
        ] {
            state.apply_rpc_reply(
                &context,
                method,
                Err(reirin_protocol::RpcError {
                    code: -32000,
                    message: "Remote request failed".into(),
                    data: Some(data),
                }),
                &mut tx,
            );
            assert_eq!(state.error_code.as_deref(), Some(presentation));
        }
    }

    #[test]
    fn model_rejection_keeps_the_setting_and_edit_and_displays_daemon_text_inline() {
        let method = "_reirin/settings/set";
        let current = json!({"scope":"profile","rows":[{"id":"model","value":"local/old"}]});
        let mut state = State {
            surface: "settings".into(),
            view_data: current.clone(),
            ..State::default()
        };
        state.fields.insert(
            "settings:row:profile:model".into(),
            TextEdit::new("bogus/nomodel"),
        );
        state.in_flight.insert(method.into());
        let mut context = ReplyContext::new(method, None);
        context.model_setting = true;
        let message = "未知的模型提供商。请在斜杠前使用已配置的提供商 ID。";
        let error = reirin_protocol::RpcError {
            code: -32000,
            message: message.into(),
            data: Some(json!({"code":"invalid_params"})),
        };
        let mut tx = Tx::default();
        state.apply_rpc_reply(&context, method, Err(error), &mut tx);
        assert_eq!(state.fields[MODEL_SETTING_ERROR].text, message);
        assert_eq!(
            state.fields["settings:row:profile:model"].text,
            "bogus/nomodel"
        );
        assert_eq!(state.view_data, current);
        assert!(state.error.is_none() && !state.in_flight.contains(method));

        let saved = json!({"scope":"profile","rows":[{"id":"model","value":"local/new"}]});
        state.apply_rpc_reply(&context, method, Ok(saved.clone()), &mut tx);
        assert!(!state.fields.contains_key(MODEL_SETTING_ERROR));
        assert_eq!(state.view_data, saved);
    }

    #[test]
    fn blocking_rpc_error_preserves_code_and_failing_method_and_reconciles_requested_session() {
        let (sender, receiver) = mpsc::channel();
        let mut state = State {
            active: Some("other-session".into()),
            tx: Some(sender),
            ..State::default()
        };
        state.composer.replace_text("keep my draft");
        state.in_flight.insert("_reirin/turn/submit".into());
        let context = ReplyContext::new("_reirin/turn/submit", Some("requested-session".into()));
        // This is the reducer called inside ClientReply::apply in production;
        // the client crate separately covers lease/epoch ownership itself.
        state.apply_rpc_reply(
            &context,
            "_reirin/draft/update",
            Err(reirin_protocol::RpcError {
                code: -32000,
                message: "revision changed".into(),
                data: Some(json!({"code":"draft_conflict"})),
            }),
            &mut Tx::default(),
        );
        assert_eq!(state.error_code.as_deref(), Some("draft_conflict"));
        assert_eq!(state.error_method.as_deref(), Some("_reirin/draft/update"));
        assert_eq!(state.error.as_deref(), Some("revision changed (-32000)"));
        assert_eq!(state.composer.text, "keep my draft");
        assert!(!state.in_flight.contains("_reirin/turn/submit"));
        let Work::Request(method, params) = receiver.try_recv().expect("conflict reconciliation")
        else {
            panic!("unexpected workflow retry");
        };
        assert_eq!(method, "_reirin/session/attach");
        assert_eq!(params, json!({"session_id":"requested-session"}));
        assert!(receiver.try_recv().is_err());
    }

    #[test]
    fn stale_workflow_retires_ui_pending_state_without_error_or_submit_retry() {
        let (work_sender, work_receiver) = mpsc::channel();
        let (event_sender, event_receiver) = mpsc::channel();
        let mut state = State {
            tx: Some(work_sender),
            rx: Some(event_receiver),
            uploads_in_flight: 1,
            pending_submit: Some("prompt"),
            error: Some("existing error".into()),
            error_code: Some("existing_code".into()),
            error_method: Some("existing_method".into()),
            ..State::default()
        };
        state.composer.replace_text("keep my draft");
        state.in_flight.insert("_reirin/blob/upload".into());
        state.in_flight.insert("_reirin/crew/get".into());
        state.crew_refresh_in_flight = true;
        for method in ["_reirin/blob/upload", "_reirin/crew/get"] {
            assert!(
                event_sender
                    .send(Incoming::Reply(
                        ReplyContext::new(method, None),
                        ReplyPayload::Failed(WorkFailure::Stale),
                    ))
                    .is_ok()
            );
        }
        assert!(poll(&mut state, 0.0, &mut Tx::default()));
        assert!(state.in_flight.is_empty());
        assert!(!state.crew_refresh_in_flight);
        assert_eq!(state.uploads_in_flight, 0);
        assert!(state.pending_submit.is_none());
        assert_eq!(state.composer.text, "keep my draft");
        assert_eq!(state.error.as_deref(), Some("existing error"));
        assert_eq!(state.error_code.as_deref(), Some("existing_code"));
        assert_eq!(state.error_method.as_deref(), Some("existing_method"));
        assert!(work_receiver.try_recv().is_err());
    }

    #[test]
    fn original_completion_metadata_is_applied_only_at_the_matching_ui_reducer() {
        let mut state = State {
            active: Some("active-session".into()),
            ..State::default()
        };
        state.composer.replace_text("@current");
        state.completion_query = Some("current".into());
        state.completions = json!({"items":[{"label":"keep"}]});
        let mut context = ReplyContext::new("_reirin/complete", Some("old-session".into()));
        context.query = Some("current".into());
        context.kind = Some("file".into());
        let mut tx = Tx::default();
        state.apply_rpc_reply(
            &context,
            "_reirin/complete",
            Ok(json!({"items":[{"label":"wrong session"}]})),
            &mut tx,
        );
        assert_eq!(state.completions["items"][0]["label"], "keep");
        context.session = Some("active-session".into());
        context.query = Some("old-query".into());
        state.apply_rpc_reply(
            &context,
            "_reirin/complete",
            Ok(json!({"items":[{"label":"wrong query"}]})),
            &mut tx,
        );
        assert_eq!(state.completions["items"][0]["label"], "keep");
        context.query = Some("current".into());
        state.apply_rpc_reply(
            &context,
            "_reirin/complete",
            Ok(json!({"items":[{"label":"matching"}]})),
            &mut tx,
        );
        assert_eq!(state.completions["items"][0]["label"], "matching");
        assert_eq!(state.completions["__client_session_id"], "active-session");
        assert_eq!(state.completions["__client_query"], "current");
        assert_eq!(state.completions["__client_kind"], "file");
    }
    #[test]
    fn loading_file_completion_refreshes_same_query_once_when_due() {
        let (sender, receiver) = mpsc::channel();
        let mut state = State {
            active: Some("completion-session".into()),
            tx: Some(sender),
            ..State::default()
        };
        let mut store = SessionStore::default();
        store.snapshot = Some(json!({"config":{}}));
        state.sessions.insert("completion-session".into(), store);
        state.composer.replace_text("@target");
        let mut tx = Tx::default();
        state.dispatch(Action::Complete, &mut tx);
        let Work::Request(_, first) = receiver.try_recv().unwrap() else {
            panic!("completion request");
        };
        assert_eq!(first["refresh"], true);
        let mut context = ReplyContext::new("_reirin/complete", state.active.clone());
        context.query = Some("target".into());
        context.kind = Some("file".into());
        state.apply_rpc_reply(
            &context,
            "_reirin/complete",
            Ok(json!({"items":[],"loading":true,"generation":1,"source_count":0})),
            &mut tx,
        );
        assert_eq!(state.completions["loading"], true);
        let due = state.completion_refresh_due.unwrap();
        assert!(!state.poll_completion_at(due - Duration::from_millis(1), &mut tx));
        assert!(receiver.try_recv().is_err());
        assert!(state.poll_completion_at(due, &mut tx));
        let Work::Request(_, refresh) = receiver.try_recv().unwrap() else {
            panic!("completion refresh");
        };
        assert_eq!(refresh["query"], "target");
        assert_eq!(refresh["refresh"], false);
        assert!(!state.poll_completion_at(due, &mut tx));
        state.apply_rpc_reply(&context, "_reirin/complete", Ok(json!({"items":[{"label":"target.txt","insert":"target.txt"}],"loading":false,"generation":1,"source_count":1})), &mut tx);
        assert!(state.completion_refresh_due.is_none());
        assert_eq!(state.completions["items"][0]["label"], "target.txt");
    }

    #[test]
    fn managed_attach_reply_does_not_reapply_callback_snapshot_or_crew() {
        let mut state = State {
            active: Some("session".into()),
            ..State::default()
        };
        let snapshot =
            json!({"session":{"session_id":"session"},"draft":{"text":"callback state"}});
        let mut store = SessionStore::default();
        store.snapshot = Some(snapshot.clone());
        state.sessions.insert("session".into(), store);
        state.composer.replace_text("callback state");
        state.in_flight.insert("_reirin/session/attach".into());
        let context = ReplyContext::new("_reirin/session/attach", Some("session".into()));
        state.apply_rpc_reply(
            &context,
            "_reirin/session/attach",
            Ok(json!({
                "snapshot":{"session":{"session_id":"session"},"draft":{"text":"duplicate"}},
                "crew":{"revision":999}
            })),
            &mut Tx::default(),
        );
        assert_eq!(state.sessions["session"].snapshot.as_ref(), Some(&snapshot));
        assert_eq!(state.composer.text, "callback state");
        assert!(state.error.is_none());
        assert!(!state.in_flight.contains("_reirin/session/attach"));
    }

    #[test]
    fn fixture_reply_and_direct_event_helpers_remain_available() {
        let mut state = State {
            active: Some("session".into()),
            ..State::default()
        };
        let mut tx = Tx::default();
        state.reply(
            "_reirin/suggest",
            Ok(json!({"text":"fixture suggestion"})),
            &mut tx,
        );
        assert_eq!(
            state.sessions["session"].suggestion.as_deref(),
            Some("fixture suggestion")
        );
        state.event(ClientEvent::Reconnecting, &mut tx);
        assert!(!state.connected);
    }
}

#[cfg(test)]
mod native_result_tests {
    use super::*;

    #[test]
    fn trace_clipboard_boundary_receives_exact_utf8_report_bytes() {
        let original = "# Private trace\r\n\n工具: read_file\ntrailing spaces  \n";
        let result = copy_trace_bytes(original.as_bytes().to_vec(), |text| {
            assert_eq!(text.as_bytes(), original.as_bytes());
            Ok(())
        });
        assert!(result.is_ok());
    }

    #[test]
    fn invalid_trace_utf8_never_invokes_native_clipboard() {
        let called = std::cell::Cell::new(false);
        let result = copy_trace_bytes(vec![0xff, 0xfe], |_| {
            called.set(true);
            Ok(())
        });
        assert!(result.is_err());
        assert!(!called.get());
    }

    #[test]
    fn native_clipboard_failure_is_not_reported_as_success() {
        let result = copy_trace_bytes(b"# Trace\n".to_vec(), |_| {
            Err("native clipboard denied".into())
        });
        assert_eq!(result, Err("native clipboard denied".into()));
        let mut state = State {
            surface: "output".into(),
            ..State::default()
        };
        state.view_data =
            json!({"kind":"snapshot","snapshot_type":"trace","snapshot":{"blob_id":"trace"}});
        state.incoming_trace_copy(
            "trace".into(),
            Err(TraceCopyFailure::Clipboard(
                "native clipboard denied".into(),
            )),
        );
        assert!(
            state
                .error
                .as_deref()
                .is_some_and(|error| error.contains("native clipboard denied"))
        );
        assert!(state.view_data.get("client_notice").is_none());
        // Clipboard permission failure does not make an existing blob unavailable.
        assert!(!state.blob_failures.contains_key("trace"));
    }

    #[test]
    fn fixture_trace_preserves_artifact_metadata_without_claiming_or_attempting_copy() {
        let (sender, receiver) = mpsc::channel();
        let mut state = State {
            demo: true,
            tx: Some(sender),
            ..State::default()
        };
        let outcome = json!({
            "kind":"snapshot","snapshot_type":"trace",
            "snapshot":{"blob_id":"trace-fixture","mime_type":"text/markdown","name":"trace.md","size":123},
            "text":"Trace report saved to /private/trace.md"
        });
        state.reply(
            "_reirin/command/execute",
            Ok(outcome.clone()),
            &mut Tx::default(),
        );
        assert_eq!(state.surface, "output");
        assert_eq!(state.view_data, outcome);
        assert!(state.view_data.get("client_notice").is_none());
        assert!(receiver.try_recv().is_err());
    }

    #[test]
    fn stale_trace_download_clears_pending_without_copy_notice_or_retry() {
        let (sender, receiver) = mpsc::channel();
        let mut state = State {
            tx: Some(sender),
            ..State::default()
        };
        state.in_flight.insert("trace_copy".into());
        state.incoming_trace_copy(
            "trace".into(),
            Err(TraceCopyFailure::Blob(WorkFailure::Stale)),
        );
        assert!(!state.in_flight.contains("trace_copy"));
        assert!(state.error.is_none());
        assert!(state.blob_failures.is_empty());
        assert!(receiver.try_recv().is_err());
    }

    #[test]
    fn missing_old_blob_keeps_draft_reference_and_waits_for_explicit_retry() {
        let (sender, receiver) = mpsc::channel();
        let mut state = State {
            active: Some("session".into()),
            tx: Some(sender),
            ..State::default()
        };
        let snapshot = json!({
            "session":{"session_id":"session"},"blocks":[],"interactions":[],
            "draft":{"text":"keep draft","revision":4,"attachments":[
                {"blob_id":"expired","mime_type":"image/png","name":"old.png","size":123}
            ]}
        });
        let mut store = SessionStore::default();
        store.snapshot = Some(snapshot.clone());
        state.sessions.insert("session".into(), store);
        state.pending_blobs.insert("expired".into());
        // Same typed RPC failure reducer used by the real blob/get envelope's
        // UI apply closure; this is not a fabricated image/cache fallback.
        state.apply_blob_rpc_failure(
            "expired".into(),
            "_reirin/blob/get",
            reirin_protocol::RpcError {
                code: -32000,
                message: "blob not found".into(),
                data: Some(json!({"code":"not_found"})),
            },
        );
        assert_eq!(
            state.blob_failures.get("expired").map(String::as_str),
            Some("blob not found (-32000)")
        );
        assert_eq!(state.error_code.as_deref(), Some("not_found"));
        assert_eq!(state.error_method.as_deref(), Some("_reirin/blob/get"));
        assert!(!state.pending_blobs.contains("expired"));
        assert!(!state.blob_images.contains_key("expired"));
        assert_eq!(state.sessions["session"].snapshot.as_ref(), Some(&snapshot));
        state.prepare_fields();
        state.prepare_fields();
        assert!(receiver.try_recv().is_err());
        state.dispatch(Action::OpenBlob("expired".into()), &mut Tx::default());
        assert!(!state.blob_failures.contains_key("expired"));
        assert!(state.pending_blobs.contains("expired"));
        let Work::OpenBlob(id) = receiver.try_recv().expect("explicit retry") else {
            panic!("unexpected blob retry operation");
        };
        assert_eq!(id, "expired");
        assert_eq!(state.sessions["session"].snapshot.as_ref(), Some(&snapshot));
        assert!(receiver.try_recv().is_err());
    }

    #[test]
    fn blob_decode_failure_records_actual_reason_and_clears_loading() {
        let (sender, receiver) = mpsc::channel();
        let mut state = State {
            rx: Some(receiver),
            ..State::default()
        };
        state.pending_blobs.insert("invalid-image".into());
        assert!(
            sender
                .send(Incoming::Blob(
                    "invalid-image".into(),
                    Err(WorkFailure::Local("invalid base64 payload".into()))
                ))
                .is_ok()
        );
        assert!(poll(&mut state, 0.0, &mut Tx::default()));
        assert_eq!(
            state.blob_failures.get("invalid-image").map(String::as_str),
            Some("invalid base64 payload")
        );
        assert!(!state.pending_blobs.contains("invalid-image"));
        assert!(!state.blob_images.contains_key("invalid-image"));
    }
}

#[cfg(test)]
mod blob_availability_tests {
    use super::*;

    fn state(blob_id: &str, size: u64) -> (State, Receiver<Work>, Value) {
        let (sender, receiver) = mpsc::channel();
        let mut state = State {
            active: Some("session".into()),
            tx: Some(sender),
            ..State::default()
        };
        let snapshot = json!({
            "session":{"session_id":"session"},"blocks":[],"interactions":[],
            "draft":{"text":"keep file","revision":9,"attachments":[
                {"blob_id":blob_id,"mime_type":"text/plain","name":"old.txt","size":size}
            ]}
        });
        let mut store = SessionStore::default();
        store.snapshot = Some(snapshot.clone());
        state.sessions.insert("session".into(), store);
        (state, receiver, snapshot)
    }

    #[test]
    fn missing_nonimage_uses_presence_probe_and_keeps_old_reference_until_user_removes_it() {
        let (mut state, receiver, snapshot) = state("missing-file", 42);
        state.prepare_fields();
        let Work::CheckBlob(id) = receiver.try_recv().expect("nonimage presence probe") else {
            panic!("a file must not enter the image decoder");
        };
        assert_eq!(id, "missing-file");
        assert!(state.pending_blobs.contains("missing-file"));
        state.apply_blob_rpc_failure(
            id,
            "_reirin/blob/get",
            reirin_protocol::RpcError {
                code: -32000,
                message: "blob not found".into(),
                data: Some(json!({"code":"not_found"})),
            },
        );
        assert!(!state.pending_blobs.contains("missing-file"));
        assert!(!state.checked_blobs.contains("missing-file"));
        assert!(state.blob_failures["missing-file"].contains("blob not found"));
        assert_eq!(state.sessions["session"].snapshot.as_ref(), Some(&snapshot));
        state.prepare_fields();
        state.prepare_fields();
        assert!(receiver.try_recv().is_err());
        state.dispatch(Action::OpenBlob("missing-file".into()), &mut Tx::default());
        let Work::CheckBlob(id) = receiver.try_recv().expect("explicit nonimage retry") else {
            panic!("retry must retain the file's actual MIME classification");
        };
        assert_eq!(id, "missing-file");
        assert!(!state.blob_failures.contains_key("missing-file"));
        assert!(state.pending_blobs.contains("missing-file"));
        assert_eq!(state.sessions["session"].snapshot.as_ref(), Some(&snapshot));
        assert!(receiver.try_recv().is_err());
    }

    #[test]
    fn zero_byte_blob_is_available_and_successful_probe_does_not_loop() {
        let (mut state, work_receiver, snapshot) = state("empty-file", 0);
        state.prepare_fields();
        let Work::CheckBlob(id) = work_receiver.try_recv().expect("empty file presence probe")
        else {
            panic!("an empty file must not enter the image decoder");
        };
        let result = blob_available(json!({"data_b64":"","eof":true}));
        assert!(result.is_ok());
        let (sender, receiver) = mpsc::channel();
        state.rx = Some(receiver);
        assert!(
            sender
                .send(Incoming::BlobChecked(
                    id,
                    result.map_err(WorkFailure::Local)
                ))
                .is_ok()
        );
        assert!(poll(&mut state, 0.0, &mut Tx::default()));
        assert!(state.checked_blobs.contains("empty-file"));
        assert!(!state.pending_blobs.contains("empty-file"));
        assert!(!state.blob_failures.contains_key("empty-file"));
        assert!(state.error.is_none());
        assert_eq!(state.sessions["session"].snapshot.as_ref(), Some(&snapshot));
        state.prepare_fields();
        state.prepare_fields();
        assert!(work_receiver.try_recv().is_err());
    }
}

fn sound_watches_session_event(params: &Value) -> bool {
    match params["type"].as_str() {
        Some(
            "config"
            | "background"
            | "turn_started"
            | "turn_finished"
            | "interaction_opened"
            | "interaction_resolved"
            | "session_closed",
        ) => true,
        Some("status") => params["status"]["phase"] == "idle",
        _ => false,
    }
}

fn session_event_needs_prepare(event_type: &str, background: bool) -> bool {
    !background
        && matches!(
            event_type,
            "block_added"
                | "block_updated"
                | "block_removed"
                | "blocks_reset"
                | "visual_state_changed"
                | "draft"
                | "interaction_opened"
                | "interaction_resolved"
        )
}

#[cfg(test)]
mod perf_regression_tests {
    use super::*;

    fn diff_block(id: &str, path: &str, patch: &str) -> Value {
        json!({
            "block_id": id,
            "kind": "diff",
            "created_at_ms": 1,
            "path": path,
            "patch": patch,
        })
    }

    #[test]
    fn sync_diffs_retains_unchanged_diffs_and_evicts_removed() {
        let mut state = State {
            active: Some("s".into()),
            ..State::default()
        };
        let patch_a = "--- a/a.rs\n+++ b/a.rs\n@@ -1 +1 @@\n-old\n+new\n";
        let patch_b = "--- a/b.rs\n+++ b/b.rs\n@@ -1 +1 @@\n-one\n+two\n";
        let patch_b2 = "--- a/b.rs\n+++ b/b.rs\n@@ -1 +1 @@\n-one\n+three\n";
        let patch_c = "--- a/c.rs\n+++ b/c.rs\n@@ -1 +1 @@\n-x\n+y\n";
        let mut store = SessionStore::default();
        store.snapshot = Some(json!({
            "session": {"session_id": "s"},
            "blocks": [
                diff_block("d1", "a.rs", patch_a),
                diff_block("d2", "b.rs", patch_b),
                diff_block("d3", "c.rs", patch_c),
            ],
            "interactions": [],
        }));
        state.sessions.insert("s".into(), store);
        state.sync_diffs();
        assert_eq!(state.diffs.len(), 3);
        assert_eq!(state.diff_patches.len(), 3);

        // Custom mode on d1 and d2 must survive unchanged sync and patch update respectively.
        state
            .diffs
            .get_mut("d1")
            .unwrap()
            .set_mode(rune_kit::diff::DiffMode::Split);
        state
            .diffs
            .get_mut("d2")
            .unwrap()
            .set_mode(rune_kit::diff::DiffMode::Split);

        // Keep d1 unchanged, update d2, drop d3, add d4.
        state.sessions.get_mut("s").unwrap().snapshot = Some(json!({
            "session": {"session_id": "s"},
            "blocks": [
                diff_block("d1", "a.rs", patch_a),
                diff_block("d2", "b.rs", patch_b2),
                diff_block("d4", "d.rs", patch_c),
            ],
            "interactions": [],
        }));
        state.sync_diffs();
        assert_eq!(state.diffs.len(), 3);
        assert_eq!(state.diff_patches.len(), 3);
        assert!(state.diffs.contains_key("d1"));
        assert!(state.diffs.contains_key("d2"));
        assert!(!state.diffs.contains_key("d3"));
        assert!(!state.diff_patches.contains_key("d3"));
        assert!(state.diffs.contains_key("d4"));
        assert_eq!(state.diffs["d1"].mode(), rune_kit::diff::DiffMode::Split);
        assert_eq!(state.diffs["d2"].mode(), rune_kit::diff::DiffMode::Split);
        assert_eq!(state.diff_patches["d2"], patch_hash(patch_b2));
        assert_ne!(state.diff_patches["d2"], patch_hash(patch_b));
    }

    #[test]
    fn session_event_skips_prepare_fields_for_streaming_and_metadata_events() {
        for kind in [
            "block_text_delta",
            "status",
            "progress",
            "usage",
            "suggestion",
            "activity",
            "notice",
            "turn_started",
            "turn_finished",
            "crew",
        ] {
            assert!(
                !session_event_needs_prepare(kind, false),
                "{kind} should not trigger prepare_fields"
            );
        }
        for kind in [
            "block_added",
            "block_updated",
            "block_removed",
            "blocks_reset",
            "visual_state_changed",
            "draft",
            "interaction_opened",
            "interaction_resolved",
        ] {
            assert!(
                session_event_needs_prepare(kind, false),
                "{kind} should trigger prepare_fields"
            );
            assert!(
                !session_event_needs_prepare(kind, true),
                "background {kind} should not trigger foreground prepare_fields"
            );
        }

        let (work_tx, work_rx) = mpsc::channel();
        let mut state = State {
            active: Some("s".into()),
            tx: Some(work_tx),
            ..State::default()
        };
        let mut store = SessionStore::default();
        store.snapshot = Some(json!({
            "session": {"session_id": "s"},
            "seq": 1,
            "blocks": [{
                "block_id": "b1",
                "kind": "assistant",
                "created_at_ms": 1,
                "text": "hello",
                "streaming": true,
                "images": [{"blob_id": "img1", "mime_type": "image/png"}]
            }],
            "interactions": [],
            "background": [],
            "draft": {"revision": 0, "text": "", "attachments": [], "skills": []}
        }));
        state.sessions.insert("s".into(), store);
        state.event(
            ClientEvent::Notification {
                method: "_reirin/session/event".into(),
                params: json!({
                    "seq": 2,
                    "session_id": "s",
                    "type": "block_text_delta",
                    "block_id": "b1",
                    "field": "text",
                    "delta": " world"
                }),
            },
            &mut Tx::default(),
        );
        assert_eq!(
            state.sessions["s"].snapshot.as_ref().unwrap()["blocks"][0]["text"],
            "hello world"
        );
        assert!(
            work_rx.try_recv().is_err(),
            "block_text_delta must not invoke prepare_fields"
        );
    }
}

#[cfg(test)]
mod ux_polish_tests {
    use super::*;

    fn attached_state() -> (State, Receiver<Work>) {
        let (sender, receiver) = mpsc::channel();
        let mut state = State {
            active: Some("s".into()),
            tx: Some(sender),
            ..State::default()
        };
        let mut store = SessionStore::default();
        store.snapshot = Some(json!({
            "session": {"session_id": "s", "running": false},
            "blocks": [],
            "interactions": [],
            "config": {},
            "draft": {"revision": 1, "text": "", "attachments": [], "skills": []}
        }));
        state.sessions.insert("s".into(), store);
        (state, receiver)
    }

    fn key_event(key: Key, mods: rune::Mods) -> KeyEvent {
        KeyEvent { key, mods }
    }

    fn cmd(letter: char) -> KeyEvent {
        key_event(
            Key::Command(letter),
            rune::Mods {
                cmd: true,
                ..rune::Mods::default()
            },
        )
    }

    #[test]
    fn respond_and_cancel_preserve_global_state_and_other_interactions() {
        let (mut state, receiver) = attached_state();
        state
            .fields
            .insert("sidebar:search".into(), TextEdit::new("notes"));
        state
            .fields
            .insert("ui:inspector_tab".into(), TextEdit::new("usage"));
        state
            .fields
            .insert("settings:category".into(), TextEdit::new("models"));
        state
            .fields
            .insert("usage:scope".into(), TextEdit::new("session"));
        state
            .selected
            .insert("ui:collapsed".into(), vec!["/workspace".into()]);
        state
            .fields
            .insert("first:feedback".into(), TextEdit::new("allow once"));
        state
            .selected
            .insert("first:q1".into(), vec!["opt-a".into()]);
        state
            .fields
            .insert("second:answer".into(), TextEdit::new("in progress"));
        state
            .selected
            .insert("second:pick".into(), vec!["choice-2".into()]);

        let mut tx = Tx::default();
        state.dispatch(
            Action::Respond {
                interaction_id: "first".into(),
                value: json!({"decision": "allow"}),
            },
            &mut tx,
        );
        assert!(matches!(
            receiver.try_recv(),
            Ok(Work::Request(method, _)) if method == "_reirin/interaction/respond"
        ));
        assert!(!state.fields.contains_key("first:feedback"));
        assert!(!state.selected.contains_key("first:q1"));
        assert_eq!(state.fields["sidebar:search"].text, "notes");
        assert_eq!(state.fields["ui:inspector_tab"].text, "usage");
        assert_eq!(state.fields["settings:category"].text, "models");
        assert_eq!(state.fields["usage:scope"].text, "session");
        assert_eq!(state.selected["ui:collapsed"], vec!["/workspace"]);
        assert_eq!(state.fields["second:answer"].text, "in progress");
        assert_eq!(state.selected["second:pick"], vec!["choice-2"]);

        state.dispatch(Action::CancelInteraction("second".into()), &mut tx);
        assert!(matches!(
            receiver.try_recv(),
            Ok(Work::Request(method, _)) if method == "_reirin/interaction/cancel"
        ));
        assert!(!state.fields.contains_key("second:answer"));
        assert!(!state.selected.contains_key("second:pick"));
        assert_eq!(state.fields["sidebar:search"].text, "notes");
        assert_eq!(state.selected["ui:collapsed"], vec!["/workspace"]);
    }

    #[test]
    fn subpage_shortcuts_toggle_back_escape_returns_and_detail_does_not_leak() {
        let (mut state, _receiver) = attached_state();
        let mut tx = Tx::default();

        // Cmd/Ctrl+O toggles transcript <-> detail.
        assert!(on_key(&mut state, &cmd('o'), &mut tx));
        assert_eq!(state.surface, "detail");
        assert!(on_key(&mut state, &cmd('o'), &mut tx));
        assert_eq!(state.surface, "transcript");

        // Cmd/Ctrl+G toggles transcript <-> progress.
        assert!(on_key(&mut state, &cmd('g'), &mut tx));
        assert_eq!(state.surface, "progress");
        assert!(on_key(&mut state, &cmd('g'), &mut tx));
        assert_eq!(state.surface, "transcript");

        // Opening a block detail, leaving, and reopening via Cmd/Ctrl+O clears ui:detail.
        state.dispatch(Action::BlockDetail("block-1".into()), &mut tx);
        assert_eq!(state.surface, "detail");
        assert_eq!(state.selected["ui:detail"], vec!["block-1"]);
        assert_eq!(state.selected["ui:detail_owner"], vec!["s"]);
        assert!(on_key(&mut state, &cmd('o'), &mut tx));
        assert_eq!(state.surface, "transcript");
        assert!(!state.selected.contains_key("ui:detail"));
        assert!(!state.selected.contains_key("ui:detail_owner"));
        assert!(on_key(&mut state, &cmd('o'), &mut tx));
        assert_eq!(state.surface, "detail");
        assert!(!state.selected.contains_key("ui:detail"));
        assert!(!state.selected.contains_key("ui:detail_owner"));

        // Escape returns to transcript from every sub-page.
        let escape = key_event(Key::Escape, rune::Mods::default());
        for surface in [
            "detail",
            "progress",
            "settings",
            "tree",
            "folders",
            "mcp",
            "skills",
            "remote",
            "model_picker",
            "usage",
            "output",
            "crew",
        ] {
            state.surface = surface.into();
            assert!(
                on_key(&mut state, &escape, &mut tx),
                "Escape should handle {surface}"
            );
            assert_eq!(
                state.surface, "transcript",
                "Escape should leave {surface} for transcript"
            );
        }

        // Escape clears sub-page search before leaving, and yields to modals/popovers.
        state.surface = "settings".into();
        state.search.replace_text("model");
        state.search.focused = true;
        assert!(on_key(&mut state, &escape, &mut tx));
        assert_eq!(state.surface, "settings");
        assert!(state.search.text.is_empty());
        assert!(on_key(&mut state, &escape, &mut tx));
        assert_eq!(state.surface, "transcript");

        state.surface = "settings".into();
        crate::views::open_provider_form(&mut state);
        assert!(on_key(&mut state, &escape, &mut tx));
        assert_eq!(state.surface, "settings");
        assert!(!state.fields.contains_key("settings:provider_form"));
        assert!(on_key(&mut state, &escape, &mut tx));
        assert_eq!(state.surface, "transcript");

        state.surface = "settings".into();
        state
            .selected
            .insert("ui:dialog".into(), vec!["new_session".into()]);
        assert!(!on_key(&mut state, &escape, &mut tx));
        assert_eq!(state.surface, "settings");
        state.selected.remove("ui:dialog");
        state
            .selected
            .insert("ui:popover".into(), vec!["settings-model".into()]);
        assert!(!on_key(&mut state, &escape, &mut tx));
        assert_eq!(state.surface, "settings");
        state.selected.remove("ui:popover");

        // An unfocused sidebar rename must not block global/subpage shortcuts; focused rename does.
        state
            .selected
            .insert("ui:renaming".into(), vec!["s1".into()]);
        let mut title = TextEdit::new("Draft");
        title.focused = true;
        state.fields.insert("session:title".into(), title);
        assert!(!on_key(&mut state, &escape, &mut tx));
        assert_eq!(state.surface, "settings");
        state.fields.get_mut("session:title").unwrap().focused = false;
        assert!(on_key(&mut state, &escape, &mut tx));
        assert_eq!(state.surface, "transcript");
    }

    #[test]
    fn same_kind_completion_query_keeps_popover_mounted_while_in_flight() {
        let (mut state, receiver) = attached_state();
        let mut tx = Tx::default();

        state.composer.replace_text("$s");
        state.dispatch(Action::Complete, &mut tx);
        let _ = receiver.try_recv().unwrap();
        let mut context = ReplyContext::new("_reirin/complete", state.active.clone());
        context.query = Some("s".into());
        context.kind = Some("skill".into());
        state.apply_rpc_reply(
            &context,
            "_reirin/complete",
            Ok(json!({"items":[{"label":"$ship","insert":"$ship"}]})),
            &mut tx,
        );
        assert!(!state.completions.is_null());

        // Typing a second character of the same skill token keeps completions non-null.
        state.composer.replace_text("$sh");
        state.dispatch(Action::Complete, &mut tx);
        let _ = receiver.try_recv().unwrap();
        assert!(!state.completions.is_null());
        assert_eq!(state.completions["items"][0]["label"], "$ship");
        assert_eq!(state.completions["loading"], true);
        assert_eq!(state.completions["stale"], true);

        // While stale items from the previous query are still shown, Enter/Tab must not pick them.
        state.composer.focused = true;
        let enter = key_event(Key::Enter, rune::Mods::default());
        assert!(on_key(&mut state, &enter, &mut tx));
        assert_eq!(state.composer.text, "$sh");
        // Switching to a different completion kind clears the previous kind's items.
        state.composer.replace_text("/co");
        state.dispatch(Action::Complete, &mut tx);
        let _ = receiver.try_recv().unwrap();
        assert!(state.completions.is_null());

        context.query = Some("co".into());
        context.kind = Some("command".into());
        state.apply_rpc_reply(
            &context,
            "_reirin/complete",
            Ok(json!({"items":[{"label":"/copy","insert":"/copy"}]})),
            &mut tx,
        );
        state.composer.replace_text("/cop");
        state.dispatch(Action::Complete, &mut tx);
        let _ = receiver.try_recv().unwrap();
        assert!(!state.completions.is_null());
        assert_eq!(state.completions["items"][0]["label"], "/copy");
        assert_eq!(state.completions["loading"], true);
    }

    #[test]
    fn copy_transcript_includes_non_text_blocks() {
        let snapshot = json!({
            "blocks": [
                {"kind": "user", "text": "check status"},
                {"kind": "tool", "title": "Read file", "raw_input": "{\"path\":\"a.rs\"}", "output": "fn main() {}"},
                {"kind": "command_output", "cwd": "/repo", "command": "git status", "output": "clean"},
                {"kind": "diff", "patch": "@@ -1 +1 @@\n-old\n+new"},
                {"kind": "code_action", "source": "println!(\"ok\");"},
                {"kind": "turn_summary"}
            ]
        });
        let copied = copy_transcript_text(&snapshot);
        assert!(copied.contains("check status"), "{copied}");
        assert!(copied.contains("Read file"), "{copied}");
        assert!(copied.contains("fn main() {}"), "{copied}");
        assert!(copied.contains("git status"), "{copied}");
        assert!(copied.contains("+new"), "{copied}");
        assert!(copied.contains("println!(\"ok\");"), "{copied}");
    }

    #[test]
    fn reconnect_action_handles_transient_disconnect_and_connected_state() {
        let (mut state, receiver) = attached_state();
        let mut tx = Tx::default();
        state.connected = false;
        state.daemon_stopped = false;
        state.offline_reason = Some("broken pipe".into());
        state.tunnel_checked = true;

        state.dispatch(Action::Reconnect, &mut tx);
        assert!(state.offline_reason.is_none());
        assert!(!state.tunnel_checked);
        assert!(matches!(receiver.try_recv(), Ok(Work::Reconnect)));

        state.connected = true;
        state.dispatch(Action::Reconnect, &mut tx);
        assert!(receiver.try_recv().is_err());
    }
}

#[cfg(test)]
mod memory_optimization_tests {
    use super::*;

    fn minimal_snapshot(session_id: &str, blocks: Value, interactions: Value) -> Value {
        json!({
            "session": {
                "session_id": session_id,
                "title": session_id,
                "workspace_root": "/tmp",
                "created_at_ms": 0,
                "updated_at_ms": 0,
                "running": false,
                "background_turns": 0,
                "attention": 0,
                "model": "test",
                "attached_clients": 1,
                "history_len": 0
            },
            "seq": 1,
            "blocks": blocks,
            "draft": {"revision": 1, "text": "", "attachments": [], "skills": []},
            "interactions": interactions,
            "status": {"phase": "idle", "label": ""},
            "progress": {"nodes": []},
            "activity": [],
            "children": [],
            "background": [],
            "usage": {},
            "config": {
                "model": "test",
                "provider": "test",
                "fast_mode": false,
                "permission_mode": "ask",
                "full_access_acknowledged": false,
                "notifications": {"turn_end": false, "attention_required": false, "max": false},
                "workspaces": []
            }
        })
    }

    fn tiny_png() -> Vec<u8> {
        let mut bytes = Vec::new();
        let mut encoder = png::Encoder::new(&mut bytes, 1, 1);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        encoder
            .write_header()
            .unwrap()
            .write_image_data(&[255, 0, 0, 255])
            .unwrap();
        bytes
    }

    #[test]
    fn blob_images_enforce_lru_count_and_byte_caps_and_download_limit() {
        let cache = rune::ImageCache::new(std::sync::Arc::new(|| {}));
        let png = tiny_png();
        let mut state = State::default();

        // Count cap (MAX_BLOB_IMAGE_COUNT = 48): inserting 52 evicts the 4 oldest.
        for i in 0..(MAX_BLOB_IMAGE_COUNT + 4) {
            let mut raw = png.clone();
            raw.extend_from_slice(&(i as u64).to_le_bytes());
            let image = cache.load(raw);
            state.insert_blob_image(format!("img-{i}"), image, 1024);
        }
        assert_eq!(state.blob_images.len(), MAX_BLOB_IMAGE_COUNT);
        assert!(!state.blob_images.contains_key("img-0"));
        assert!(!state.blob_images.contains_key("img-3"));
        assert!(state.blob_images.contains_key("img-4"));
        assert!(
            state
                .blob_images
                .contains_key(&format!("img-{}", MAX_BLOB_IMAGE_COUNT + 3))
        );

        // Byte cap (MAX_BLOB_IMAGE_BYTES = 64 MiB): 3 x 30 MiB evicts the oldest so <= 64 MiB.
        let mut byte_state = State::default();
        for i in 0..3 {
            let image = cache.load(vec![i as u8; 16]);
            byte_state.insert_blob_image(format!("big-{i}"), image, 30 * 1024 * 1024);
        }
        assert_eq!(byte_state.blob_images.len(), 2);
        assert!(!byte_state.blob_images.contains_key("big-0"));
        assert!(byte_state.blob_images.contains_key("big-1"));
        assert!(byte_state.blob_images.contains_key("big-2"));

        // download_blob chunk decoder rejects payloads exceeding MAX_BLOB_DOWNLOAD_BYTES.
        let mut buf = vec![0u8; MAX_BLOB_DOWNLOAD_BYTES];
        let extra = base64::engine::general_purpose::STANDARD.encode(b"1");
        let err = decode_blob_chunk(&mut buf, json!({"data_b64": extra, "eof": true})).unwrap_err();
        assert!(err.contains("MiB"), "{err}");
        assert_eq!(buf.len(), MAX_BLOB_DOWNLOAD_BYTES);
    }

    #[test]
    fn session_switch_evicts_lru_detaches_and_protects_pending_interactions() {
        let (work_tx, work_rx) = mpsc::channel();
        let mut state = State {
            tx: Some(work_tx),
            ..State::default()
        };
        let mut tx = Tx::default();

        // Populate s1 (with a blob image, expanded block, visual scene) and s2.
        state.apply_snapshot(
            "s1".into(),
            minimal_snapshot(
                "s1",
                json!([
                    {"block_id": "b1", "kind": "user", "created_at_ms": 1, "text": "one",
                     "images": [{"blob_id": "blob-s1", "mime_type": "image/png", "size": 10}],
                     "skills": [], "steering": false, "queued": null},
                    {"block_id": "v1", "kind": "visual", "created_at_ms": 2, "visual_id": "vis-1",
                     "title": "V1", "summary": "", "placement": "inline", "mode": "passive",
                     "state_rev": 1, "has_script": false, "closed": false, "scene_blob_id": "scene-1"}
                ]),
                json!([]),
            ),
        );
        let cache = rune::ImageCache::new(std::sync::Arc::new(|| {}));
        state.insert_blob_image("blob-s1".into(), cache.load(tiny_png()), 100);
        state.insert_visual_scene("scene-1".into(), json!({"type": "text", "text": "v1"}));
        state.visual_pan.insert("vis-1".into(), [10.0, 20.0]);
        state.visual_zoom.insert("vis-1".into(), 1.5);
        state
            .visual_local
            .insert("vis-1:n:tab".into(), json!("overview"));
        state
            .visual_queries
            .insert("vis-1:rows".into(), json!({"rows": []}));
        state.expanded.insert("work/b1".into());
        state.expanded.insert("inspector:more".into());
        state.blob_failures.insert("blob-s1".into(), "old".into());
        state.checked_blobs.insert("blob-s1".into());

        // Attach s2: both s1 and s2 fit within MAX_RETAINED_SESSIONS (2).
        state.dispatch(Action::Attach("s2".into()), &mut tx);
        state.apply_snapshot("s2".into(), minimal_snapshot("s2", json!([]), json!([])));
        assert_eq!(state.sessions.len(), 2);
        assert!(state.sessions.contains_key("s1"));
        assert!(state.sessions.contains_key("s2"));
        while work_rx.try_recv().is_ok() {}

        // Attach s3: s1 (oldest inactive, no pending interactions) must be evicted & detached.
        state.dispatch(Action::Attach("s3".into()), &mut tx);
        let works: Vec<Work> = work_rx.try_iter().collect();
        assert!(
            works
                .iter()
                .any(|w| matches!(w, Work::Detach(id) if id == "s1")),
            "evicted session must be detached"
        );
        assert!(!state.sessions.contains_key("s1"));
        assert!(state.sessions.contains_key("s2"));
        assert!(!state.blob_images.contains_key("blob-s1"));
        assert!(!state.blob_failures.contains_key("blob-s1"));
        assert!(!state.checked_blobs.contains("blob-s1"));
        assert!(!state.visual_scenes.contains_key("scene-1"));
        assert!(!state.visual_pan.contains_key("vis-1"));
        assert!(!state.visual_zoom.contains_key("vis-1"));
        assert!(!state.visual_local.contains_key("vis-1:n:tab"));
        assert!(!state.visual_queries.contains_key("vis-1:rows"));
        assert!(!state.expanded.contains("work/b1"));
        assert!(
            state.expanded.contains("inspector:more"),
            "global UI disclosure keys must survive session eviction"
        );

        // Late in-flight event for evicted s1 must be ignored without re-creating or reattaching s1.
        state.event(
            ClientEvent::Notification {
                method: "_reirin/session/event".into(),
                params: json!({"session_id": "s1", "seq": 2, "type": "status", "status": {"phase": "idle", "label": ""}}),
            },
            &mut tx,
        );
        assert!(!state.sessions.contains_key("s1"));
        assert!(work_rx.try_recv().is_err());

        // s3 lands; give s2 a pending interaction and switch to s4: s2 must stay protected!
        state.apply_snapshot("s3".into(), minimal_snapshot("s3", json!([]), json!([])));
        state
            .sessions
            .get_mut("s2")
            .unwrap()
            .snapshot
            .as_mut()
            .unwrap()["interactions"] =
            json!([{"interaction_id": "i1", "kind": "permission", "scope": "turn"}]);
        state.dispatch(Action::Attach("s4".into()), &mut tx);
        let works: Vec<Work> = work_rx.try_iter().collect();
        assert!(
            state.sessions.contains_key("s2"),
            "session with pending interactions must not be evicted"
        );
        assert!(
            !state.sessions.contains_key("s3"),
            "non-protected inactive session should be evicted instead"
        );
        assert!(
            works
                .iter()
                .any(|w| matches!(w, Work::Detach(id) if id == "s3"))
        );
    }

    #[test]
    fn superseded_visual_scenes_are_evicted_and_history_is_capped() {
        let mut state = State {
            demo: true,
            ..State::default()
        };
        let mut tx = Tx::default();
        state.apply_snapshot(
            "s".into(),
            minimal_snapshot(
                "s",
                json!([
                    {"block_id": "v1", "kind": "visual", "created_at_ms": 1, "visual_id": "vis-1",
                     "title": "V1", "summary": "", "placement": "inline", "mode": "passive",
                     "state_rev": 1, "has_script": false, "closed": false, "scene_blob_id": "scene-v1"}
                ]),
                json!([]),
            ),
        );
        state.insert_visual_scene("scene-v1".into(), json!({"type": "text", "text": "old"}));
        assert!(state.visual_scenes.contains_key("scene-v1"));

        // Visual advances to scene-v2: scene-v1 is superseded and evicted in prepare_visuals().
        state.event(
            ClientEvent::Notification {
                method: "_reirin/session/event".into(),
                params: json!({
                    "session_id": "s",
                    "seq": 2,
                    "type": "visual_state_changed",
                    "visual_id": "vis-1",
                    "state_rev": 2,
                    "scene_blob_id": "scene-v2"
                }),
            },
            &mut tx,
        );
        assert!(!state.visual_scenes.contains_key("scene-v1"));

        // History caps at MAX_HISTORY_ENTRIES (500).
        for i in 0..(MAX_HISTORY_ENTRIES + 25) {
            state.composer.replace_text(format!("prompt-{i}"));
            state.dispatch(Action::Submit("prompt"), &mut tx);
        }
        assert_eq!(state.history.len(), MAX_HISTORY_ENTRIES);
        assert_eq!(state.history.first().map(String::as_str), Some("prompt-25"));
        assert_eq!(
            state.history.last().map(String::as_str),
            Some(format!("prompt-{}", MAX_HISTORY_ENTRIES + 24).as_str())
        );
        assert_eq!(state.history_index, MAX_HISTORY_ENTRIES);
    }

    #[test]
    fn lazy_copy_block_and_fence_resolve_text_from_active_and_detail_views() {
        let mut state = State::default();
        let fence_md = "Intro\n\n```rust\nfn hi() {}\n```\n";
        state.apply_snapshot(
            "s".into(),
            minimal_snapshot(
                "s",
                json!([
                    {"block_id": "a1", "kind": "assistant", "created_at_ms": 1,
                     "text": fence_md, "streaming": false}
                ]),
                json!([]),
            ),
        );
        let found = state.find_copy_block(Some("s"), "a1").unwrap();
        assert_eq!(
            crate::views::transcript::block_text(found).as_deref(),
            Some(fence_md)
        );
        let start = fence_md.find("```rust").unwrap();
        assert_eq!(
            crate::views::transcript::block_fence_text(found, "text", start).as_deref(),
            Some("fn hi() {}\n")
        );

        // Detail child view resolves its own blocks lazily too.
        state.surface = "detail".into();
        state.detail_child = Some(json!({
            "blocks": [
                {"block_id": "child-b1", "kind": "user", "text": "child prompt"}
            ]
        }));
        let child_block = state.find_copy_block(Some("s"), "child-b1").unwrap();
        assert_eq!(
            crate::views::transcript::block_text(child_block).as_deref(),
            Some("child prompt")
        );
    }
}
