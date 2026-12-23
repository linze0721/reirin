//! Prototype Canvas (`surface == "whiteboard"`):
//! A tldraw Make Real / Figma-style interactive prototyping surface.
//! Users sketch rough wireframe boxes and freehand red-pen annotations on a centered
//! Desktop/Mobile Artboard while speaking and pointing with a virtual laser; Reirin's
//! animated virtual cursor realizes those rough boxes into live, clickable high-fidelity
//! UI components right inside the Artboard, then hands off to real project code.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use base64::Engine;
use rune::{
    Color, Cursor, Drag, El, Icon, Key, KeyEvent, LineCap, Path as RunePath, Phase, Shape,
    TextEdit, TextStyle, Tx, WheelEvent, col, edit_access, el, icon, row, text,
};
use rune_kit::{Kit, TextInput};
use serde_json::{Value, json};

use super::paper::{self, Button, IconButton, PillTone, Segmented, Size, Variant};
use crate::app::{Action, State};
use crate::theme::{Paper, layout};

pub(crate) const PROMPT_FIELD: &str = "whiteboard:prompt";
pub(crate) const ASR_URL_FIELD: &str = "whiteboard:asr_url";

const LASER_TTL_MS: u64 = 3200;
const CHROME_H: f32 = 34.0;

static MIC_ICON: Icon = Icon {
    name: "reirin-wb-mic",
    view: 16.0,
    body: r#"<rect x="6" y="2.5" width="4" height="7" rx="2" stroke="currentColor" stroke-width="1.25" fill="none"/><path d="M4 8.2C4 10.4 5.8 12 8 12C10.2 12 12 10.4 12 8.2M8 12V14M6 14H10" stroke="currentColor" stroke-width="1.25" stroke-linecap="round" fill="none"/>"#,
};
static STOP_ICON: Icon = Icon {
    name: "reirin-wb-stop",
    view: 16.0,
    body: r#"<rect x="4.5" y="4.5" width="7" height="7" rx="1.5" fill="currentColor"/>"#,
};
static PIN_ICON: Icon = Icon {
    name: "reirin-wb-pin",
    view: 16.0,
    body: r#"<path d="M6 2.5H10L9.3 6.5L11.5 9H4.5L6.7 6.5Z" stroke="currentColor" stroke-width="1.2" stroke-linejoin="round" fill="none"/><path d="M8 9V13.5" stroke="currentColor" stroke-width="1.2" stroke-linecap="round"/>"#,
};
static UNDO_ICON: Icon = Icon {
    name: "reirin-wb-undo",
    view: 16.0,
    body: r#"<path d="M6 4.5L3 7.5L6 10.5M3.5 7.5H9.5C11.4 7.5 13 9.1 13 11" stroke="currentColor" stroke-width="1.25" stroke-linecap="round" stroke-linejoin="round" fill="none"/>"#,
};
static REDO_ICON: Icon = Icon {
    name: "reirin-wb-redo",
    view: 16.0,
    body: r#"<path d="M10 4.5L13 7.5L10 10.5M12.5 7.5H6.5C4.6 7.5 3 9.1 3 11" stroke="currentColor" stroke-width="1.25" stroke-linecap="round" stroke-linejoin="round" fill="none"/>"#,
};
static SPARK_ICON: Icon = Icon {
    name: "reirin-wb-spark",
    view: 16.0,
    body: r#"<path d="M8 2.2L9.4 6.6L13.8 8L9.4 9.4L8 13.8L6.6 9.4L2.2 8L6.6 6.6Z" stroke="currentColor" stroke-width="1.2" stroke-linejoin="round" fill="none"/>"#,
};
static CODE_ICON: Icon = Icon {
    name: "reirin-wb-code",
    view: 16.0,
    body: r#"<path d="M5.5 4.5L2.5 8L5.5 11.5M10.5 4.5L13.5 8L10.5 11.5M9 3.5L7 12.5" stroke="currentColor" stroke-width="1.25" stroke-linecap="round" stroke-linejoin="round" fill="none"/>"#,
};
pub(crate) static BOARD_ICON: Icon = Icon {
    name: "reirin-wb-board",
    view: 16.0,
    body: r#"<rect x="2.2" y="2.8" width="11.6" height="9.4" rx="1.6" stroke="currentColor" stroke-width="1.2" fill="none"/><path d="M5 14L6.8 12.2M11 14L9.2 12.2M5 6.4H8.5M5 8.8H11" stroke="currentColor" stroke-width="1.2" stroke-linecap="round"/>"#,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum WhiteboardTool {
    #[default]
    Select,
    Box,
    Pen,
    Laser,
}

#[derive(Clone, Debug)]
enum DragAction {
    Pan {
        start_pan: [f32; 2],
    },
    MoveBox {
        id: String,
        orig_x: f32,
        orig_y: f32,
    },
    ResizeBox {
        id: String,
        orig_w: f32,
        orig_h: f32,
    },
    CreateBox {
        start_ab: [f32; 2],
    },
    Freehand,
}

/// Client-side Prototype Canvas interaction & animation state.
pub struct WhiteboardLocal {
    pub board: Value,
    pub tool: WhiteboardTool,
    pub selected_box_id: Option<String>,
    pub pan: [f32; 2],
    pub zoom: f32,
    pub cursor_pos: [f32; 2],
    pub cursor_target: [f32; 2],
    pub laser_pos: Option<[f32; 2]>,
    pub laser_at: Option<Instant>,
    pub rubber_band: Option<[f32; 4]>,
    pub active_stroke: Vec<[f32; 2]>,
    pub drag_box_override: Option<(String, [f32; 4])>,
    drag: Option<DragAction>,
    /// Live interactive prototype state per region (selected tab/sidebar item, toggles).
    pub proto_active_index: BTreeMap<String, usize>,
    pub proto_toast: Option<(String, Instant)>,
    pub show_asr_editor: bool,
    pub codraw_busy: bool,
    pub transcribe_busy: bool,
    pub implement_busy: bool,
    pub status_note: Option<String>,
    pub recording: bool,
    pub record_started: Option<Instant>,
    record_child: Option<Child>,
    record_path: Option<PathBuf>,
    pub last_tick: Instant,
}

impl Default for WhiteboardLocal {
    fn default() -> Self {
        Self {
            board: json!({
                "rev": 0,
                "title": "Untitled Prototype",
                "can_undo": false,
                "can_redo": false,
                "artboard": {
                    "preset": "desktop",
                    "width": 1120.0,
                    "height": 680.0,
                    "route": "app / prototype",
                    "mode": "sketch",
                    "show_annotations": true
                },
                "boxes": [],
                "strokes": [],
                "edges": [],
                "user_pointer": { "x": 0.0, "y": 0.0, "active": false, "tool": "select" },
                "agent_cursor": { "x": 240.0, "y": 160.0, "target_x": 240.0, "target_y": 160.0, "visible": false, "status": "idle", "label": "" },
                "transcript": []
            }),
            tool: WhiteboardTool::Box,
            selected_box_id: None,
            pan: [44.0, 50.0],
            zoom: 0.90,
            cursor_pos: [240.0, 160.0],
            cursor_target: [240.0, 160.0],
            laser_pos: None,
            laser_at: None,
            rubber_band: None,
            active_stroke: Vec::new(),
            drag_box_override: None,
            drag: None,
            proto_active_index: BTreeMap::new(),
            proto_toast: None,
            show_asr_editor: false,
            codraw_busy: false,
            transcribe_busy: false,
            implement_busy: false,
            status_note: None,
            recording: false,
            record_started: None,
            record_child: None,
            record_path: None,
            last_tick: Instant::now(),
        }
    }
}

impl Drop for WhiteboardLocal {
    fn drop(&mut self) {
        self.stop_recorder_child();
    }
}

impl WhiteboardLocal {
    pub fn apply_board(&mut self, board: Value, fields: &mut BTreeMap<String, TextEdit>) {
        if !board.is_object() {
            return;
        }
        let ac = &board["agent_cursor"];
        if ac.is_object() {
            let tx = num(&ac["target_x"])
                .or_else(|| num(&ac["x"]))
                .unwrap_or(self.cursor_target[0]);
            let ty = num(&ac["target_y"])
                .or_else(|| num(&ac["y"]))
                .unwrap_or(self.cursor_target[1]);
            if self.board["agent_cursor"]["visible"] != true && ac["visible"] == true {
                self.cursor_pos = [
                    num(&ac["x"]).unwrap_or(tx - 60.0),
                    num(&ac["y"]).unwrap_or(ty - 40.0),
                ];
            }
            self.cursor_target = [tx, ty];
        }
        if let Some(url) = board["asr_url"].as_str() {
            let entry = fields
                .entry(ASR_URL_FIELD.into())
                .or_insert_with(|| TextEdit::new(""));
            if entry.text.is_empty() && !entry.focused {
                entry.replace_text(url);
            }
        }
        if let Some(sel) = &self.selected_box_id {
            let exists = board["boxes"]
                .as_array()
                .is_some_and(|arr| arr.iter().any(|b| b["id"].as_str() == Some(sel.as_str())));
            if !exists {
                self.selected_box_id = None;
            }
        }
        self.board = board;
    }

    pub fn is_prototype_mode(&self) -> bool {
        self.board["artboard"]["mode"].as_str() == Some("prototype")
    }

    pub fn artboard_size(&self) -> [f32; 2] {
        let ab = &self.board["artboard"];
        [
            num(&ab["width"]).unwrap_or(1120.0).clamp(320.0, 1920.0),
            num(&ab["height"]).unwrap_or(680.0).clamp(400.0, 1400.0),
        ]
    }

    pub fn find_box(&self, id: &str) -> Option<&Value> {
        self.board["boxes"]
            .as_array()?
            .iter()
            .find(|b| b["id"].as_str() == Some(id))
    }

    pub fn hit_test_world(&self, wx: f32, wy: f32) -> Option<String> {
        let boxes = self.board["boxes"].as_array()?;
        let mut best: Option<(&str, f32)> = None;
        for b in boxes {
            let (x, y, w, h) = box_rect(b);
            if wx >= x && wx <= x + w && wy >= y && wy <= y + h {
                let area = w * h;
                if best.is_none_or(|(_, ba)| area <= ba)
                    && let Some(id) = b["id"].as_str()
                {
                    best = Some((id, area));
                }
            }
        }
        best.map(|(id, _)| id.to_owned())
    }

    pub fn tick(&mut self, now: Instant, tx: &mut Tx) -> bool {
        let dt = now
            .saturating_duration_since(self.last_tick)
            .as_secs_f32()
            .clamp(0.001, 0.1);
        self.last_tick = now;

        let mut active = false;
        let dx = self.cursor_target[0] - self.cursor_pos[0];
        let dy = self.cursor_target[1] - self.cursor_pos[1];
        if (dx * dx + dy * dy).sqrt() > 0.5 {
            let alpha = 1.0 - (-12.0 * dt).exp();
            self.cursor_pos[0] += dx * alpha;
            self.cursor_pos[1] += dy * alpha;
            active = true;
        } else {
            self.cursor_pos = self.cursor_target;
        }

        let agent_status = self.board["agent_cursor"]["status"]
            .as_str()
            .unwrap_or("idle");
        if matches!(agent_status, "thinking" | "drawing")
            || self.codraw_busy
            || self.transcribe_busy
        {
            active = true;
        }

        if let Some(at) = self.laser_at {
            if now.saturating_duration_since(at).as_millis() as u64 >= LASER_TTL_MS {
                self.laser_at = None;
                self.laser_pos = None;
                active = true;
            } else {
                active = true;
            }
        }

        if let Some((_, at)) = &self.proto_toast {
            if now.saturating_duration_since(*at).as_millis() >= 2200 {
                self.proto_toast = None;
                active = true;
            } else {
                active = true;
            }
        }

        if self.recording {
            active = true;
        }

        if active {
            tx.wake_after(Duration::from_millis(16));
        }
        active
    }

    pub fn start_recording(&mut self) -> Result<(), String> {
        if self.recording {
            return Ok(());
        }
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_millis());
        let path = std::env::temp_dir().join(format!("reirin-wb-voice-{stamp}.wav"));
        let child = spawn_audio_recorder(&path)?;
        self.record_child = Some(child);
        self.record_path = Some(path);
        self.recording = true;
        self.record_started = Some(Instant::now());
        self.status_note = Some("Recording...".into());
        Ok(())
    }

    pub fn stop_recording(&mut self) -> Result<Vec<u8>, String> {
        self.recording = false;
        self.record_started = None;
        self.stop_recorder_child();
        let path = self
            .record_path
            .take()
            .ok_or_else(|| "No active recording".to_owned())?;
        let bytes = std::fs::read(&path).map_err(|e| format!("Audio read failed: {e}"))?;
        let _ = std::fs::remove_file(&path);
        if bytes.len() < 64 {
            return Err("Recorded audio clip was empty".into());
        }
        Ok(bytes)
    }

    fn stop_recorder_child(&mut self) {
        if let Some(mut child) = self.record_child.take() {
            #[cfg(unix)]
            {
                let pid = child.id().to_string();
                let _ = Command::new("kill")
                    .args(["-INT", &pid])
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status();
            }
            for _ in 0..20 {
                if let Ok(Some(_)) = child.try_wait() {
                    return;
                }
                std::thread::sleep(Duration::from_millis(25));
            }
            let _ = child.kill();
            let _ = child.wait();
        }
    }

    pub fn active_pointer_context(&self) -> (Option<[f32; 2]>, Option<String>) {
        if let Some(pos) = self.laser_pos {
            let hit = self.hit_test_world(pos[0], pos[1]);
            return (Some(pos), hit.or_else(|| self.selected_box_id.clone()));
        }
        if let Some(sel) = &self.selected_box_id
            && let Some(b) = self.find_box(sel)
        {
            let (x, y, w, h) = box_rect(b);
            return (Some([x + w * 0.5, y + h * 0.5]), Some(sel.clone()));
        }
        let up = &self.board["user_pointer"];
        if up["active"] == true
            && let (Some(x), Some(y)) = (num(&up["x"]), num(&up["y"]))
        {
            return (
                Some([x, y]),
                up["target_box_id"].as_str().map(str::to_owned),
            );
        }
        (None, None)
    }
}

fn spawn_audio_recorder(output_path: &Path) -> Result<Child, String> {
    let out = output_path.to_string_lossy().into_owned();
    #[cfg(target_os = "macos")]
    let attempts: &[(&str, Vec<String>)] = &[
        (
            "ffmpeg",
            vec![
                "-y".into(),
                "-f".into(),
                "avfoundation".into(),
                "-i".into(),
                ":0".into(),
                "-ac".into(),
                "1".into(),
                "-ar".into(),
                "16000".into(),
                "-c:a".into(),
                "pcm_s16le".into(),
                out.clone(),
            ],
        ),
        (
            "sox",
            vec![
                "-d".into(),
                "-c".into(),
                "1".into(),
                "-r".into(),
                "16000".into(),
                "-b".into(),
                "16".into(),
                out.clone(),
            ],
        ),
    ];
    #[cfg(target_os = "linux")]
    let attempts: &[(&str, Vec<String>)] = &[
        (
            "arecord",
            vec![
                "-f".into(),
                "S16_LE".into(),
                "-r".into(),
                "16000".into(),
                "-c".into(),
                "1".into(),
                out.clone(),
            ],
        ),
        (
            "ffmpeg",
            vec![
                "-y".into(),
                "-f".into(),
                "pulse".into(),
                "-i".into(),
                "default".into(),
                "-ac".into(),
                "1".into(),
                "-ar".into(),
                "16000".into(),
                "-c:a".into(),
                "pcm_s16le".into(),
                out.clone(),
            ],
        ),
    ];
    #[cfg(target_os = "windows")]
    let attempts: &[(&str, Vec<String>)] = &[(
        "ffmpeg",
        vec![
            "-y".into(),
            "-f".into(),
            "dshow".into(),
            "-i".into(),
            "audio=default".into(),
            "-ac".into(),
            "1".into(),
            "-ar".into(),
            "16000".into(),
            "-c:a".into(),
            "pcm_s16le".into(),
            out.clone(),
        ],
    )];

    for (bin, args) in attempts {
        if let Ok(mut child) = Command::new(bin)
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        {
            std::thread::sleep(Duration::from_millis(60));
            if matches!(child.try_wait(), Ok(None)) {
                return Ok(child);
            }
        }
    }
    Err("No microphone detected (use text input below or upload WAV)".into())
}

pub(crate) fn encode_wav_transcribe_params(
    session_id: Option<&str>,
    wav_bytes: &[u8],
    asr_url: Option<&str>,
    pointer: Option<[f32; 2]>,
    bound_box_id: Option<&str>,
) -> Value {
    let wav_b64 = base64::engine::general_purpose::STANDARD.encode(wav_bytes);
    let mut params = json!({
        "wav_b64": wav_b64,
        "language": "auto",
        "polish": true,
        "auto_codraw": true,
    });
    if let Some(sid) = session_id {
        params["session_id"] = json!(sid);
    }
    if let Some(url) = asr_url.filter(|u| !u.trim().is_empty()) {
        params["asr_url"] = json!(url.trim());
    }
    if let Some([px, py]) = pointer {
        params["pointer_x"] = json!(px);
        params["pointer_y"] = json!(py);
    }
    if let Some(bid) = bound_box_id {
        params["bound_box_id"] = json!(bid);
    }
    params
}

pub(crate) fn on_key(s: &mut State, key: &KeyEvent, tx: &mut Tx) -> bool {
    let any_focused =
        s.fields.values().any(|f| f.focused) || s.search.focused || s.composer.focused;
    if any_focused {
        return false;
    }
    let plain = !key.mods.cmd && !key.mods.ctrl && !key.mods.alt;
    let cmd = key.mods.cmd || key.mods.ctrl;
    match &key.key {
        Key::Text(t) if plain && t.eq_ignore_ascii_case("v") => {
            s.whiteboard.tool = WhiteboardTool::Select;
            true
        }
        Key::Text(t) if plain && t.eq_ignore_ascii_case("r") => {
            s.whiteboard.tool = WhiteboardTool::Box;
            true
        }
        Key::Text(t) if plain && t.eq_ignore_ascii_case("d") => {
            s.whiteboard.tool = WhiteboardTool::Pen;
            true
        }
        Key::Text(t) if plain && t.eq_ignore_ascii_case("p") => {
            s.whiteboard.tool = WhiteboardTool::Laser;
            true
        }
        Key::Text(t) if cmd && key.mods.shift && t.eq_ignore_ascii_case("z") => {
            s.dispatch(Action::WhiteboardMutate(json!({"op": "redo"})), tx);
            true
        }
        Key::Text(t) if cmd && t.eq_ignore_ascii_case("z") => {
            s.dispatch(Action::WhiteboardMutate(json!({"op": "undo"})), tx);
            true
        }
        Key::Backspace | Key::Delete if plain => {
            if let Some(id) = s.whiteboard.selected_box_id.clone() {
                s.dispatch(
                    Action::WhiteboardMutate(json!({"op": "delete_box", "id": id})),
                    tx,
                );
                return true;
            }
            false
        }
        _ => false,
    }
}

/// Main Prototype Canvas surface (spacious full-bleed stage, zero right-hand form clutter).
pub fn render(s: &State, k: &'static Kit, p: Paper) -> El {
    col()
        .key("whiteboard-surface")
        .w_full()
        .grow(1.0)
        .min_h(0.0)
        .fill(p.bg)
        .child(top_bar(s, k, p))
        .child(paper::hairline_h(k))
        .children(
            s.whiteboard
                .show_asr_editor
                .then(|| asr_editor_bar(s, k, p)),
        )
        .child(stage_viewport(s, k, p))
        .child(paper::hairline_h(k))
        .child(voice_capsule(s, k, p))
}

fn top_bar(s: &State, k: &'static Kit, p: Paper) -> El {
    let board = &s.whiteboard.board;
    let ab = &board["artboard"];
    let preset = ab["preset"].as_str().unwrap_or("desktop");
    let is_proto = s.whiteboard.is_prototype_mode();
    let can_undo = board["can_undo"].as_bool().unwrap_or(false);
    let can_redo = board["can_redo"].as_bool().unwrap_or(false);
    let has_asr = board["asr_url"]
        .as_str()
        .is_some_and(|u| !u.trim().is_empty());
    let has_boxes = board["boxes"].as_array().is_some_and(|a| !a.is_empty());
    let has_strokes = board["strokes"].as_array().is_some_and(|a| !a.is_empty());

    let mode_seg = Segmented::new(
        &[
            s.tr("whiteboard.mode_sketch"),
            s.tr("whiteboard.mode_proto"),
        ],
        Some(if is_proto { 1 } else { 0 }),
    )
    .size(Size::Small)
    .on_pick(|s: &mut State, idx: usize, tx: &mut Tx| {
        let mode = if idx == 1 { "prototype" } else { "sketch" };
        let show_ann = idx == 0;
        if s.demo {
            s.whiteboard.board["artboard"]["mode"] = json!(mode);
            s.whiteboard.board["artboard"]["show_annotations"] = json!(show_ann);
        } else {
            s.dispatch(
                Action::WhiteboardMutate(json!({
                    "op": "set_artboard",
                    "mode": mode,
                    "show_annotations": show_ann
                })),
                tx,
            );
        }
    })
    .build(k)
    .key("wb-mode-seg");

    let device_seg = Segmented::new(
        &[
            s.tr("whiteboard.device_desktop"),
            s.tr("whiteboard.device_mobile"),
        ],
        Some(if preset == "mobile" { 1 } else { 0 }),
    )
    .size(Size::Small)
    .on_pick(|s: &mut State, idx: usize, tx: &mut Tx| {
        let next = if idx == 1 { "mobile" } else { "desktop" };
        if s.demo {
            s.whiteboard.board["artboard"]["preset"] = json!(next);
            s.whiteboard.board["artboard"]["width"] = json!(if idx == 1 { 390.0 } else { 1120.0 });
            s.whiteboard.board["artboard"]["height"] = json!(if idx == 1 { 760.0 } else { 680.0 });
        } else {
            s.dispatch(
                Action::WhiteboardMutate(json!({"op": "set_artboard", "preset": next})),
                tx,
            );
        }
    })
    .build(k)
    .key("wb-device-seg");

    let tool_idx = match s.whiteboard.tool {
        WhiteboardTool::Select => 0,
        WhiteboardTool::Box => 1,
        WhiteboardTool::Pen => 2,
        WhiteboardTool::Laser => 3,
    };
    let tool_seg = Segmented::new(
        &[
            s.tr("whiteboard.tool_select"),
            s.tr("whiteboard.tool_box"),
            s.tr("whiteboard.tool_pen"),
            s.tr("whiteboard.tool_laser"),
        ],
        Some(tool_idx),
    )
    .size(Size::Small)
    .on_pick(|s: &mut State, idx: usize, _tx: &mut Tx| {
        s.whiteboard.tool = match idx {
            1 => WhiteboardTool::Box,
            2 => WhiteboardTool::Pen,
            3 => WhiteboardTool::Laser,
            _ => WhiteboardTool::Select,
        };
    })
    .build(k)
    .key("wb-tools");

    row()
        .key("wb-toolbar")
        .w_full()
        .px(14.0)
        .py(8.0)
        .gap(8.0)
        .center_y()
        .fill(p.surface)
        .child(mode_seg)
        .child(device_seg)
        .child(el().w(6.0))
        .children((!is_proto).then_some(tool_seg))
        .children((!is_proto && has_strokes).then(|| {
            Button::new(s.tr("whiteboard.clear_strokes"))
                .variant(Variant::Quiet)
                .size(Size::Small)
                .on_press_tx(|s: &mut State, tx: &mut Tx| {
                    s.dispatch(Action::WhiteboardMutate(json!({"op": "clear_strokes"})), tx);
                })
                .build(k)
                .key("wb-clear-strokes")
        }))
        .child(
            row()
                .gap(2.0)
                .child(
                    IconButton::new(&UNDO_ICON)
                        .variant(Variant::Quiet)
                        .size(Size::Small)
                        .disabled(!can_undo)
                        .label(s.tr("surface.undo"))
                        .on_press_tx(|s: &mut State, tx: &mut Tx| {
                            s.dispatch(Action::WhiteboardMutate(json!({"op": "undo"})), tx)
                        })
                        .build(k)
                        .key("wb-undo"),
                )
                .child(
                    IconButton::new(&REDO_ICON)
                        .variant(Variant::Quiet)
                        .size(Size::Small)
                        .disabled(!can_redo)
                        .label(s.tr("whiteboard.redo"))
                        .on_press_tx(|s: &mut State, tx: &mut Tx| {
                            s.dispatch(Action::WhiteboardMutate(json!({"op": "redo"})), tx)
                        })
                        .build(k)
                        .key("wb-redo"),
                ),
        )
        .child(el().grow(1.0))
        .child(
            Button::new(if has_asr {
                s.tr("whiteboard.asr_connected")
            } else {
                s.tr("whiteboard.asr_setup")
            })
            .variant(Variant::Quiet)
            .size(Size::Small)
            .on_press(|s: &mut State| {
                s.whiteboard.show_asr_editor = !s.whiteboard.show_asr_editor;
            })
            .build(k)
            .key("wb-asr-btn"),
        )
        .child(
            Button::new(if s.whiteboard.codraw_busy {
                s.tr("whiteboard.rendering_proto")
            } else {
                s.tr("whiteboard.render_proto")
            })
            .variant(Variant::Secondary)
            .size(Size::Small)
            .icon(&SPARK_ICON)
            .disabled(s.whiteboard.codraw_busy || !has_boxes)
            .on_press_tx(|s: &mut State, tx: &mut Tx| {
                let extra = s
                    .fields
                    .get(PROMPT_FIELD)
                    .map(|f| f.text.trim().to_owned())
                    .unwrap_or_default();
                s.dispatch(
                    Action::WhiteboardCodraw {
                        instruction: extra,
                        pointer: None,
                        bound_box_id: None,
                        full_prototype: true,
                    },
                    tx,
                );
            })
            .build(k)
            .key("wb-render-proto"),
        )
        .child(
            Button::new(if s.whiteboard.implement_busy {
                s.tr("whiteboard.implementing")
            } else {
                s.tr("whiteboard.implement")
            })
            .variant(Variant::Primary)
            .size(Size::Small)
            .icon(&CODE_ICON)
            .disabled(s.whiteboard.implement_busy || !has_boxes)
            .on_press_tx(|s: &mut State, tx: &mut Tx| {
                let extra = s
                    .fields
                    .get(PROMPT_FIELD)
                    .map(|f| f.text.trim().to_owned())
                    .filter(|t| !t.is_empty());
                s.dispatch(Action::WhiteboardImplement { instruction: extra }, tx);
            })
            .build(k)
            .key("wb-implement"),
        )
}

fn asr_editor_bar(s: &State, k: &'static Kit, p: Paper) -> El {
    let edit = s.fields.get(ASR_URL_FIELD).unwrap_or(&s.search);
    row()
        .key("wb-asr-bar")
        .w_full()
        .px(14.0)
        .py(6.0)
        .gap(8.0)
        .center_y()
        .fill(p.bg)
        .child(
            text(s.tr("whiteboard.asr_label"))
                .font(k.ty.small)
                .color(p.muted),
        )
        .child(
            TextInput::new(edit)
                .placeholder("http://host:18100")
                .label(s.tr("whiteboard.asr_label"))
                .height(28.0)
                .width(None)
                .on_edit(edit_access(|s: &mut State| {
                    s.fields
                        .entry(ASR_URL_FIELD.into())
                        .or_insert_with(|| TextEdit::new(""))
                }))
                .build(k)
                .grow(1.0)
                .max_w(420.0)
                .key("wb-asr-input"),
        )
        .child(
            Button::new(s.tr("common.save"))
                .variant(Variant::Secondary)
                .size(Size::Small)
                .on_press_tx(|s: &mut State, tx: &mut Tx| {
                    let url = s
                        .fields
                        .get(ASR_URL_FIELD)
                        .map(|f| f.text.trim().to_owned())
                        .unwrap_or_default();
                    s.whiteboard.show_asr_editor = false;
                    s.dispatch(
                        Action::WhiteboardMutate(json!({"op": "set_asr_url", "url": url})),
                        tx,
                    );
                })
                .build(k)
                .key("wb-asr-save"),
        )
}

fn stage_viewport(s: &State, k: &'static Kit, p: Paper) -> El {
    let z = s.whiteboard.zoom;
    let pan = s.whiteboard.pan;
    let [ab_w, ab_h] = s.whiteboard.artboard_size();
    let frame_w = ab_w * z;
    let frame_h = (ab_h + CHROME_H) * z;
    let is_proto = s.whiteboard.is_prototype_mode();
    let show_ann = s.whiteboard.board["artboard"]["show_annotations"]
        .as_bool()
        .unwrap_or(!is_proto);
    let preset = s.whiteboard.board["artboard"]["preset"]
        .as_str()
        .unwrap_or("desktop");
    let route = s.whiteboard.board["artboard"]["route"]
        .as_str()
        .unwrap_or("app / prototype");

    let boxes = s.whiteboard.board["boxes"]
        .as_array()
        .map_or(&[][..], Vec::as_slice);
    let strokes = s.whiteboard.board["strokes"]
        .as_array()
        .map_or(&[][..], Vec::as_slice);

    // Subtle dot backdrop on the infinite drafting table.
    let bg_w = (frame_w + 600.0).max(1400.0);
    let bg_h = (frame_h + 400.0).max(900.0);
    let mut dots = Shape::new();
    let step = (26.0 * z).max(16.0);
    let mut gy = step;
    while gy < bg_h {
        let mut gx = step;
        while gx < bg_w {
            dots = dots.fill(dot_quad(gx, gy, 1.0), p.border.alpha(0.65));
            gx += step;
        }
        gy += step;
    }

    // Build Artboard window chrome (Desktop traffic-lights + route pill, or Mobile status bar).
    let chrome = if preset == "mobile" {
        row()
            .w_full()
            .h(CHROME_H * z)
            .px(14.0)
            .center_y()
            .justify_between()
            .fill(p.surface)
            .child(text("9:41").font(TextStyle::new(11.0, 600.0)).color(p.text))
            .child(el().w(68.0).h(14.0).radius(99.0).fill(p.text.alpha(0.14)))
            .child(text("5G  100%").font(k.ty.small).color(p.muted))
    } else {
        row()
            .w_full()
            .h(CHROME_H * z)
            .px(12.0)
            .gap(8.0)
            .center_y()
            .fill(mix_color(p.bg, p.surface, 0.45))
            .child(
                row()
                    .gap(5.0)
                    .child(el().w(9.0).h(9.0).radius(99.0).fill(p.error.alpha(0.65)))
                    .child(el().w(9.0).h(9.0).radius(99.0).fill(p.warning.alpha(0.65)))
                    .child(el().w(9.0).h(9.0).radius(99.0).fill(p.success.alpha(0.65))),
            )
            .child(
                el().grow(1.0)
                    .h(20.0)
                    .max_w(320.0)
                    .px(10.0)
                    .radius(6.0)
                    .fill(p.surface)
                    .border(layout::HAIRLINE, p.border)
                    .justify_center()
                    .child(text(route).font(k.ty.small).color(p.muted).truncate()),
            )
            .child(el().grow(1.0))
            .child(paper::pill(
                k,
                if is_proto {
                    PillTone::Success
                } else {
                    PillTone::Neutral
                },
                if is_proto {
                    s.tr("whiteboard.live_badge")
                } else {
                    s.tr("whiteboard.sketch_badge")
                },
            ))
    };

    // Sort regions by area descending so parent containers sit behind nested children.
    let mut order: Vec<usize> = (0..boxes.len()).collect();
    order.sort_by(|&a, &b| {
        let ra = box_rect(&boxes[a]);
        let rb = box_rect(&boxes[b]);
        (rb.2 * rb.3)
            .partial_cmp(&(ra.2 * ra.3))
            .unwrap_or(std::cmp::Ordering::Equal)
    });

    // Artboard inner canvas holding all regions + strokes + laser + agent virtual cursor.
    let mut artboard_body = el()
        .key("wb-artboard-body")
        .w(ab_w * z)
        .h(ab_h * z)
        .fill(p.surface)
        .clip_rounded(0.0);

    if boxes.is_empty() && strokes.is_empty() {
        artboard_body = artboard_body.child(
            col()
                .items_center()
                .gap(8.0)
                .px(24.0)
                .py(18.0)
                .radius(layout::CARD_RADIUS)
                .fill(p.bg.alpha(0.8))
                .border(layout::HAIRLINE, p.border)
                .child(
                    text(s.tr("whiteboard.empty_title"))
                        .font(k.ty.ui_medium)
                        .color(p.text),
                )
                .child(
                    text(s.tr("whiteboard.empty_hint"))
                        .font(k.ty.small)
                        .color(p.muted),
                )
                .absolute(
                    (ab_w * z * 0.5 - 240.0).max(20.0),
                    (ab_h * z * 0.5 - 50.0).max(20.0),
                ),
        );
    }

    for idx in order {
        artboard_body = artboard_body.child(render_region(s, k, p, &boxes[idx], z, is_proto));
    }

    // Hand-drawn freehand strokes & rubber-band sketch overlay.
    let mut overlay = Shape::new();
    if show_ann {
        for st in strokes {
            if let Some(pts) = st["points"].as_array()
                && pts.len() >= 2
            {
                let mut path = RunePath::new();
                let mut started = false;
                for pt in pts {
                    if let (Some(x), Some(y)) = (pt.get(0).and_then(num), pt.get(1).and_then(num)) {
                        if !started {
                            path = path.move_to([x * z, y * z]);
                            started = true;
                        } else {
                            path = path.line_to([x * z, y * z]);
                        }
                    }
                }
                if started {
                    let col = if st["color"].as_str() == Some("ink") {
                        p.text.alpha(0.75)
                    } else {
                        p.accent.alpha(0.88)
                    };
                    let w = num(&st["width"]).unwrap_or(2.6) * z;
                    overlay = overlay.stroke_path(&path, w, LineCap::Round, col);
                }
            }
        }
    }
    if s.whiteboard.active_stroke.len() >= 2 {
        let mut path = RunePath::new().move_to([
            s.whiteboard.active_stroke[0][0] * z,
            s.whiteboard.active_stroke[0][1] * z,
        ]);
        for pt in &s.whiteboard.active_stroke[1..] {
            path = path.line_to([pt[0] * z, pt[1] * z]);
        }
        overlay = overlay.stroke_path(&path, 2.8 * z, LineCap::Round, p.accent);
    }
    if let Some([rx, ry, rw, rh]) = s.whiteboard.rubber_band {
        overlay = draw_dashed_rect(overlay, rx * z, ry * z, rw * z, rh * z, p.accent, 6.0);
        let fill_rect = RunePath::new()
            .move_to([rx * z, ry * z])
            .line_to([(rx + rw) * z, ry * z])
            .line_to([(rx + rw) * z, (ry + rh) * z])
            .line_to([rx * z, (ry + rh) * z])
            .close();
        overlay = overlay.fill_path(&fill_rect, p.accent.alpha(0.08));
    }

    artboard_body = artboard_body.child(
        el().w(ab_w * z)
            .h(ab_h * z)
            .shape(overlay)
            .absolute(0.0, 0.0),
    );

    // Laser pointer pulsing ripple overlay.
    if let (Some([lx, ly]), Some(at)) = (s.whiteboard.laser_pos, s.whiteboard.laser_at) {
        let elapsed_ms = Instant::now().saturating_duration_since(at).as_millis() as f32;
        let t = (elapsed_ms / LASER_TTL_MS as f32).clamp(0.0, 1.0);
        let alpha = (1.0 - t).powf(1.4);
        let pulse_r = 10.0 + (elapsed_ms * 0.03).sin().abs() * 11.0;
        let laser = Shape::new()
            .fill(
                circle_poly(28.0, 28.0, pulse_r),
                p.accent.alpha(0.24 * alpha),
            )
            .fill(circle_poly(28.0, 28.0, 5.5), p.accent.alpha(alpha));
        artboard_body = artboard_body.child(
            el().w(56.0)
                .h(56.0)
                .shape(laser)
                .absolute(lx * z - 28.0, ly * z - 28.0),
        );
    }

    // 60fps Animated Agent Virtual Cursor!
    let ac = &s.whiteboard.board["agent_cursor"];
    if ac["visible"].as_bool().unwrap_or(false) || s.whiteboard.codraw_busy {
        artboard_body = artboard_body.child(render_agent_cursor(s, p, ac, z));
    }

    // Interactive prototype micro-toast feedback inside the bottom-right of the Artboard.
    if let Some((msg, _)) = &s.whiteboard.proto_toast {
        artboard_body = artboard_body.child(
            el().px(12.0)
                .py(6.0)
                .radius(99.0)
                .fill(p.text)
                .child(text(msg.clone()).font(k.ty.small).color(p.surface))
                .absolute((ab_w * z - 220.0).max(16.0), (ab_h * z - 44.0).max(16.0)),
        );
    }

    // Drag interactions on the Artboard surface itself (Box draw / Freehand Pen / Laser / Pan).
    artboard_body = artboard_body.on_drag(move |s: &mut State, d: &mut Drag, tx: &mut Tx| {
        if s.whiteboard.is_prototype_mode() {
            return;
        }
        let z = s.whiteboard.zoom.max(0.25);
        let ax = (d.x / z).clamp(0.0, s.whiteboard.artboard_size()[0]);
        let ay = (d.y / z).clamp(0.0, s.whiteboard.artboard_size()[1]);
        match s.whiteboard.tool {
            WhiteboardTool::Laser => {
                s.whiteboard.laser_pos = Some([ax, ay]);
                s.whiteboard.laser_at = Some(Instant::now());
                if d.phase == Phase::Down || d.phase == Phase::Up {
                    s.dispatch(
                        Action::WhiteboardMutate(json!({
                            "op": "pointer_ping",
                            "x": ax,
                            "y": ay,
                            "tool": "laser",
                            "active": true
                        })),
                        tx,
                    );
                }
                tx.wake_after(Duration::from_millis(16));
            }
            WhiteboardTool::Pen => {
                if d.phase == Phase::Down {
                    s.whiteboard.drag = Some(DragAction::Freehand);
                    s.whiteboard.active_stroke = vec![[ax, ay]];
                } else if matches!(s.whiteboard.drag, Some(DragAction::Freehand)) {
                    let should_push = s.whiteboard.active_stroke.last().is_none_or(|last| {
                        let dx = ax - last[0];
                        let dy = ay - last[1];
                        dx * dx + dy * dy >= 16.0
                    });
                    if should_push && s.whiteboard.active_stroke.len() < 400 {
                        s.whiteboard.active_stroke.push([ax, ay]);
                    }
                    if d.phase == Phase::Up {
                        s.whiteboard.drag = None;
                        let pts = std::mem::take(&mut s.whiteboard.active_stroke);
                        if !d.cancelled() && pts.len() >= 2 {
                            s.dispatch(
                                Action::WhiteboardMutate(json!({
                                    "op": "add_stroke",
                                    "color": "accent",
                                    "width": 2.8,
                                    "points": pts
                                })),
                                tx,
                            );
                        }
                    }
                }
            }
            WhiteboardTool::Box => {
                if d.phase == Phase::Down {
                    s.whiteboard.drag = Some(DragAction::CreateBox { start_ab: [ax, ay] });
                    s.whiteboard.rubber_band = Some([ax, ay, 12.0, 12.0]);
                } else if let Some(DragAction::CreateBox { start_ab }) = s.whiteboard.drag.clone() {
                    let x0 = start_ab[0].min(ax);
                    let y0 = start_ab[1].min(ay);
                    let w = (ax - start_ab[0]).abs().max(24.0);
                    let h = (ay - start_ab[1]).abs().max(24.0);
                    if d.phase == Phase::Move {
                        s.whiteboard.rubber_band = Some([x0, y0, w, h]);
                    } else if d.phase == Phase::Up {
                        s.whiteboard.drag = None;
                        s.whiteboard.rubber_band = None;
                        if !d.cancelled() {
                            let count = s.whiteboard.board["boxes"].as_array().map_or(0, Vec::len);
                            s.dispatch(
                                Action::WhiteboardMutate(json!({
                                    "op": "upsert_box",
                                    "title": format!("区域 #{}", count + 1),
                                    "fidelity": "wireframe",
                                    "ui_kind": "wireframe",
                                    "x": x0,
                                    "y": y0,
                                    "w": w.max(110.0),
                                    "h": h.max(60.0)
                                })),
                                tx,
                            );
                        }
                    }
                }
            }
            WhiteboardTool::Select => {
                if d.phase == Phase::Down {
                    s.whiteboard.selected_box_id = None;
                    s.whiteboard.drag = Some(DragAction::Pan {
                        start_pan: s.whiteboard.pan,
                    });
                } else if let Some(DragAction::Pan { start_pan }) = s.whiteboard.drag.clone() {
                    if !d.cancelled() {
                        s.whiteboard.pan = [start_pan[0] + d.dx, start_pan[1] + d.dy];
                    }
                    if d.phase == Phase::Up {
                        s.whiteboard.drag = None;
                    }
                }
            }
        }
    });

    let artboard_frame = col()
        .key("wb-artboard-frame")
        .w(frame_w)
        .h(frame_h)
        .radius(if preset == "mobile" { 26.0 } else { 12.0 })
        .fill(p.surface)
        .border(1.2, p.border_strong)
        .clip_rounded(if preset == "mobile" { 26.0 } else { 12.0 })
        .child(chrome)
        .child(paper::hairline_h(k))
        .child(artboard_body);

    // Sleek floating contextual pill for the selected box (replaces bulky right inspector!).
    let selection_pill = (!is_proto)
        .then_some(s.whiteboard.selected_box_id.as_deref())
        .flatten()
        .and_then(|id| s.whiteboard.find_box(id))
        .map(|b| floating_selection_pill(s, k, p, b));

    let cursor_style = if is_proto {
        Cursor::Default
    } else {
        match s.whiteboard.tool {
            WhiteboardTool::Select => Cursor::Default,
            WhiteboardTool::Box | WhiteboardTool::Pen | WhiteboardTool::Laser => Cursor::Crosshair,
        }
    };

    col()
        .key("wb-stage")
        .grow(1.0)
        .w_full()
        .min_h(0.0)
        .clip_rounded(0.0)
        .cursor(cursor_style)
        .child(el().w(bg_w).h(bg_h).shape(dots).absolute(0.0, 0.0))
        .child(artboard_frame.absolute(pan[0], pan[1]))
        .children(selection_pill)
        .on_wheel(|s: &mut State, e: WheelEvent, _tx: &mut Tx| {
            if e.mods.cmd || e.mods.ctrl {
                s.whiteboard.zoom = (s.whiteboard.zoom * (1.0 + e.dy / 240.0)).clamp(0.45, 1.8);
            } else {
                s.whiteboard.pan[0] += e.dx;
                s.whiteboard.pan[1] += e.dy;
            }
            true
        })
}

fn floating_selection_pill(s: &State, k: &'static Kit, p: Paper, b: &Value) -> El {
    let id = b["id"].as_str().unwrap_or("").to_owned();
    let num_val = b["num"].as_u64().unwrap_or(0);
    let title = b["title"].as_str().unwrap_or("Region");
    let pinned = b["pinned"].as_bool().unwrap_or(false);
    let fidelity = b["fidelity"].as_str().unwrap_or("wireframe");
    let voice_count = b["voice_notes"].as_array().map_or(0, Vec::len);

    let id_pin = id.clone();
    let id_fid = id.clone();
    let id_del = id.clone();
    let next_fid = if fidelity == "realized" {
        "wireframe"
    } else {
        "realized"
    };

    row()
        .key("wb-selection-pill")
        .px(10.0)
        .py(5.0)
        .gap(8.0)
        .center_y()
        .radius(99.0)
        .fill(p.raised)
        .border(layout::HAIRLINE, p.border_strong)
        .child(paper::pill(k, PillTone::Accent, format!("#{num_val}")))
        .child(text(title).font(k.ty.ui_compact).color(p.text))
        .children(
            (voice_count > 0)
                .then(|| paper::pill(k, PillTone::Neutral, format!("{voice_count} 语音"))),
        )
        .child(
            Button::new(if fidelity == "realized" {
                s.tr("whiteboard.as_wireframe")
            } else {
                s.tr("whiteboard.as_ui")
            })
            .variant(Variant::Quiet)
            .size(Size::Mini)
            .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                s.dispatch(
                    Action::WhiteboardMutate(json!({
                        "op": "upsert_box",
                        "id": id_fid,
                        "fidelity": next_fid
                    })),
                    tx,
                );
            })
            .build(k)
            .key("wb-sel-fidelity"),
        )
        .child(
            Button::new(if pinned {
                s.tr("whiteboard.pinned")
            } else {
                s.tr("whiteboard.pin")
            })
            .variant(if pinned {
                Variant::Secondary
            } else {
                Variant::Quiet
            })
            .size(Size::Mini)
            .icon(&PIN_ICON)
            .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                s.dispatch(
                    Action::WhiteboardMutate(json!({
                        "op": "pin_box",
                        "id": id_pin,
                        "pinned": !pinned
                    })),
                    tx,
                );
            })
            .build(k)
            .key("wb-sel-pin"),
        )
        .child(
            Button::new(s.tr("whiteboard.delete_box"))
                .variant(Variant::Destructive)
                .size(Size::Mini)
                .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                    s.dispatch(
                        Action::WhiteboardMutate(json!({"op": "delete_box", "id": id_del})),
                        tx,
                    );
                })
                .build(k)
                .key("wb-sel-del"),
        )
        .absolute(44.0, 10.0)
}

/// Renders one region inside the Artboard:
/// either a rough low-fidelity dashed Wireframe box OR a real interactive UI component!
fn render_region(s: &State, k: &'static Kit, p: Paper, b: &Value, z: f32, is_proto: bool) -> El {
    let id = b["id"].as_str().unwrap_or("").to_owned();
    let num_val = b["num"].as_u64().unwrap_or(0);
    let title = b["title"].as_str().unwrap_or("Sketch");
    let fidelity = b["fidelity"].as_str().unwrap_or("wireframe");
    let ui_kind = b["ui_kind"].as_str().unwrap_or("wireframe");
    let pinned = b["pinned"].as_bool().unwrap_or(false);
    let spec = &b["ui_spec"];

    let (x, y, w, h) = if let Some((oid, rect)) = &s.whiteboard.drag_box_override {
        if oid == &id {
            (rect[0], rect[1], rect[2], rect[3])
        } else {
            box_rect(b)
        }
    } else {
        box_rect(b)
    };
    let rw = (w * z).max(48.0);
    let rh = (h * z).max(36.0);

    let selected = !is_proto && s.whiteboard.selected_box_id.as_deref() == Some(id.as_str());
    let is_agent_target =
        s.whiteboard.board["agent_cursor"]["active_box_id"].as_str() == Some(id.as_str());

    let content = if fidelity == "wireframe" || ui_kind == "wireframe" {
        render_wireframe_box(k, p, num_val, title, b, rw, rh, selected)
    } else {
        render_realized_ui(s, k, p, &id, ui_kind, title, spec, rw, rh, is_proto)
    };

    let mut container = el()
        .key(format!("wb-region-{id}"))
        .w(rw)
        .h(rh)
        .radius(8.0)
        .clip_rounded(8.0)
        .child(content);

    // Subtle selection / agent-drawing outline and corner badge in Sketch mode.
    if !is_proto {
        if selected {
            container = container.border(1.8, p.accent);
        } else if is_agent_target {
            container = container.border(1.8, p.success);
        }
        if fidelity == "realized" {
            let tag_w = if pinned { 42.0 } else { 28.0 };
            let tag_row = row()
                .gap(3.0)
                .px(5.0)
                .py(1.0)
                .radius(4.0)
                .fill(if selected {
                    p.accent
                } else {
                    p.text.alpha(0.62)
                })
                .child(
                    text(format!("#{num_val}"))
                        .font(TextStyle::new(9.5, 600.0))
                        .color(p.surface),
                )
                .children(pinned.then(|| icon(&PIN_ICON, 9.5).color(p.surface)));
            container = container.child(tag_row.absolute((rw - tag_w - 6.0).max(4.0), 5.0));
        }

        // Bottom-right resize handle when selected.
        let id_resize = id.clone();
        let (orig_x, orig_y, orig_w, orig_h) = (x, y, w, h);
        container = container.child(
            el().key(format!("wb-resize-{id}"))
                .w(12.0)
                .h(12.0)
                .radius(3.0)
                .fill(if selected {
                    p.accent
                } else {
                    Color::TRANSPARENT
                })
                .cursor(Cursor::Grab)
                .absolute((rw - 12.0).max(0.0), (rh - 12.0).max(0.0))
                .on_drag(move |s: &mut State, d: &mut Drag, tx: &mut Tx| {
                    let z = s.whiteboard.zoom.max(0.25);
                    if d.phase == Phase::Down {
                        s.whiteboard.selected_box_id = Some(id_resize.clone());
                        s.whiteboard.drag = Some(DragAction::ResizeBox {
                            id: id_resize.clone(),
                            orig_w,
                            orig_h,
                        });
                    } else if let Some(DragAction::ResizeBox { id, orig_w, orig_h }) =
                        s.whiteboard.drag.clone()
                    {
                        let nw = (orig_w + d.dx / z).max(80.0);
                        let nh = (orig_h + d.dy / z).max(44.0);
                        if d.phase == Phase::Move {
                            s.whiteboard.drag_box_override = Some((id, [orig_x, orig_y, nw, nh]));
                        } else if d.phase == Phase::Up {
                            s.whiteboard.drag = None;
                            s.whiteboard.drag_box_override = None;
                            if !d.cancelled() {
                                s.dispatch(
                                    Action::WhiteboardMutate(json!({
                                        "op": "move_box",
                                        "id": id,
                                        "x": orig_x,
                                        "y": orig_y,
                                        "w": nw,
                                        "h": nh
                                    })),
                                    tx,
                                );
                            }
                        }
                    }
                }),
        );

        let id_drag = id.clone();
        container = container.on_drag(move |s: &mut State, d: &mut Drag, tx: &mut Tx| {
            let z = s.whiteboard.zoom.max(0.25);
            match s.whiteboard.tool {
                WhiteboardTool::Laser => {
                    let ax = orig_x + d.x / z;
                    let ay = orig_y + d.y / z;
                    s.whiteboard.laser_pos = Some([ax, ay]);
                    s.whiteboard.laser_at = Some(Instant::now());
                    s.whiteboard.selected_box_id = Some(id_drag.clone());
                    if d.phase == Phase::Down || d.phase == Phase::Up {
                        s.dispatch(
                            Action::WhiteboardMutate(json!({
                                "op": "pointer_ping",
                                "x": ax,
                                "y": ay,
                                "tool": "laser",
                                "active": true,
                                "target_box_id": id_drag
                            })),
                            tx,
                        );
                    }
                    tx.wake_after(Duration::from_millis(16));
                }
                WhiteboardTool::Pen => {
                    let ax = orig_x + d.x / z;
                    let ay = orig_y + d.y / z;
                    if d.phase == Phase::Down {
                        s.whiteboard.drag = Some(DragAction::Freehand);
                        s.whiteboard.active_stroke = vec![[ax, ay]];
                    } else if matches!(s.whiteboard.drag, Some(DragAction::Freehand)) {
                        if s.whiteboard.active_stroke.len() < 400 {
                            s.whiteboard.active_stroke.push([ax, ay]);
                        }
                        if d.phase == Phase::Up {
                            s.whiteboard.drag = None;
                            let pts = std::mem::take(&mut s.whiteboard.active_stroke);
                            if !d.cancelled() && pts.len() >= 2 {
                                s.dispatch(
                                    Action::WhiteboardMutate(json!({
                                        "op": "add_stroke",
                                        "color": "accent",
                                        "width": 2.8,
                                        "points": pts
                                    })),
                                    tx,
                                );
                            }
                        }
                    }
                }
                WhiteboardTool::Select | WhiteboardTool::Box => {
                    if d.phase == Phase::Down {
                        s.whiteboard.selected_box_id = Some(id_drag.clone());
                        s.whiteboard.drag = Some(DragAction::MoveBox {
                            id: id_drag.clone(),
                            orig_x,
                            orig_y,
                        });
                    } else if let Some(DragAction::MoveBox { id, orig_x, orig_y }) =
                        s.whiteboard.drag.clone()
                    {
                        let nx = (orig_x + d.dx / z).max(0.0);
                        let ny = (orig_y + d.dy / z).max(0.0);
                        if d.phase == Phase::Move {
                            s.whiteboard.drag_box_override = Some((id, [nx, ny, orig_w, orig_h]));
                        } else if d.phase == Phase::Up {
                            s.whiteboard.drag = None;
                            s.whiteboard.drag_box_override = None;
                            if !d.cancelled() && (d.dx.abs() > 2.0 || d.dy.abs() > 2.0) {
                                s.dispatch(
                                    Action::WhiteboardMutate(json!({
                                        "op": "move_box",
                                        "id": id,
                                        "x": nx,
                                        "y": ny
                                    })),
                                    tx,
                                );
                            }
                        }
                    }
                }
            }
        });
    }

    container.absolute(x * z, y * z)
}

/// Low-fidelity dashed wireframe sketch box — looks unmistakably like an unfinished prototype area.
#[allow(clippy::too_many_arguments)]
fn render_wireframe_box(
    k: &Kit,
    p: Paper,
    num_val: u64,
    title: &str,
    b: &Value,
    rw: f32,
    rh: f32,
    selected: bool,
) -> El {
    let notes = b["notes"].as_str().unwrap_or("");
    let voice_note = b["voice_notes"]
        .as_array()
        .and_then(|a| a.last())
        .and_then(|v| v["text"].as_str());
    let border_col = if selected {
        p.accent
    } else {
        p.muted.alpha(0.75)
    };
    let mut dash = draw_dashed_rect(Shape::new(), 1.5, 1.5, rw - 3.0, rh - 3.0, border_col, 7.0);
    // Faint wireframe diagonal cross-lines in corners to evoke hand-drawn UI placeholders.
    let cross = RunePath::new()
        .move_to([10.0, 10.0])
        .line_to([rw - 10.0, rh - 10.0])
        .move_to([rw - 10.0, 10.0])
        .line_to([10.0, rh - 10.0]);
    dash = dash.stroke_path(&cross, 0.8, LineCap::Round, p.border.alpha(0.55));

    el().w(rw)
        .h(rh)
        .fill(mix_color(p.bg, p.surface, 0.55))
        .child(el().w(rw).h(rh).shape(dash).absolute(0.0, 0.0))
        .child(
            col()
                .w(rw)
                .h(rh)
                .padding(12.0)
                .gap(6.0)
                .justify_center()
                .items_center()
                .child(
                    row()
                        .gap(6.0)
                        .center_y()
                        .child(paper::pill(k, PillTone::Accent, format!("#{num_val}")))
                        .child(text(title).font(k.ty.ui_medium).color(p.text)),
                )
                .children(voice_note.map(|vn| {
                    el().px(10.0)
                        .py(4.0)
                        .radius(99.0)
                        .fill(p.surface)
                        .border(layout::HAIRLINE, p.accent.alpha(0.5))
                        .child(
                            text(format!("\"{vn}\""))
                                .font(k.ty.small)
                                .color(p.accent)
                                .truncate(),
                        )
                }))
                .children(
                    (voice_note.is_none() && !notes.is_empty())
                        .then(|| text(notes).font(k.ty.small).color(p.muted).wrap()),
                ),
        )
}

/// High-fidelity realized UI Prototype Component Renderer!
/// Renders real navigation bars, sidebars, KPI strips, charts, card grids, forms, tables, and chats.
#[allow(clippy::too_many_arguments)]
fn render_realized_ui(
    s: &State,
    k: &'static Kit,
    p: Paper,
    id: &str,
    ui_kind: &str,
    title: &str,
    spec: &Value,
    rw: f32,
    rh: f32,
    is_proto: bool,
) -> El {
    let active_idx = s.whiteboard.proto_active_index.get(id).copied();
    match ui_kind {
        "navbar" => render_ui_navbar(k, p, id, title, spec, rw, rh, active_idx, is_proto),
        "sidebar" => render_ui_sidebar(k, p, id, title, spec, rw, rh, active_idx, is_proto),
        "hero" => render_ui_hero(k, p, title, spec, rw, rh, is_proto),
        "kpi_row" => render_ui_kpi_row(k, p, spec, rw, rh),
        "card_grid" => render_ui_card_grid(k, p, spec, rw, rh, is_proto),
        "chart" => render_ui_chart(k, p, title, spec, rw, rh),
        "form" => render_ui_form(k, p, title, spec, rw, rh, is_proto),
        "table" => render_ui_table(k, p, title, spec, rw, rh),
        "chat" => render_ui_chat(k, p, title, spec, rw, rh),
        "modal" => render_ui_modal(k, p, title, spec, rw, rh, is_proto),
        _ => col()
            .w(rw)
            .h(rh)
            .padding(14.0)
            .gap(6.0)
            .fill(p.surface)
            .border(layout::HAIRLINE, p.border)
            .radius(8.0)
            .child(text(title).font(k.ty.ui_medium).color(p.text))
            .child(
                text(spec["subtitle"].as_str().unwrap_or(""))
                    .font(k.ty.small)
                    .color(p.muted),
            ),
    }
}

#[allow(clippy::too_many_arguments)]
fn render_ui_navbar(
    k: &'static Kit,
    p: Paper,
    id: &str,
    title: &str,
    spec: &Value,
    rw: f32,
    rh: f32,
    active_override: Option<usize>,
    is_proto: bool,
) -> El {
    let brand = spec["brand"].as_str().unwrap_or(title);
    let tabs = spec["tabs"].as_array().map_or(&[][..], Vec::as_slice);
    let active = active_override.unwrap_or(spec["active_tab"].as_u64().unwrap_or(0) as usize);
    let search = spec["search"].as_str().filter(|s| !s.is_empty());
    let cta = spec["cta"].as_str().filter(|s| !s.is_empty());

    row()
        .w(rw)
        .h(rh)
        .px(16.0)
        .gap(16.0)
        .center_y()
        .fill(p.surface)
        .border(layout::HAIRLINE, p.border)
        .radius(8.0)
        .child(
            row()
                .gap(8.0)
                .center_y()
                .child(el().w(18.0).h(18.0).radius(5.0).fill(p.accent))
                .child(text(brand).font(TextStyle::new(14.0, 600.0)).color(p.text)),
        )
        .child(
            row()
                .gap(4.0)
                .center_y()
                .children(tabs.iter().enumerate().map(|(i, t)| {
                    let label = t.as_str().unwrap_or("Tab").to_owned();
                    let is_act = i == active;
                    let rid = id.to_owned();
                    let mut item = el()
                        .px(10.0)
                        .py(4.0)
                        .radius(6.0)
                        .fill(if is_act {
                            p.pressed
                        } else {
                            Color::TRANSPARENT
                        })
                        .child(
                            text(label.clone())
                                .font(if is_act {
                                    k.ty.ui_medium
                                } else {
                                    k.ty.ui_compact
                                })
                                .color(if is_act { p.text } else { p.muted }),
                        );
                    if is_proto {
                        item = item.cursor(Cursor::Pointer).on_press(move |s: &mut State| {
                            s.whiteboard.proto_active_index.insert(rid.clone(), i);
                            s.whiteboard.proto_toast =
                                Some((format!("Switched to {label}"), Instant::now()));
                        });
                    }
                    item
                })),
        )
        .child(el().grow(1.0))
        .children(search.map(|ph| {
            el().w(160.0)
                .h(28.0)
                .px(10.0)
                .radius(6.0)
                .fill(p.bg)
                .border(layout::HAIRLINE, p.border)
                .justify_center()
                .child(text(ph).font(k.ty.small).color(p.muted).truncate())
        }))
        .children(cta.map(|lbl| {
            let lbl_owned = lbl.to_owned();
            Button::new(lbl)
                .variant(Variant::Primary)
                .size(Size::Small)
                .on_press(move |s: &mut State| {
                    if s.whiteboard.is_prototype_mode() {
                        s.whiteboard.proto_toast =
                            Some((format!("Action: {lbl_owned}"), Instant::now()));
                    }
                })
                .build(k)
        }))
}

#[allow(clippy::too_many_arguments)]
fn render_ui_sidebar(
    k: &Kit,
    p: Paper,
    id: &str,
    title: &str,
    spec: &Value,
    rw: f32,
    rh: f32,
    active_override: Option<usize>,
    is_proto: bool,
) -> El {
    let brand = spec["brand"].as_str().unwrap_or(title);
    let items = spec["items"].as_array().map_or(&[][..], Vec::as_slice);
    let active = active_override.unwrap_or(spec["active"].as_u64().unwrap_or(0) as usize);
    let footer = spec["footer"].as_str().filter(|s| !s.is_empty());

    col()
        .w(rw)
        .h(rh)
        .padding(12.0)
        .gap(6.0)
        .fill(mix_color(p.bg, p.surface, 0.35))
        .border(layout::HAIRLINE, p.border)
        .radius(8.0)
        .child(
            row()
                .px(6.0)
                .py(4.0)
                .gap(8.0)
                .center_y()
                .child(el().w(14.0).h(14.0).radius(4.0).fill(p.accent))
                .child(text(brand).font(k.ty.ui_medium).color(p.text).truncate()),
        )
        .child(
            col()
                .gap(2.0)
                .grow(1.0)
                .children(items.iter().enumerate().map(|(i, item)| {
                    let label = item.as_str().unwrap_or("Item").to_owned();
                    let is_act = i == active;
                    let rid = id.to_owned();
                    let mut row_el = row()
                        .w_full()
                        .px(8.0)
                        .py(6.0)
                        .gap(8.0)
                        .center_y()
                        .radius(6.0)
                        .fill(if is_act {
                            p.surface
                        } else {
                            Color::TRANSPARENT
                        })
                        .child(el().w(6.0).h(6.0).radius(99.0).fill(if is_act {
                            p.accent
                        } else {
                            p.border_strong
                        }))
                        .child(
                            text(label.clone())
                                .font(if is_act {
                                    k.ty.ui_medium
                                } else {
                                    k.ty.ui_compact
                                })
                                .color(if is_act { p.text } else { p.secondary })
                                .truncate(),
                        );
                    if is_act {
                        row_el = row_el.border(layout::HAIRLINE, p.border);
                    }
                    if is_proto {
                        row_el = row_el
                            .cursor(Cursor::Pointer)
                            .on_press(move |s: &mut State| {
                                s.whiteboard.proto_active_index.insert(rid.clone(), i);
                                s.whiteboard.proto_toast =
                                    Some((format!("Navigated: {label}"), Instant::now()));
                            });
                    }
                    row_el
                })),
        )
        .children(footer.map(|f| {
            row()
                .pt(8.0)
                .px(6.0)
                .gap(8.0)
                .center_y()
                .child(el().w(22.0).h(22.0).radius(99.0).fill(p.accent.alpha(0.25)))
                .child(text(f).font(k.ty.small).color(p.muted).truncate())
        }))
}

fn render_ui_hero(
    k: &'static Kit,
    p: Paper,
    title: &str,
    spec: &Value,
    rw: f32,
    rh: f32,
    is_proto: bool,
) -> El {
    let eyebrow = spec["eyebrow"].as_str().filter(|s| !s.is_empty());
    let heading = spec["heading"].as_str().unwrap_or(title);
    let subtitle = spec["subtitle"].as_str().unwrap_or("");
    let primary = spec["primary_cta"].as_str().filter(|s| !s.is_empty());
    let secondary = spec["secondary_cta"].as_str().filter(|s| !s.is_empty());

    col()
        .w(rw)
        .h(rh)
        .padding(22.0)
        .gap(10.0)
        .justify_center()
        .fill(mix_color(p.surface, p.accent, 0.04))
        .border(layout::HAIRLINE, p.border)
        .radius(8.0)
        .children(eyebrow.map(|e| paper::pill(k, PillTone::Accent, e)))
        .child(
            text(heading)
                .font(TextStyle::new(24.0, 650.0))
                .color(p.text)
                .wrap(),
        )
        .children(
            (!subtitle.is_empty()).then(|| text(subtitle).font(k.ty.ui).color(p.secondary).wrap()),
        )
        .child(
            row()
                .pt(4.0)
                .gap(8.0)
                .children(primary.map(|lbl| {
                    let msg = lbl.to_owned();
                    Button::new(lbl)
                        .variant(Variant::Primary)
                        .size(Size::Small)
                        .on_press(move |s: &mut State| {
                            if is_proto {
                                s.whiteboard.proto_toast =
                                    Some((format!("Clicked {msg}"), Instant::now()));
                            }
                        })
                        .build(k)
                }))
                .children(secondary.map(|lbl| {
                    let msg = lbl.to_owned();
                    Button::new(lbl)
                        .variant(Variant::Secondary)
                        .size(Size::Small)
                        .on_press(move |s: &mut State| {
                            if is_proto {
                                s.whiteboard.proto_toast =
                                    Some((format!("Clicked {msg}"), Instant::now()));
                            }
                        })
                        .build(k)
                })),
        )
}

fn render_ui_kpi_row(k: &Kit, p: Paper, spec: &Value, rw: f32, rh: f32) -> El {
    let items = spec["items"].as_array().map_or(&[][..], Vec::as_slice);
    row()
        .w(rw)
        .h(rh)
        .gap(10.0)
        .children(items.iter().take(4).map(|it| {
            let label = it["label"].as_str().unwrap_or("Metric");
            let value = it["value"].as_str().unwrap_or("0");
            let delta = it["delta"].as_str().filter(|s| !s.is_empty());
            let tone = match it["tone"].as_str() {
                Some("good") => PillTone::Success,
                Some("warn") => PillTone::Warning,
                Some("bad") => PillTone::Danger,
                _ => PillTone::Accent,
            };
            col()
                .grow(1.0)
                .h_full()
                .padding(14.0)
                .gap(6.0)
                .justify_center()
                .radius(8.0)
                .fill(p.surface)
                .border(layout::HAIRLINE, p.border)
                .child(text(label).font(k.ty.small).color(p.muted))
                .child(
                    row()
                        .gap(8.0)
                        .center_y()
                        .child(text(value).font(TextStyle::new(22.0, 650.0)).color(p.text))
                        .children(delta.map(|d| paper::pill(k, tone, d))),
                )
        }))
}

fn render_ui_card_grid(
    k: &'static Kit,
    p: Paper,
    spec: &Value,
    rw: f32,
    rh: f32,
    is_proto: bool,
) -> El {
    let cards = spec["cards"].as_array().map_or(&[][..], Vec::as_slice);
    row()
        .w(rw)
        .h(rh)
        .gap(12.0)
        .children(cards.iter().take(3).enumerate().map(|(i, c)| {
            let ctitle = c["title"].as_str().unwrap_or("Card");
            let sub = c["subtitle"].as_str().unwrap_or("");
            let tag = c["tag"].as_str().filter(|s| !s.is_empty());
            let cta = c["cta"].as_str().filter(|s| !s.is_empty());
            let tint = match i % 3 {
                0 => mix_color(p.surface, p.accent, 0.12),
                1 => mix_color(p.surface, p.success, 0.12),
                _ => mix_color(p.surface, p.warning, 0.12),
            };
            col()
                .grow(1.0)
                .h_full()
                .radius(8.0)
                .fill(p.surface)
                .border(layout::HAIRLINE, p.border)
                .clip_rounded(8.0)
                .child(
                    row()
                        .w_full()
                        .h(52.0)
                        .padding(10.0)
                        .fill(tint)
                        .items_start()
                        .children(tag.map(|t| paper::pill(k, PillTone::Neutral, t))),
                )
                .child(
                    col()
                        .grow(1.0)
                        .padding(12.0)
                        .gap(4.0)
                        .child(text(ctitle).font(k.ty.ui_medium).color(p.text).truncate())
                        .child(text(sub).font(k.ty.small).color(p.muted).wrap().grow(1.0))
                        .children(cta.map(|lbl| {
                            let msg = format!("{ctitle}: {lbl}");
                            Button::new(lbl)
                                .variant(Variant::Secondary)
                                .size(Size::Mini)
                                .on_press(move |s: &mut State| {
                                    if is_proto {
                                        s.whiteboard.proto_toast =
                                            Some((msg.clone(), Instant::now()));
                                    }
                                })
                                .build(k)
                        })),
                )
        }))
}

fn render_ui_chart(k: &Kit, p: Paper, title: &str, spec: &Value, rw: f32, rh: f32) -> El {
    let subtitle = spec["subtitle"].as_str().unwrap_or("");
    let kind = spec["kind"].as_str().unwrap_or("line");
    let pts = spec["points"].as_array().map_or(&[][..], Vec::as_slice);
    let plot_w = (rw - 28.0).max(80.0);
    let plot_h = (rh - 64.0).max(40.0);

    let vals: Vec<f32> = pts.iter().filter_map(|pt| num(&pt["y"])).collect();
    let max_v = vals.iter().copied().fold(1.0f32, f32::max);
    let min_v = vals.iter().copied().fold(0.0f32, f32::min);
    let span = (max_v - min_v).max(1.0);

    let mut shape = Shape::new();
    // Subtle horizontal gridlines.
    for gi in 0..3 {
        let gy = 8.0 + (gi as f32) * (plot_h - 16.0) / 2.0;
        let line = RunePath::new().move_to([0.0, gy]).line_to([plot_w, gy]);
        shape = shape.stroke_path(&line, 1.0, LineCap::Butt, p.border.alpha(0.65));
    }

    if !vals.is_empty() {
        if kind == "bar" {
            let slot = plot_w / vals.len() as f32;
            let bw = (slot * 0.56).max(8.0);
            for (i, v) in vals.iter().enumerate() {
                let bh = ((*v - min_v) / span) * (plot_h - 14.0);
                let bx = i as f32 * slot + (slot - bw) * 0.5;
                let by = plot_h - bh;
                let rect = RunePath::new()
                    .move_to([bx, by])
                    .line_to([bx + bw, by])
                    .line_to([bx + bw, plot_h])
                    .line_to([bx, plot_h])
                    .close();
                shape = shape.fill_path(&rect, p.accent.alpha(0.82));
            }
        } else {
            let step = if vals.len() > 1 {
                (plot_w - 16.0) / (vals.len() - 1) as f32
            } else {
                0.0
            };
            let mut coords = Vec::with_capacity(vals.len());
            for (i, v) in vals.iter().enumerate() {
                let px = 8.0 + i as f32 * step;
                let py = (plot_h - 8.0) - ((*v - min_v) / span) * (plot_h - 18.0);
                coords.push([px, py]);
            }
            if coords.len() >= 2 {
                let mut area = RunePath::new().move_to([coords[0][0], plot_h]);
                let mut line = RunePath::new().move_to(coords[0]);
                for pt in &coords {
                    area = area.line_to(*pt);
                }
                area = area.line_to([coords.last().unwrap()[0], plot_h]).close();
                for pt in &coords[1..] {
                    line = line.line_to(*pt);
                }
                shape = shape.fill_path(&area, p.accent.alpha(0.14)).stroke_path(
                    &line,
                    2.2,
                    LineCap::Round,
                    p.accent,
                );
            }
            for pt in coords {
                shape = shape.fill(circle_poly(pt[0], pt[1], 3.5), p.accent);
            }
        }
    }

    col()
        .w(rw)
        .h(rh)
        .padding(14.0)
        .gap(6.0)
        .fill(p.surface)
        .border(layout::HAIRLINE, p.border)
        .radius(8.0)
        .child(
            row()
                .w_full()
                .justify_between()
                .center_y()
                .child(text(title).font(k.ty.ui_medium).color(p.text))
                .child(text(subtitle).font(k.ty.small).color(p.muted)),
        )
        .child(el().w(plot_w).h(plot_h).shape(shape))
}

fn render_ui_form(
    k: &'static Kit,
    p: Paper,
    title: &str,
    spec: &Value,
    rw: f32,
    rh: f32,
    is_proto: bool,
) -> El {
    let subtitle = spec["subtitle"].as_str().unwrap_or("");
    let fields = spec["fields"].as_array().map_or(&[][..], Vec::as_slice);
    let submit = spec["submit"].as_str().unwrap_or("Submit");

    col()
        .w(rw)
        .h(rh)
        .padding(16.0)
        .gap(10.0)
        .fill(p.surface)
        .border(layout::HAIRLINE, p.border)
        .radius(8.0)
        .child(text(title).font(k.ty.ui_medium).color(p.text))
        .children((!subtitle.is_empty()).then(|| text(subtitle).font(k.ty.small).color(p.muted)))
        .children(fields.iter().take(3).map(|f| {
            let lbl = f["label"].as_str().unwrap_or("Field");
            let ph = f["placeholder"].as_str().unwrap_or("");
            col()
                .w_full()
                .gap(4.0)
                .child(text(lbl).font(k.ty.small).color(p.secondary))
                .child(
                    el().w_full()
                        .h(30.0)
                        .px(10.0)
                        .radius(6.0)
                        .fill(p.bg)
                        .border(layout::HAIRLINE, p.border_strong)
                        .justify_center()
                        .child(text(ph).font(k.ty.small).color(p.muted)),
                )
        }))
        .child(
            Button::new(submit)
                .variant(Variant::Primary)
                .size(Size::Small)
                .on_press(move |s: &mut State| {
                    if is_proto {
                        s.whiteboard.proto_toast = Some(("Form submitted".into(), Instant::now()));
                    }
                })
                .build(k)
                .w_full(),
        )
}

fn render_ui_table(k: &Kit, p: Paper, title: &str, spec: &Value, rw: f32, rh: f32) -> El {
    let cols = spec["columns"].as_array().map_or(&[][..], Vec::as_slice);
    let rows_arr = spec["rows"].as_array().map_or(&[][..], Vec::as_slice);
    col()
        .w(rw)
        .h(rh)
        .padding(14.0)
        .gap(6.0)
        .fill(p.surface)
        .border(layout::HAIRLINE, p.border)
        .radius(8.0)
        .child(text(title).font(k.ty.ui_medium).color(p.text))
        .child(
            row()
                .w_full()
                .py(4.0)
                .gap(8.0)
                .children(cols.iter().map(|c| {
                    text(c.as_str().unwrap_or(""))
                        .font(k.ty.small)
                        .color(p.muted)
                        .grow(1.0)
                        .truncate()
                })),
        )
        .child(paper::hairline_h(k))
        .children(rows_arr.iter().take(5).map(|r| {
            let cells = r.as_array().map_or(&[][..], Vec::as_slice);
            row()
                .w_full()
                .py(5.0)
                .gap(8.0)
                .children(cells.iter().enumerate().map(|(ci, cell)| {
                    let txt = cell.as_str().unwrap_or("");
                    if ci == 2 && !txt.is_empty() {
                        el().grow(1.0).child(paper::pill(k, PillTone::Success, txt))
                    } else {
                        text(txt)
                            .font(k.ty.ui_compact)
                            .color(if ci == 0 { p.text } else { p.secondary })
                            .grow(1.0)
                            .truncate()
                    }
                }))
        }))
}

fn render_ui_chat(k: &Kit, p: Paper, title: &str, spec: &Value, rw: f32, rh: f32) -> El {
    let msgs = spec["messages"].as_array().map_or(&[][..], Vec::as_slice);
    let ph = spec["placeholder"].as_str().unwrap_or("Message...");
    col()
        .w(rw)
        .h(rh)
        .padding(12.0)
        .gap(8.0)
        .fill(p.surface)
        .border(layout::HAIRLINE, p.border)
        .radius(8.0)
        .child(text(title).font(k.ty.ui_medium).color(p.text))
        .child(
            col()
                .grow(1.0)
                .gap(6.0)
                .children(msgs.iter().take(4).map(|m| {
                    let is_user = m["role"].as_str() == Some("user");
                    row()
                        .w_full()
                        .child(el().grow(if is_user { 1.0 } else { 0.0 }))
                        .child(
                            el().max_w(rw * 0.78)
                                .px(10.0)
                                .py(6.0)
                                .radius(10.0)
                                .fill(if is_user { p.accent } else { p.bg })
                                .child(
                                    text(m["text"].as_str().unwrap_or(""))
                                        .font(k.ty.small)
                                        .color(if is_user { p.surface } else { p.text })
                                        .wrap(),
                                ),
                        )
                })),
        )
        .child(
            el().w_full()
                .h(30.0)
                .px(10.0)
                .radius(99.0)
                .fill(p.bg)
                .border(layout::HAIRLINE, p.border_strong)
                .justify_center()
                .child(text(ph).font(k.ty.small).color(p.muted)),
        )
}

fn render_ui_modal(
    k: &'static Kit,
    p: Paper,
    title: &str,
    spec: &Value,
    rw: f32,
    rh: f32,
    is_proto: bool,
) -> El {
    let body = spec["body"].as_str().unwrap_or("");
    let confirm = spec["confirm"].as_str().unwrap_or("Confirm");
    let cancel = spec["cancel"].as_str().unwrap_or("Cancel");
    col()
        .w(rw)
        .h(rh)
        .padding(16.0)
        .gap(10.0)
        .fill(p.raised)
        .border(1.2, p.border_strong)
        .radius(10.0)
        .child(text(title).font(k.ty.ui_medium).color(p.text))
        .child(
            text(body)
                .font(k.ty.small)
                .color(p.secondary)
                .wrap()
                .grow(1.0),
        )
        .child(
            row()
                .w_full()
                .gap(8.0)
                .child(el().grow(1.0))
                .child(
                    Button::new(cancel)
                        .variant(Variant::Quiet)
                        .size(Size::Small)
                        .build(k),
                )
                .child(
                    Button::new(confirm)
                        .variant(Variant::Primary)
                        .size(Size::Small)
                        .on_press(move |s: &mut State| {
                            if is_proto {
                                s.whiteboard.proto_toast =
                                    Some(("Confirmed".into(), Instant::now()));
                            }
                        })
                        .build(k),
                ),
        )
}

fn render_agent_cursor(s: &State, p: Paper, ac: &Value, z: f32) -> El {
    let [cx, cy] = s.whiteboard.cursor_pos;
    let status = ac["status"].as_str().unwrap_or("idle");
    let label = ac["label"].as_str().unwrap_or("");
    let badge_text = if !label.is_empty() {
        format!("reirin · {label}")
    } else if status == "thinking" || s.whiteboard.codraw_busy {
        "reirin · Designing...".to_owned()
    } else {
        "reirin".to_owned()
    };

    let mut ptr = Shape::new();
    if status == "thinking" || status == "drawing" || s.whiteboard.codraw_busy {
        ptr = ptr.fill(circle_poly(6.0, 6.0, 10.0), p.accent.alpha(0.24));
    }
    let arrow = RunePath::new()
        .move_to([2.0, 2.0])
        .line_to([6.5, 19.0])
        .line_to([10.5, 13.5])
        .line_to([17.5, 12.0])
        .close();
    ptr = ptr
        .fill_path(&arrow, p.accent)
        .stroke_path(&arrow, 1.2, LineCap::Round, p.surface);

    row()
        .key("wb-agent-cursor")
        .gap(2.0)
        .child(el().w(22.0).h(22.0).shape(ptr))
        .child(
            el().mt(10.0)
                .px(8.0)
                .py(3.0)
                .radius(99.0)
                .fill(p.accent)
                .child(
                    text(badge_text)
                        .font(TextStyle::new(11.0, 500.0))
                        .color(p.surface),
                ),
        )
        .absolute((cx * z - 2.0).max(0.0), (cy * z - 2.0).max(0.0))
}

fn voice_capsule(s: &State, k: &'static Kit, p: Paper) -> El {
    let prompt_edit = s.fields.get(PROMPT_FIELD).unwrap_or(&s.search);
    let recording = s.whiteboard.recording;
    let busy = s.whiteboard.codraw_busy || s.whiteboard.transcribe_busy;
    let latest_voice = s.whiteboard.board["transcript"]
        .as_array()
        .and_then(|arr| arr.last());
    let last_reply = s.whiteboard.board["last_reply"]
        .as_str()
        .filter(|r| !r.is_empty());

    let subtitle_row =
        (latest_voice.is_some() || last_reply.is_some() || s.whiteboard.status_note.is_some())
            .then(|| {
                row()
                    .w_full()
                    .gap(8.0)
                    .center_y()
                    .children(latest_voice.map(|seg| {
                        let bound = seg["bound_box_id"].as_str().and_then(|bid| {
                            s.whiteboard
                                .find_box(bid)
                                .map(|b| format!("#{}", b["num"].as_u64().unwrap_or(0)))
                        });
                        row()
                            .gap(5.0)
                            .center_y()
                            .children(bound.map(|b| paper::pill(k, PillTone::Accent, b)))
                            .child(
                                text(format!("\"{}\"", seg["text"].as_str().unwrap_or("")))
                                    .font(k.ty.small)
                                    .color(p.text)
                                    .truncate(),
                            )
                    }))
                    .children(last_reply.map(|reply| {
                        row()
                            .gap(4.0)
                            .center_y()
                            .child(paper::pill(k, PillTone::Success, "reirin"))
                            .child(text(reply).font(k.ty.small).color(p.muted).truncate())
                    }))
                    .children(
                        s.whiteboard
                            .status_note
                            .as_deref()
                            .map(|note| text(note).font(k.ty.small).color(p.accent)),
                    )
            });

    col()
        .key("wb-voice-capsule")
        .w_full()
        .px(14.0)
        .py(8.0)
        .gap(6.0)
        .fill(p.surface)
        .children(subtitle_row)
        .child(
            row()
                .w_full()
                .gap(8.0)
                .center_y()
                .child(
                    Button::new(if recording {
                        s.tr("whiteboard.stop_voice")
                    } else if s.whiteboard.transcribe_busy {
                        s.tr("whiteboard.transcribing")
                    } else {
                        s.tr("whiteboard.speak")
                    })
                    .variant(if recording {
                        Variant::Destructive
                    } else {
                        Variant::Secondary
                    })
                    .size(Size::Small)
                    .icon(if recording { &STOP_ICON } else { &MIC_ICON })
                    .disabled(s.whiteboard.transcribe_busy)
                    .on_press_tx(|s: &mut State, tx: &mut Tx| {
                        s.dispatch(Action::WhiteboardToggleMic, tx);
                    })
                    .build(k)
                    .key("wb-mic-btn"),
                )
                .children(recording.then(|| {
                    let secs = s.whiteboard.record_started.map_or(0, |st| {
                        Instant::now().saturating_duration_since(st).as_secs()
                    });
                    paper::pill(k, PillTone::Danger, format!("REC {secs}s"))
                }))
                .child(
                    TextInput::new(prompt_edit)
                        .placeholder(s.tr("whiteboard.prompt_placeholder"))
                        .label(s.tr("whiteboard.prompt_placeholder"))
                        .height(32.0)
                        .width(None)
                        .on_edit(edit_access(|s: &mut State| {
                            s.fields
                                .entry(PROMPT_FIELD.into())
                                .or_insert_with(|| TextEdit::new(""))
                        }))
                        .on_submit(|s: &mut State, tx: &mut Tx| {
                            submit_codraw_prompt(s, tx);
                        })
                        .build(k)
                        .grow(1.0)
                        .key("wb-prompt-input"),
                )
                .child(
                    Button::new(if s.whiteboard.codraw_busy {
                        s.tr("whiteboard.codrawing")
                    } else {
                        s.tr("whiteboard.codraw")
                    })
                    .variant(Variant::Primary)
                    .size(Size::Small)
                    .disabled(busy)
                    .on_press_tx(|s: &mut State, tx: &mut Tx| {
                        submit_codraw_prompt(s, tx);
                    })
                    .build(k)
                    .key("wb-codraw-btn"),
                ),
        )
}

fn submit_codraw_prompt(s: &mut State, tx: &mut Tx) {
    let text = s
        .fields
        .get(PROMPT_FIELD)
        .map(|f| f.text.trim().to_owned())
        .unwrap_or_default();
    if text.is_empty() {
        return;
    }
    if let Some(edit) = s.fields.get_mut(PROMPT_FIELD) {
        edit.replace_text("");
    }
    let (pointer, bound_box_id) = s.whiteboard.active_pointer_context();
    s.dispatch(
        Action::WhiteboardCodraw {
            instruction: text,
            pointer,
            bound_box_id,
            full_prototype: false,
        },
        tx,
    );
}

fn num(v: &Value) -> Option<f32> {
    v.as_f64().map(|n| n as f32)
}

fn box_rect(b: &Value) -> (f32, f32, f32, f32) {
    (
        num(&b["x"]).unwrap_or(20.0),
        num(&b["y"]).unwrap_or(20.0),
        num(&b["w"]).unwrap_or(240.0).max(48.0),
        num(&b["h"]).unwrap_or(120.0).max(36.0),
    )
}

fn mix_color(a: Color, b: Color, t: f32) -> Color {
    let k = t.clamp(0.0, 1.0);
    let inv = 1.0 - k;
    Color {
        r: a.r * inv + b.r * k,
        g: a.g * inv + b.g * k,
        b: a.b * inv + b.b * k,
        a: 1.0,
    }
}

fn dot_quad(cx: f32, cy: f32, r: f32) -> Vec<[f32; 2]> {
    vec![
        [cx - r, cy - r],
        [cx + r, cy - r],
        [cx + r, cy + r],
        [cx - r, cy + r],
    ]
}

fn circle_poly(cx: f32, cy: f32, r: f32) -> Vec<[f32; 2]> {
    const N: usize = 24;
    (0..N)
        .map(|i| {
            let a = (i as f32) * std::f32::consts::TAU / (N as f32);
            [cx + r * a.cos(), cy + r * a.sin()]
        })
        .collect()
}

fn draw_dashed_rect(
    mut shape: Shape,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    color: Color,
    dash: f32,
) -> Shape {
    let sides = [
        ([x, y], [x + w, y]),
        ([x + w, y], [x + w, y + h]),
        ([x + w, y + h], [x, y + h]),
        ([x, y + h], [x, y]),
    ];
    for (a, b) in sides {
        let dx = b[0] - a[0];
        let dy = b[1] - a[1];
        let len = (dx * dx + dy * dy).sqrt();
        if len < 1.0 {
            continue;
        }
        let ux = dx / len;
        let uy = dy / len;
        let mut d = 0.0;
        while d < len {
            let end = (d + dash).min(len);
            let seg = RunePath::new()
                .move_to([a[0] + ux * d, a[1] + uy * d])
                .line_to([a[0] + ux * end, a[1] + uy * end]);
            shape = shape.stroke_path(&seg, 1.5, LineCap::Round, color);
            d += dash * 1.85;
        }
    }
    shape
}

/// Rich tldraw Make Real / Figma Prototype demo showcasing the signature magic:
/// Realized high-fi UI blocks (Navbar, Sidebar, KPI Row, Trend Chart) side-by-side
/// with a user-drawn rough dashed Wireframe box + red-pen circle + active Laser pointer
/// + Reirin's animated virtual cursor drawing live!
pub(crate) fn demo_board() -> Value {
    json!({
        "rev": 9,
        "title": "Pulse Analytics Prototype",
        "can_undo": true,
        "can_redo": false,
        "asr_url": "http://localhost:18100",
        "last_reply": "已把顶部导航、指标卡片和增长趋势图画好，正在把你圈出来的右下角方框变成活跃订单表。",
        "artboard": {
            "preset": "desktop",
            "width": 1120.0,
            "height": 680.0,
            "route": "pulse.app / analytics / overview",
            "mode": "sketch",
            "show_annotations": true
        },
        "boxes": [
            {
                "id": "sidebar",
                "num": 1,
                "x": 16.0,
                "y": 16.0,
                "w": 204.0,
                "h": 648.0,
                "title": "Sidebar",
                "fidelity": "realized",
                "ui_kind": "sidebar",
                "ui_spec": {
                    "brand": "Pulse Studio",
                    "items": ["总览 Overview", "增长漏斗", "实时事件", "客户分层", "团队设置"],
                    "active": 0,
                    "footer": "Alex · Pro Plan"
                },
                "notes": "",
                "pinned": true,
                "owner": "agent",
                "voice_notes": []
            },
            {
                "id": "navbar",
                "num": 2,
                "x": 236.0,
                "y": 16.0,
                "w": 868.0,
                "h": 54.0,
                "title": "Top Navbar",
                "fidelity": "realized",
                "ui_kind": "navbar",
                "ui_spec": {
                    "brand": "Q4 看板",
                    "tabs": ["概览", "转化", "留存", "渠道"],
                    "active_tab": 0,
                    "search": "搜索指标或页面...",
                    "cta": "+ 新建报表"
                },
                "notes": "",
                "pinned": true,
                "owner": "agent",
                "voice_notes": []
            },
            {
                "id": "kpis",
                "num": 3,
                "x": 236.0,
                "y": 86.0,
                "w": 868.0,
                "h": 112.0,
                "title": "KPI Row",
                "fidelity": "realized",
                "ui_kind": "kpi_row",
                "ui_spec": {
                    "items": [
                        {"label": "月经常性收入 (MRR)", "value": "$48.6k", "delta": "+18.4%", "tone": "good"},
                        {"label": "日活用户 (DAU)", "value": "14,280", "delta": "+9.2%", "tone": "good"},
                        {"label": "首屏响应 P95", "value": "42ms", "delta": "-14%", "tone": "accent"}
                    ]
                },
                "notes": "",
                "pinned": false,
                "owner": "agent",
                "voice_notes": []
            },
            {
                "id": "chart",
                "num": 4,
                "x": 236.0,
                "y": 214.0,
                "w": 524.0,
                "h": 244.0,
                "title": "近 7 日活跃趋势",
                "fidelity": "realized",
                "ui_kind": "chart",
                "ui_spec": {
                    "kind": "line",
                    "subtitle": "较上周 +22.4%",
                    "points": [
                        {"x": "Mon", "y": 28},
                        {"x": "Tue", "y": 42},
                        {"x": "Wed", "y": 37},
                        {"x": "Thu", "y": 58},
                        {"x": "Fri", "y": 64},
                        {"x": "Sat", "y": 73},
                        {"x": "Sun", "y": 88}
                    ]
                },
                "notes": "",
                "pinned": false,
                "owner": "agent",
                "voice_notes": []
            },
            {
                "id": "ai_box",
                "num": 5,
                "x": 776.0,
                "y": 214.0,
                "w": 328.0,
                "h": 244.0,
                "title": "AI 洞察助手（草图框）",
                "fidelity": "wireframe",
                "ui_kind": "wireframe",
                "ui_spec": {},
                "notes": "",
                "pinned": false,
                "owner": "user",
                "voice_notes": [
                    {"id": "v1", "text": "右边这块先空着，帮我画成可对话的 AI 洞察卡片", "at_ms": 1000}
                ]
            },
            {
                "id": "table",
                "num": 6,
                "x": 236.0,
                "y": 474.0,
                "w": 868.0,
                "h": 190.0,
                "title": "最近高价值转化",
                "fidelity": "realized",
                "ui_kind": "table",
                "ui_spec": {
                    "columns": ["客户工作区", "负责人", "状态", "金额"],
                    "rows": [
                        ["Linear Studio", "Mia", "已签约", "$4,800/yr"],
                        ["Vercel Labs", "Leo", "试用中", "$2,400/yr"],
                        ["Arc Design", "Sora", "已签约", "$6,200/yr"]
                    ]
                },
                "notes": "",
                "pinned": false,
                "owner": "agent",
                "voice_notes": []
            }
        ],
        "strokes": [
            {
                "id": "s1",
                "color": "accent",
                "width": 2.8,
                "owner": "user",
                "bound_box_id": "ai_box",
                "points": [
                    [788.0, 224.0], [860.0, 218.0], [980.0, 222.0], [1086.0, 240.0],
                    [1094.0, 320.0], [1082.0, 438.0], [940.0, 448.0], [792.0, 440.0],
                    [782.0, 330.0], [788.0, 224.0]
                ]
            }
        ],
        "edges": [],
        "user_pointer": { "x": 935.0, "y": 335.0, "active": true, "tool": "laser", "target_box_id": "ai_box" },
        "agent_cursor": {
            "x": 798.0,
            "y": 258.0,
            "target_x": 798.0,
            "target_y": 258.0,
            "visible": true,
            "status": "drawing",
            "label": "正在生成 AI 洞察卡片",
            "active_box_id": "ai_box"
        },
        "transcript": [
            {
                "id": "v1",
                "text": "右边这块先空着，帮我画成可对话的 AI 洞察卡片",
                "started_ms": 1000,
                "ended_ms": 2400,
                "bound_box_id": "ai_box",
                "pointer_x": 935.0,
                "pointer_y": 335.0
            }
        ]
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hit_test_resolves_regions_on_artboard() {
        let mut wb = WhiteboardLocal::default();
        let mut fields = BTreeMap::new();
        wb.apply_board(demo_board(), &mut fields);
        assert_eq!(wb.hit_test_world(900.0, 320.0).as_deref(), Some("ai_box"));
        assert_eq!(wb.hit_test_world(80.0, 120.0).as_deref(), Some("sidebar"));
        assert_eq!(wb.hit_test_world(5.0, 5.0), None);
    }

    #[test]
    fn encode_wav_transcribe_params_attaches_pointer_and_box_binding() {
        let params = encode_wav_transcribe_params(
            Some("sess-1"),
            b"RIFF\x00\x00\x00\x00WAVE",
            Some("http://127.0.0.1:18100"),
            Some([935.0, 335.0]),
            Some("ai_box"),
        );
        assert_eq!(params["session_id"], "sess-1");
        assert_eq!(params["asr_url"], "http://127.0.0.1:18100");
        assert_eq!(params["bound_box_id"], "ai_box");
        assert_eq!(params["auto_codraw"], true);
        assert!(params["wav_b64"].as_str().is_some_and(|s| !s.is_empty()));
    }
}
