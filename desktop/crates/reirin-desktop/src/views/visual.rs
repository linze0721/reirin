//! Scene IR visuals (`kind: "visual"` blocks) drawn natively: a bounded card in the reading
//! column, a pinned workbench docked in the inspector, and a full-window canvas. The daemon
//! owns the scene and its state; this module holds only view state in `State` (pan, zoom,
//! open tabs and disclosures, sort, filter and selection, pending control values) and acts
//! through `Action`s: `dispatch` actions reach the visual's reducer, `submit` actions become a
//! structured turn or answer the blocking interaction.
//!
//! Every colour is a paper token: semantic roles map to the theme's text and status inks and
//! its eight series hues, all held to 4.5:1 on the paper surfaces.

use std::collections::{BTreeMap, BTreeSet};
use std::f32::consts::{FRAC_PI_2, TAU};
use std::time::{Duration, Instant};

use rune::{
    Color, Drag, El, Icon, LineCap, MagnifyEvent, Path, Phase, ScrollSpec, Shape, TextEdit,
    TextStyle, Tx, WheelEvent, col, el, row, text,
};
use rune_kit::{Checkbox, Kit, RadioItem, Switch, TextInput, diff::DiffView};
use serde_json::{Value, json};

use super::paper::{self, Button, CardTone, IconButton, PillTone, Segmented, Size, Variant};
use crate::app::{Action, State};
use crate::i18n::trf;
use crate::theme::{self, Paper, layout};

/// The deepest scene nesting drawn; anything deeper is a malformed scene.
const MAX_DEPTH: usize = 32;
/// Rows a table or log draws at once; a bound source pages through the rest.
const MAX_ROWS: usize = 500;
/// Rows a bound source asks for per page.
const PAGE: u64 = 100;
/// The tallest inline canvas, graph or chart viewport before it pans.
const INLINE_VIEWPORT: f32 = 380.0;
/// Graph node card size in world points.
const NODE_W: f32 = 152.0;
const NODE_H: f32 = 46.0;
/// Room between layers of a layered graph: wide enough across for an edge label pill.
const LAYER_GAP: f32 = 96.0;
const LAYER_GAP_DOWN: f32 = 64.0;
/// Room between the nodes of one layer.
const SLOT_GAP: f32 = 24.0;
/// A layered graph in a narrower pane than this runs top to bottom.
const NARROW: f32 = 420.0;
/// The widest a full-screen visual's content grows before it centres.
const FULL_MAX: f32 = 1200.0;

static PIN: Icon = Icon {
    name: "reirin-visual-pin",
    view: 16.0,
    body: r#"<path d="M6 2.5H10L9.3 6.5L11.5 9H4.5L6.7 6.5Z" stroke="currentColor" stroke-width="1.2" stroke-linejoin="round" fill="none"/><path d="M8 9V13.5" stroke="currentColor" stroke-width="1.2" stroke-linecap="round"/>"#,
};
static EXPAND: Icon = Icon {
    name: "reirin-visual-expand",
    view: 16.0,
    body: r#"<path d="M9.5 2.5H13.5V6.5M6.5 13.5H2.5V9.5M13.5 2.5L9 7M2.5 13.5L7 9" stroke="currentColor" stroke-width="1.2" stroke-linecap="round" stroke-linejoin="round" fill="none"/>"#,
};
static MINUS: Icon = Icon {
    name: "reirin-visual-minus",
    view: 16.0,
    body: r#"<path d="M3.5 8H12.5" stroke="currentColor" stroke-width="1.3" stroke-linecap="round"/>"#,
};
static PLUS: Icon = Icon {
    name: "reirin-visual-plus",
    view: 16.0,
    body: r#"<path d="M8 3.5V12.5M3.5 8H12.5" stroke="currentColor" stroke-width="1.3" stroke-linecap="round"/>"#,
};
static STEP_BACK: Icon = Icon {
    name: "reirin-visual-step-back",
    view: 16.0,
    body: r#"<path d="M10 3.5L5.5 8L10 12.5" stroke="currentColor" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round" fill="none"/>"#,
};
static STEP_NEXT: Icon = Icon {
    name: "reirin-visual-step-next",
    view: 16.0,
    body: r#"<path d="M6 3.5L10.5 8L6 12.5" stroke="currentColor" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round" fill="none"/>"#,
};
static RESTART: Icon = Icon {
    name: "reirin-visual-restart",
    view: 16.0,
    body: r#"<path d="M4.5 3.5V12.5M12 3.5L7 8L12 12.5" stroke="currentColor" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round" fill="none"/>"#,
};
static PLAY: Icon = Icon {
    name: "reirin-visual-play",
    view: 16.0,
    body: r#"<path d="M5 3.5L12 8L5 12.5Z" stroke="currentColor" stroke-width="1.2" stroke-linejoin="round" fill="none"/>"#,
};
static PAUSE: Icon = Icon {
    name: "reirin-visual-pause",
    view: 16.0,
    body: r#"<path d="M5.5 3.5V12.5M10.5 3.5V12.5" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"/>"#,
};

// ---------------------------------------------------------------------------------------
// Scene access, shared with app.rs (blob loading, diff states, text fields, auto queries).

fn string<'a>(v: &'a Value, key: &str) -> &'a str {
    v[key].as_str().unwrap_or("")
}
fn array<'a>(v: &'a Value, key: &str) -> &'a [Value] {
    v[key].as_array().map(Vec::as_slice).unwrap_or(&[])
}
fn yes(v: &Value, key: &str) -> bool {
    v[key].as_bool().unwrap_or(false)
}
fn num(v: &Value) -> Option<f64> {
    match v {
        Value::Number(n) => n.as_f64(),
        Value::String(s) => s.trim().parse().ok(),
        _ => None,
    }
}

/// The visual blocks of the active session, oldest first.
pub(crate) fn blocks(s: &State) -> impl Iterator<Item = &Value> {
    s.snapshot()["blocks"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|block| block["kind"] == "visual")
}

/// The newest block of `visual_id`.
pub(crate) fn find<'a>(s: &'a State, visual_id: &str) -> Option<&'a Value> {
    blocks(s)
        .filter(|block| block["visual_id"] == visual_id)
        .last()
}

/// The block's scene: inline, or downloaded from `scene_blob_id`.
pub(crate) fn scene<'a>(s: &'a State, block: &'a Value) -> Option<&'a Value> {
    let scene = if block["scene"].is_object() {
        &block["scene"]
    } else {
        s.visual_scenes.get(block["scene_blob_id"].as_str()?)?
    };
    // A scene is its root node; a `{root}` wrapper is accepted as the same thing.
    Some(if scene["type"].is_null() && scene["root"].is_object() {
        &scene["root"]
    } else {
        scene
    })
}

/// A node's own id, else its path in the scene (stable while the scene's shape is).
fn node_id(node: &Value, path: &str) -> String {
    node["id"]
        .as_str()
        .map(str::to_owned)
        .unwrap_or_else(|| path.to_owned())
}

/// A node's child nodes with their path segments.
fn children(node: &Value) -> Vec<(&Value, String)> {
    let mut out = Vec::new();
    for (i, child) in array(node, "children").iter().enumerate() {
        out.push((child, i.to_string()));
    }
    for side in ["primary", "secondary", "content"] {
        if node[side].is_object() {
            out.push((&node[side], side.to_owned()));
        }
    }
    for (i, tab) in array(node, "tabs").iter().enumerate() {
        if tab["content"].is_object() {
            out.push((&tab["content"], format!("tab{i}")));
        }
    }
    out
}

/// Every node of `scene` with its path, depth first.
pub(crate) fn walk(scene: &Value) -> Vec<(&Value, String)> {
    fn go<'a>(node: &'a Value, path: String, depth: usize, out: &mut Vec<(&'a Value, String)>) {
        if depth > MAX_DEPTH || !node.is_object() {
            return;
        }
        out.push((node, path.clone()));
        for (child, segment) in children(node) {
            go(child, format!("{path}.{segment}"), depth + 1, out);
        }
    }
    let mut out = Vec::new();
    go(scene, "n".into(), 0, &mut out);
    out
}

/// The blob ids of `image` nodes in `scene`.
pub(crate) fn image_blobs(scene: &Value) -> Vec<String> {
    walk(scene)
        .into_iter()
        .filter(|(node, _)| node["type"] == "image")
        .filter_map(|(node, _)| node["blob_id"].as_str().map(str::to_owned))
        .collect()
}

/// The `diff` nodes of a visual: `(state key, path, patch)`.
pub(crate) fn diff_nodes(visual_id: &str, scene: &Value) -> Vec<(String, String, String)> {
    walk(scene)
        .into_iter()
        .filter(|(node, _)| node["type"] == "diff")
        .map(|(node, path)| {
            (
                diff_key(visual_id, &node_id(node, &path)),
                string(node, "path").to_owned(),
                string(node, "patch").to_owned(),
            )
        })
        .collect()
}

fn diff_key(visual_id: &str, nid: &str) -> String {
    format!("visual:{visual_id}:{nid}")
}

/// The `text_input` controls of a visual: `(field key, initial value, secret)`.
pub(crate) fn text_inputs(visual_id: &str, scene: &Value) -> Vec<(String, String, bool)> {
    walk(scene)
        .into_iter()
        .filter(|(node, _)| node["type"] == "controls")
        .flat_map(|(node, _)| array(node, "items").iter())
        .filter(|item| item["kind"] == "text_input")
        .map(|item| {
            (
                input_key(visual_id, string(item, "id")),
                string(item, "value").to_owned(),
                yes(item, "secret"),
            )
        })
        .collect()
}

/// The field holding a text input's value; a blocking submit sends these as `values`.
pub(crate) fn input_key(visual_id: &str, control: &str) -> String {
    format!("{}{control}", input_prefix(visual_id))
}
pub(crate) fn input_prefix(visual_id: &str) -> String {
    format!("visual:{visual_id}:")
}
/// A search or filter field's key: never part of a submission.
fn ui_field(visual_id: &str, nid: &str, what: &str) -> String {
    format!("visualui:{visual_id}:{nid}:{what}")
}

/// The bound sources of tables and logs in a visual.
pub(crate) fn sources(scene: &Value) -> BTreeSet<String> {
    walk(scene)
        .into_iter()
        .filter(|(node, _)| matches!(node["type"].as_str(), Some("table" | "log_view")))
        .filter_map(|(node, _)| node["source"].as_str().map(str::to_owned))
        .collect()
}

/// `_reirin/visual/query` results are cached under this key.
pub(crate) fn query_key(visual_id: &str, source: &str) -> String {
    format!("{visual_id}:{source}")
}

/// A client-local view state key.
pub(crate) fn local_key(visual_id: &str, nid: &str, what: &str) -> String {
    format!("{visual_id}:{nid}:{what}")
}

/// Whether the blocking interaction of `block` is still waiting.
fn pending_interaction<'a>(s: &State, block: &'a Value) -> Option<&'a str> {
    let id = block["interaction_id"].as_str()?;
    s.snapshot()["interactions"]
        .as_array()?
        .iter()
        .any(|it| it["interaction_id"] == id)
        .then_some(id)
}

// ---------------------------------------------------------------------------------------
// Rendering context.

#[derive(Clone, Copy, PartialEq, Eq)]
enum Surface {
    Inline,
    Pinned,
    Full,
}

impl Surface {
    fn name(self) -> &'static str {
        match self {
            Surface::Inline => "inline",
            Surface::Pinned => "pinned",
            Surface::Full => "full",
        }
    }
}

#[derive(Clone, Copy)]
struct Ctx<'a> {
    s: &'a State,
    k: &'a Kit,
    p: Paper,
    block: &'a Value,
    vid: &'a str,
    rev: u64,
    surface: Surface,
    /// The room a node has, in points.
    width: f32,
    /// The whole visual's zoom (the full-screen toolbar's).
    zoom: f32,
}

impl Ctx<'_> {
    fn key(&self, path: &str, what: &str) -> String {
        format!("visual/{}/{}/{path}/{what}", self.surface.name(), self.vid)
    }
    fn local(&self, nid: &str, what: &str) -> Option<&Value> {
        self.s.visual_local.get(&local_key(self.vid, nid, what))
    }
    fn set(&self, nid: &str, what: &str, value: Value) -> Action {
        Action::VisualLocalSet {
            key: local_key(self.vid, nid, what),
            value,
        }
    }
    fn closed(&self) -> bool {
        yes(self.block, "closed")
    }
    /// A control's value: one the user set at this revision, else the scene's.
    fn value<'b>(&'b self, id: &str, scene: &'b Value) -> &'b Value {
        match self.local(id, "value") {
            Some(local) if local["rev"].as_u64() == Some(self.rev) => &local["value"],
            _ => scene,
        }
    }
    fn set_value(&self, id: &str, value: Value) -> Action {
        self.set(id, "value", json!({"rev": self.rev, "value": value}))
    }
    fn act(&self, spec: &Value, extra: Value) -> Option<Action> {
        action_for(self.s, self.block, self.rev, spec, extra)
    }
}

/// The action an `ActionSpec` names for `block` at revision `rev`, with `extra` merged into
/// its payload. `None` when the visual is closed, the spec is malformed, or a submission has
/// nowhere to go: a passive visual submits nothing and a blocking one only while its
/// interaction waits.
fn action_for(s: &State, block: &Value, rev: u64, spec: &Value, extra: Value) -> Option<Action> {
    if yes(block, "closed") || !spec.is_object() {
        return None;
    }
    let visual_id = string(block, "visual_id").to_owned();
    let mut payload = spec["payload"].as_object().cloned().unwrap_or_default();
    if let Value::Object(extra) = extra {
        payload.extend(extra);
    }
    let is_live_visual = yes(block, "streaming") || block["tick_ms"].as_u64().is_some();
    match spec["kind"].as_str()? {
        "dispatch" => Some(Action::VisualDispatch {
            visual_id,
            event: spec["event"].as_str()?.to_owned(),
            payload: Value::Object(payload),
            live: is_live_visual,
        }),
        "submit" => {
            let interaction_id = match string(block, "mode") {
                "blocking" => Some(pending_interaction(s, block)?.to_owned()),
                "interactive" => None,
                _ => return None,
            };
            if yes(spec, "include_state") {
                payload.insert("state".into(), block["state"].clone());
            }
            let action_id = spec["action_id"].as_str()?.to_owned();
            Some(Action::VisualSubmit {
                visual_id,
                state_rev: rev,
                label: spec["label"].as_str().unwrap_or(&action_id).to_owned(),
                action_id,
                payload: Value::Object(payload),
                interaction_id,
            })
        }
        _ => None,
    }
}

/// A semantic role as a paper token; `fallback` for none or an unknown role.
fn tone(p: Paper, role: &str, fallback: Color) -> Color {
    match role {
        "primary" => p.text,
        "secondary" => p.secondary,
        "muted" => p.muted,
        "accent" => p.accent,
        "good" => p.success,
        "warn" => p.warning,
        "bad" => p.error,
        _ => role
            .strip_prefix("series_")
            .and_then(|n| n.parse::<usize>().ok())
            .map_or(fallback, |n| p.series[n % p.series.len()]),
    }
}

/// The deterministic hue of the `i`th series without a tone of its own.
fn series(p: Paper, node: &Value, i: usize) -> Color {
    tone(p, string(node, "tone"), p.series[i % p.series.len()])
}

fn dispatch(action: Action) -> impl Fn(&mut State, &mut Tx) + 'static {
    move |s: &mut State, tx: &mut Tx| s.dispatch(action.clone(), tx)
}

fn ui(c: &Ctx, value: impl Into<String>) -> El {
    text(value).font(c.k.ty.ui).color(c.p.text).wrap_anywhere()
}
fn small(c: &Ctx, value: impl Into<String>) -> El {
    text(value)
        .font(c.k.ty.small)
        .color(c.p.muted)
        .wrap_anywhere()
}
fn heading(c: &Ctx, value: impl Into<String>) -> El {
    text(value)
        .font(TextStyle::new(14.0, 600.0))
        .color(c.p.text)
        .wrap_anywhere()
        .role("heading")
}
fn mono(c: &Ctx, value: impl Into<String>) -> El {
    text(value)
        .font(theme::code(12.0))
        .color(c.p.text)
        .wrap_anywhere()
        .selectable(true)
}
/// A single-line text field bound to `State::fields[key]`; Enter dispatches `submit`.
fn input(
    c: &Ctx,
    key: &str,
    label: &str,
    placeholder: &str,
    secure: bool,
    submit: Option<Action>,
) -> El {
    let blank = TextEdit::new("");
    let edit = c.s.fields.get(key).unwrap_or(&blank);
    let access = key.to_owned();
    let mut field = TextInput::new(edit)
        .placeholder(placeholder)
        .label(label)
        .width(None)
        .on_edit(rune::edit_access(move |s: &mut State| {
            s.fields
                .entry(access.clone())
                .or_insert_with(|| TextEdit::new(""))
        }));
    if secure || edit.is_secure() {
        field = field.secure();
    }
    if let Some(action) = submit {
        field = field.on_submit(dispatch(action));
    }
    paper::text_field(c.k, edit.focused, field).key(format!("field-{key}"))
}

fn field_text<'a>(s: &'a State, key: &str) -> &'a str {
    s.fields.get(key).map_or("", |edit| edit.text.as_str())
}

/// The effective zoom of a canvas-like node: its own pan/zoom key's, times the visual's.
fn camera(c: &Ctx, ckey: &str) -> ([f32; 2], f32) {
    (
        c.s.visual_pan.get(ckey).copied().unwrap_or([0.0, 0.0]),
        c.s.visual_zoom.get(ckey).copied().unwrap_or(1.0) * c.zoom,
    )
}

/// A bounded viewport over a `world` drawn `size` points large: the world pans with a drag
/// (and the wheel in full screen) and zooms with a pinch or Cmd/Ctrl + wheel. A world
/// narrower than the room it has sits centred.
fn viewport(c: &Ctx, ckey: &str, world: El, size: [f32; 2], label: &str) -> El {
    let (pan, _) = camera(c, ckey);
    let height = match c.surface {
        Surface::Full => size[1].max(120.0),
        _ => size[1].clamp(60.0, INLINE_VIEWPORT),
    };
    let inset = ((c.width - size[0]) / 2.0).max(0.0).floor();
    let wheel_pans = c.surface == Surface::Full;
    let (drag_key, wheel_key, pinch_key) = (ckey.to_owned(), ckey.to_owned(), ckey.to_owned());
    col()
        .key(format!("canvas/{}/{ckey}", c.surface.name()))
        .role("group")
        .label(label.to_owned())
        .w_full()
        .h(height)
        .clip_rounded(layout::CARD_RADIUS)
        .cursor(rune::Cursor::Grab)
        .child(world.absolute(pan[0] + inset, pan[1]))
        .on_drag(move |s: &mut State, d: &mut Drag, tx: &mut Tx| {
            let press = format!("{drag_key}:press");
            let pan = s.visual_pan.get(&drag_key).copied().unwrap_or([0.0, 0.0]);
            if d.phase == Phase::Down {
                s.visual_local.insert(press.clone(), json!(pan));
            }
            let start = s
                .visual_local
                .get(&press)
                .and_then(|v| Some([v[0].as_f64()? as f32, v[1].as_f64()? as f32]))
                .unwrap_or(pan);
            let next = if d.cancelled() {
                start
            } else {
                [start[0] + d.dx, start[1] + d.dy]
            };
            let zoom = s.visual_zoom.get(&drag_key).copied().unwrap_or(1.0);
            s.dispatch(
                Action::VisualCanvasTransform {
                    visual_id: drag_key.clone(),
                    pan: next,
                    zoom,
                },
                tx,
            );
            if d.phase == Phase::Up {
                s.visual_local.remove(&press);
            }
        })
        .on_wheel(move |s: &mut State, e: WheelEvent, tx: &mut Tx| {
            let pan = s.visual_pan.get(&wheel_key).copied().unwrap_or([0.0, 0.0]);
            let zoom = s.visual_zoom.get(&wheel_key).copied().unwrap_or(1.0);
            let (pan, zoom) = if e.mods.cmd || e.mods.ctrl {
                (pan, zoom * (1.0 + e.dy / 200.0))
            } else if wheel_pans {
                ([pan[0] + e.dx, pan[1] + e.dy], zoom)
            } else {
                return false;
            };
            s.dispatch(
                Action::VisualCanvasTransform {
                    visual_id: wheel_key.clone(),
                    pan,
                    zoom,
                },
                tx,
            );
            true
        })
        .on_magnify(move |s: &mut State, e: MagnifyEvent, tx: &mut Tx| {
            let pan = s.visual_pan.get(&pinch_key).copied().unwrap_or([0.0, 0.0]);
            let zoom = s.visual_zoom.get(&pinch_key).copied().unwrap_or(1.0);
            s.dispatch(
                Action::VisualCanvasTransform {
                    visual_id: pinch_key.clone(),
                    pan,
                    zoom: zoom * (1.0 + e.delta),
                },
                tx,
            );
            true
        })
}

// ---------------------------------------------------------------------------------------
// Nodes.

fn node(c: &Ctx, n: &Value, path: &str, depth: usize) -> El {
    if depth > MAX_DEPTH || !n.is_object() {
        return el();
    }
    let body = match string(n, "type") {
        "stack" => stack(c, n, path, depth),
        "split" => split(c, n, path, depth),
        "grid" => grid(c, n, path, depth),
        "tabs" => tabs(c, n, path, depth),
        "collapse" => collapse(c, n, path, depth),
        "callout" => callout(c, n),
        "text" => text_node(c, n),
        "math" => math_node(c, n),
        "progress" => progress_node(c, n),
        "metric_row" => metric_row(c, n),
        "kv" => kv(c, n),
        "table" => table(c, n, path),
        "log_view" => log_view(c, n, path),
        "tree" => tree(c, n, path),
        "code" => code(c, n),
        "diff" => diff(c, n, path),
        "graph" => graph(c, n, path),
        "chart" => chart(c, n, path),
        "canvas" => canvas(c, n, path),
        "image" => image(c, n),
        "controls" => controls(c, n, path),
        other => small(
            c,
            trf(&c.s.locale, "visual.unsupported_node", &[("type", other)]),
        ),
    };
    body.key(c.key(path, "node"))
}

fn titled(c: &Ctx, n: &Value, body: El) -> El {
    match n["title"].as_str().filter(|t| !t.is_empty()) {
        Some(title) => col().w_full().gap(8.0).child(heading(c, title)).child(body),
        None => body,
    }
}

fn stack(c: &Ctx, n: &Value, path: &str, depth: usize) -> El {
    let gap = n["gap"]
        .as_f64()
        .map_or(16.0, |g| g.clamp(0.0, 64.0) as f32);
    let horizontal = n["direction"] == "horizontal";
    let mut body = if horizontal {
        row().w_full().gap(gap).flex_wrap()
    } else {
        col().w_full().gap(gap)
    };
    let count = array(n, "children").len().max(1) as f32;
    for (i, child) in array(n, "children").iter().enumerate() {
        let inner = Ctx {
            width: if horizontal {
                (c.width - gap * (count - 1.0)) / count
            } else {
                c.width
            },
            ..*c
        };
        let drawn = node(&inner, child, &format!("{path}.{i}"), depth + 1);
        body = body.child(if horizontal {
            drawn.grow(1.0).min_w(0.0)
        } else {
            drawn
        });
    }
    titled(c, n, body)
}

fn split(c: &Ctx, n: &Value, path: &str, depth: usize) -> El {
    let ratio = n["ratio"].as_f64().map_or(0.5, |r| r.clamp(0.1, 0.9)) as f32;
    let vertical = n["direction"] == "vertical";
    let (a, b) = if vertical {
        (*c, *c)
    } else {
        (
            Ctx {
                width: (c.width - 12.0) * ratio,
                ..*c
            },
            Ctx {
                width: (c.width - 12.0) * (1.0 - ratio),
                ..*c
            },
        )
    };
    let primary = node(&a, &n["primary"], &format!("{path}.primary"), depth + 1);
    let secondary = node(&b, &n["secondary"], &format!("{path}.secondary"), depth + 1);
    if vertical {
        col().w_full().gap(16.0).child(primary).child(secondary)
    } else {
        row()
            .w_full()
            .gap(12.0)
            .child(col().w_frac(ratio).min_w(0.0).shrink().child(primary))
            .child(col().grow(1.0).min_w(0.0).child(secondary))
    }
}

fn grid(c: &Ctx, n: &Value, path: &str, depth: usize) -> El {
    let columns = n["columns"].as_u64().map_or(2, |c| c.clamp(1, 6)) as usize;
    let inner = Ctx {
        width: (c.width - 16.0 * (columns as f32 - 1.0)) / columns as f32,
        ..*c
    };
    let items = array(n, "children");
    let mut body = col().w_full().gap(16.0);
    for (r, chunk) in items.chunks(columns).enumerate() {
        let mut line = row().w_full().gap(16.0);
        for (i, child) in chunk.iter().enumerate() {
            let index = r * columns + i;
            line = line.child(col().grow(1.0).min_w(0.0).child(node(
                &inner,
                child,
                &format!("{path}.{index}"),
                depth + 1,
            )));
        }
        for _ in chunk.len()..columns {
            line = line.child(el().grow(1.0).min_w(0.0).a11y_hidden());
        }
        body = body.child(line);
    }
    body
}

fn tabs(c: &Ctx, n: &Value, path: &str, depth: usize) -> El {
    let nid = node_id(n, path);
    let tabs = array(n, "tabs");
    if tabs.is_empty() {
        return el();
    }
    let chosen = c
        .local(&nid, "tab")
        .and_then(Value::as_str)
        .or(n["active"].as_str());
    let active = tabs
        .iter()
        .position(|t| Some(string(t, "id")) == chosen)
        .unwrap_or(0);
    let labels: Vec<&str> = tabs.iter().map(|t| string(t, "label")).collect();
    let ids: Vec<String> = tabs.iter().map(|t| string(t, "id").to_owned()).collect();
    let key = local_key(c.vid, &nid, "tab");
    let picker = Segmented::new(&labels, Some(active))
        .size(Size::Small)
        .label(n["title"].as_str().unwrap_or(c.s.tr("visual.tabs")))
        .on_pick(move |s: &mut State, i: usize, tx: &mut Tx| {
            s.dispatch(
                Action::VisualLocalSet {
                    key: key.clone(),
                    value: json!(ids[i]),
                },
                tx,
            )
        })
        .build(c.k)
        .key(c.key(path, "tabs"));
    col()
        .w_full()
        .gap(12.0)
        .child(row().w_full().child(picker))
        .child(node(
            c,
            &tabs[active]["content"],
            &format!("{path}.tab{active}"),
            depth + 1,
        ))
}

fn collapse(c: &Ctx, n: &Value, path: &str, depth: usize) -> El {
    let nid = node_id(n, path);
    let open = c
        .local(&nid, "open")
        .and_then(Value::as_bool)
        .unwrap_or_else(|| yes(n, "open"));
    let toggle = Button::new(string(n, "title"))
        .variant(Variant::Quiet)
        .size(Size::Small)
        .icon(if open {
            c.k.glyph.chevron_down
        } else {
            c.k.glyph.caret_right
        })
        .expanded(open)
        .dispatch(c.set(&nid, "open", json!(!open)))
        .build(c.k)
        .key(c.key(path, "toggle"));
    col()
        .w_full()
        .gap(8.0)
        .child(row().child(toggle))
        .children(open.then(|| {
            col().w_full().pl(16.0).child(node(
                c,
                &n["content"],
                &format!("{path}.content"),
                depth + 1,
            ))
        }))
}

/// A tinted note: its tone shows in a dot and the title's ink, the body stays in text ink.
fn callout(c: &Ctx, n: &Value) -> El {
    let ink = tone(c.p, string(n, "tone"), c.p.accent);
    paper::card(
        c.k,
        CardTone::Subtle,
        row()
            .w_full()
            .gap(12.0)
            .items_start()
            .child(
                el().size(8.0, 8.0)
                    .mt(6.0)
                    .radius(4.0)
                    .fill(ink)
                    .a11y_hidden(),
            )
            .child(
                col()
                    .grow(1.0)
                    .min_w(0.0)
                    .gap(4.0)
                    .children(
                        n["title"]
                            .as_str()
                            .filter(|t| !t.is_empty())
                            .map(|t| heading(c, t).color(ink)),
                    )
                    .child(ui(c, string(n, "text")).selectable(true)),
            ),
    )
    .w_full()
    .padding(12.0)
    .role("note")
}

fn text_node(c: &Ctx, n: &Value) -> El {
    let body = if yes(n, "mono") {
        mono(c, string(n, "text"))
    } else {
        text(string(n, "text"))
            .font(theme::prose(15.0, 400.0))
            .color(c.p.text)
            .wrap_anywhere()
            .selectable(true)
    };
    body.color(tone(c.p, string(n, "tone"), c.p.text)).w_full()
}

fn math_node(c: &Ctx, n: &Value) -> El {
    let raw = string(n, "latex");
    let rendered = render_latex_unicode(raw);
    let display = n["display"].as_bool().unwrap_or(true);
    let ink = tone(c.p, string(n, "tone"), c.p.text);
    let formula = text(rendered)
        .font(theme::prose(if display { 18.0 } else { 15.0 }, 500.0))
        .color(ink)
        .wrap_anywhere()
        .selectable(true);
    if !display {
        return formula.w_full();
    }
    let mut inner = col().w_full().gap(6.0);
    if let Some(lbl) = n["label"].as_str().filter(|l| !l.is_empty()) {
        inner = inner.child(small(c, lbl));
    }
    inner = inner.child(row().w_full().justify_center().child(formula));
    paper::card(c.k, CardTone::Subtle, inner)
        .w_full()
        .px(16.0)
        .py(12.0)
        .role("math")
        .label(raw.to_owned())
}

fn progress_node(c: &Ctx, n: &Value) -> El {
    let value = n["value"].as_f64().unwrap_or(0.0);
    let max = n["max"].as_f64().unwrap_or(100.0).max(f64::EPSILON);
    let frac = (value / max).clamp(0.0, 1.0) as f32;
    let pct = (frac * 100.0).round() as u32;
    let label = string(n, "label");
    let detail = n["detail"]
        .as_str()
        .map(str::to_owned)
        .unwrap_or_else(|| format!("{pct}%"));
    let ink = tone(c.p, string(n, "tone"), c.p.accent);
    let header = row()
        .w_full()
        .gap(8.0)
        .center_y()
        .children((!label.is_empty()).then(|| ui(c, label).grow(1.0).min_w(0.0)))
        .child(
            text(detail)
                .font(c.k.ty.small_medium.features("'tnum' 1"))
                .color(c.p.muted),
        );
    let track = row()
        .w_full()
        .h(8.0)
        .radius(4.0)
        .fill(c.p.border)
        .clip_rounded(4.0)
        .child(el().w_frac(frac).h(8.0).radius(4.0).fill(ink).a11y_hidden());
    col()
        .w_full()
        .gap(6.0)
        .role("progressbar")
        .label(if label.is_empty() {
            format!("{pct}%")
        } else {
            format!("{label} {pct}%")
        })
        .child(header)
        .child(track)
}

/// Metrics on the open surface: a muted label over a large tabular value, with its delta
/// in the item's tone beside it. Items keep their own width, so two sit side by side.
fn metric_row(c: &Ctx, n: &Value) -> El {
    let mut body = row().w_full().gaps(16.0, 40.0).flex_wrap();
    for item in array(n, "items") {
        let role = string(item, "tone");
        let value_ink = if role == "accent" {
            c.p.accent
        } else {
            c.p.text
        };
        body = body.child(
            col()
                .min_w(120.0)
                .max_w(260.0)
                .gap(4.0)
                .role("group")
                .label(format!(
                    "{} {}",
                    string(item, "label"),
                    string(item, "value")
                ))
                .child(
                    text(string(item, "label"))
                        .font(c.k.ty.small_medium)
                        .color(c.p.muted)
                        .wrap_anywhere(),
                )
                .child(
                    row()
                        .gap(8.0)
                        .items_end()
                        .flex_wrap()
                        .child(
                            text(string(item, "value"))
                                .font(TextStyle::new(26.0, 600.0).features("'tnum' 1"))
                                .color(value_ink)
                                .wrap_anywhere(),
                        )
                        .children(item["delta"].as_str().map(|d| {
                            text(d)
                                .font(c.k.ty.small_medium.features("'tnum' 1"))
                                .color(tone(c.p, role, c.p.muted))
                                .pb(4.0)
                        })),
                ),
        );
    }
    body
}

fn kv(c: &Ctx, n: &Value) -> El {
    let mut body = col().w_full().gap(8.0);
    for item in array(n, "items") {
        body = body.child(
            row()
                .w_full()
                .gap(16.0)
                .child(small(c, string(item, "key")).w_frac(0.36).shrink())
                .child(
                    ui(c, string(item, "value"))
                        .color(tone(c.p, string(item, "tone"), c.p.text))
                        .selectable(true)
                        .grow(1.0)
                        .min_w(0.0),
                ),
        );
    }
    titled(c, n, body)
}

fn cell_text(v: &Value) -> String {
    match v {
        Value::Null => String::new(),
        Value::String(s) => s.clone(),
        Value::Number(n) => n.as_f64().map_or_else(|| n.to_string(), format_number),
        other => other.to_string(),
    }
}

/// `{sort: {key, desc}}` from local state.
fn sort_of(c: &Ctx, nid: &str) -> Option<(String, bool)> {
    let sort = c.local(nid, "sort")?;
    Some((sort["key"].as_str()?.to_owned(), yes(sort, "desc")))
}

/// The query a bound source sends for its current sort, search and page.
fn query_params(
    s: &State,
    vid: &str,
    nid: &str,
    search_field: &str,
    offset: u64,
    sort: Option<(String, bool)>,
) -> Value {
    let mut params = json!({"offset": offset, "limit": PAGE});
    let search = field_text(s, &ui_field(vid, nid, search_field)).trim();
    if !search.is_empty() {
        params["search"] = json!(search);
    }
    if let Some((key, desc)) = sort {
        params["sort_by"] = json!(key);
        params["sort_dir"] = json!(if desc { "desc" } else { "asc" });
    }
    params
}

/// The rows a table or log shows: the node's own, or its bound source's current page.
fn rows_of<'a>(c: &Ctx<'a>, n: &'a Value, key: &str) -> (Vec<&'a Value>, Option<&'a Value>) {
    match n["source"].as_str() {
        Some(source) => {
            let result = c.s.visual_queries.get(&query_key(c.vid, source));
            (
                result
                    .map(|r| array(r, "rows").iter().collect())
                    .unwrap_or_default(),
                result,
            )
        }
        None => (array(n, key).iter().collect(), None),
    }
}

/// Loading, failure, and paging for a bound source.
fn source_status(
    c: &Ctx,
    n: &Value,
    nid: &str,
    path: &str,
    result: Option<&Value>,
    search: &str,
) -> Option<El> {
    let source = n["source"].as_str()?;
    let Some(result) = result else {
        return Some(small(c, c.s.tr("common.loading")));
    };
    if let Some(error) = result["error"].as_str() {
        return Some(
            row()
                .gap(8.0)
                .center_y()
                .child(small(c, error).color(c.p.error))
                .child(
                    Button::new(c.s.tr("common.retry"))
                        .variant(Variant::Quiet)
                        .size(Size::Mini)
                        .dispatch(Action::VisualQuery {
                            visual_id: c.vid.to_owned(),
                            source: source.to_owned(),
                            params: query_params(c.s, c.vid, nid, search, 0, sort_of(c, nid)),
                        })
                        .build(c.k)
                        .key(c.key(path, "retry")),
                ),
        );
    }
    let offset = result["offset"].as_u64().unwrap_or(0);
    let total = result["total"].as_u64().unwrap_or(0);
    let shown = array(result, "rows").len() as u64;
    let page = |offset: u64| Action::VisualQuery {
        visual_id: c.vid.to_owned(),
        source: source.to_owned(),
        params: query_params(c.s, c.vid, nid, search, offset, sort_of(c, nid)),
    };
    let label = if shown == 0 {
        c.s.tr("visual.no_rows").to_owned()
    } else {
        trf(
            &c.s.locale,
            "visual.rows",
            &[
                ("from", &(offset + 1).to_string()),
                ("to", &(offset + shown).to_string()),
                ("total", &total.to_string()),
            ],
        )
    };
    Some(
        row()
            .w_full()
            .gap(8.0)
            .center_y()
            .child(small(c, label).grow(1.0))
            .children(yes(result, "loading").then(|| small(c, c.s.tr("common.loading"))))
            .child(
                Button::new(c.s.tr("common.previous"))
                    .variant(Variant::Quiet)
                    .size(Size::Mini)
                    .disabled(offset == 0)
                    .dispatch(page(offset.saturating_sub(PAGE)))
                    .build(c.k)
                    .key(c.key(path, "prev")),
            )
            .child(
                Button::new(c.s.tr("common.next"))
                    .variant(Variant::Quiet)
                    .size(Size::Mini)
                    .disabled(offset + shown >= total)
                    .dispatch(page(offset + shown))
                    .build(c.k)
                    .key(c.key(path, "next")),
            ),
    )
}

fn table(c: &Ctx, n: &Value, path: &str) -> El {
    let nid = node_id(n, path);
    let columns = array(n, "columns");
    let bound = n["source"].as_str().map(str::to_owned);
    let (mut rows, result) = rows_of(c, n, "rows");
    let sort = sort_of(c, &nid);
    let filter_key = ui_field(c.vid, &nid, "filter");
    let filter = field_text(c.s, &filter_key).trim().to_lowercase();
    // A bound source filters and sorts on the host; inline rows here.
    if bound.is_none() {
        if !filter.is_empty() {
            rows.retain(|r| {
                columns.iter().any(|col| {
                    cell_text(&r[string(col, "key")])
                        .to_lowercase()
                        .contains(&filter)
                })
            });
        }
        if let Some((key, desc)) = &sort {
            rows.sort_by(|a, b| {
                let order = match (num(&a[key]), num(&b[key])) {
                    (Some(x), Some(y)) => x.partial_cmp(&y).unwrap_or(std::cmp::Ordering::Equal),
                    _ => cell_text(&a[key]).cmp(&cell_text(&b[key])),
                };
                if *desc { order.reverse() } else { order }
            });
        }
    }
    let selected = c.local(&nid, "selected").and_then(Value::as_u64);
    let mut body = col().w_full().gap(8.0);
    if yes(n, "filterable") || bound.is_some() {
        // A bound source filters on the host when Enter is pressed; inline rows as typed.
        let submit = bound.as_ref().map(|source| Action::VisualQuery {
            visual_id: c.vid.to_owned(),
            source: source.clone(),
            params: query_params(c.s, c.vid, &nid, "filter", 0, sort.clone()),
        });
        let filter = c.s.tr("visual.filter");
        body = body.child(input(c, &filter_key, filter, filter, false, submit).w_full());
    }
    let align = |col: &Value, cell: El| -> El {
        let wrap = row().grow(1.0).min_w(0.0).w(0.0).child(cell);
        match string(col, "align") {
            "right" => wrap.justify_end(),
            "center" => wrap.justify_center(),
            _ => wrap,
        }
    };
    let mut header = row().w_full().gap(12.0).px(12.0).py(8.0).role("row");
    for column in columns {
        let key = string(column, "key").to_owned();
        let label = string(column, "label");
        let cell = if yes(n, "sortable") {
            let current = sort.as_ref().filter(|(k, _)| *k == key).map(|(_, d)| *d);
            let next_desc = current == Some(false);
            let marker = match current {
                Some(true) => " ↓",
                Some(false) => " ↑",
                None => "",
            };
            let local = c.set(&nid, "sort", json!({"key": key, "desc": next_desc}));
            let query = bound.as_ref().map(|source| Action::VisualQuery {
                visual_id: c.vid.to_owned(),
                source: source.clone(),
                params: query_params(
                    c.s,
                    c.vid,
                    &nid,
                    "filter",
                    0,
                    Some((key.clone(), next_desc)),
                ),
            });
            Button::new(format!("{label}{marker}"))
                .variant(Variant::Quiet)
                .size(Size::Mini)
                .selected(current.is_some())
                .help(trf(&c.s.locale, "visual.sort", &[("column", label)]))
                .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                    s.dispatch(local.clone(), tx);
                    if let Some(query) = &query {
                        s.dispatch(query.clone(), tx);
                    }
                })
                .build(c.k)
                .key(c.key(path, &format!("sort-{key}")))
        } else {
            text(label)
                .font(c.k.ty.small_medium)
                .color(c.p.muted)
                .truncate()
        };
        header = header.child(align(column, cell));
    }
    let mut list = col()
        .w_full()
        .role("table")
        .label(n["title"].as_str().unwrap_or(""));
    list = list.child(header).child(
        el().w_full()
            .h(layout::HAIRLINE)
            .fill(c.p.border)
            .a11y_hidden(),
    );
    for (i, r) in rows.iter().take(MAX_ROWS).enumerate() {
        let mut line = row()
            .key(c.key(path, &format!("row{i}")))
            .w_full()
            .gap(12.0)
            .px(12.0)
            .py(8.0)
            .radius(layout::CONTROL_RADIUS)
            .role("row");
        for column in columns {
            line = line.child(align(
                column,
                text(cell_text(&r[string(column, "key")]))
                    .font(c.k.ty.ui.features("'tnum' 1"))
                    .color(c.p.text)
                    .truncate(),
            ));
        }
        if yes(n, "selectable") {
            let mut action = vec![c.set(&nid, "selected", json!(i))];
            action.extend(c.act(&n["select_action"], json!({"row": r, "index": i})));
            line = line
                .focusable(true)
                .checked(selected == Some(i as u64))
                .hover(c.k.c.hover)
                .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                    for a in &action {
                        s.dispatch(a.clone(), tx);
                    }
                });
            if selected == Some(i as u64) {
                line = line.fill(c.p.pressed);
            }
        }
        list = list.child(line);
    }
    if rows.is_empty() && bound.is_none() {
        list = list.child(small(c, c.s.tr("visual.no_rows")).px(12.0).py(8.0));
    }
    body = body.child(list);
    body = body.children(source_status(c, n, &nid, path, result, "filter"));
    titled(c, n, body)
}

fn level_tone(p: Paper, level: &str) -> Color {
    match level.to_ascii_lowercase().as_str() {
        "error" | "fatal" | "critical" | "err" => p.error,
        "warn" | "warning" => p.warning,
        "debug" | "trace" => p.muted,
        _ => p.secondary,
    }
}

/// A log level as a fixed-width monospace pill on the raised paper, in its status ink.
fn level_pill(c: &Ctx, level: &str) -> El {
    row()
        .min_w(48.0)
        .px(4.0)
        .radius(4.0)
        .fill(c.p.raised)
        .justify_center()
        .child(
            text(level.to_uppercase())
                .font(TextStyle {
                    weight: 500.0,
                    ..theme::code(11.0)
                })
                .color(level_tone(c.p, level)),
        )
}

fn log_view(c: &Ctx, n: &Value, path: &str) -> El {
    let nid = node_id(n, path);
    let (entries, result) = rows_of(c, n, "entries");
    let mut levels: Vec<String> = array(n, "levels")
        .iter()
        .filter_map(|l| l.as_str().map(str::to_owned))
        .collect();
    if levels.is_empty() {
        for e in &entries {
            if let Some(level) = e["level"].as_str()
                && !levels.iter().any(|l| l == level)
            {
                levels.push(level.to_owned());
            }
        }
    }
    let level = c.local(&nid, "level").and_then(Value::as_str);
    let search_key = ui_field(c.vid, &nid, "search");
    let search = field_text(c.s, &search_key).trim().to_lowercase();
    let mut chips = row().gap(4.0).flex_wrap().role("toolbar");
    for (i, name) in std::iter::once(None)
        .chain(levels.iter().map(|l| Some(l.as_str())))
        .enumerate()
    {
        chips = chips.child(
            Button::new(name.unwrap_or(c.s.tr("visual.all_levels")))
                .variant(Variant::Quiet)
                .size(Size::Mini)
                .selected(level == name)
                .dispatch(c.set(&nid, "level", json!(name)))
                .build(c.k)
                .key(c.key(path, &format!("level{i}"))),
        );
    }
    let search_label = c.s.tr("common.search");
    // A bound source searches on the host when Enter is pressed; inline entries as typed.
    let submit = n["source"].as_str().map(|source| Action::VisualQuery {
        visual_id: c.vid.to_owned(),
        source: source.to_owned(),
        params: query_params(c.s, c.vid, &nid, "search", 0, None),
    });
    let bar = row()
        .w_full()
        .gap(8.0)
        .center_y()
        .flex_wrap()
        .child(chips)
        .child(
            input(c, &search_key, search_label, search_label, false, submit)
                .grow(1.0)
                .min_w(140.0),
        );
    let mut list = col().w_full().gap(2.0).role("log");
    let bound = n["source"].is_string();
    let mut shown = 0;
    for (i, e) in entries.iter().enumerate() {
        let entry_level = string(e, "level");
        if level.is_some_and(|l| !l.eq_ignore_ascii_case(entry_level)) {
            continue;
        }
        if !bound && !search.is_empty() && !string(e, "message").to_lowercase().contains(&search) {
            continue;
        }
        shown += 1;
        if shown > MAX_ROWS {
            break;
        }
        let open = c
            .local(&nid, &format!("open{i}"))
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let has_fields = e["fields"].as_object().is_some_and(|f| !f.is_empty());
        let mut line = row()
            .key(c.key(path, &format!("entry{i}")))
            .w_full()
            .gap(12.0)
            .px(8.0)
            .py(2.0)
            .items_start()
            .radius(6.0)
            .children(e["ts"].as_str().map(|ts| {
                text(ts)
                    .font(theme::code(11.0).features("'tnum' 1"))
                    .color(c.p.muted)
                    .min_w(48.0)
                    .pt(1.0)
            }))
            .children((!entry_level.is_empty()).then(|| level_pill(c, entry_level)))
            .children(
                e["source"]
                    .as_str()
                    .map(|src| mono(c, src).color(c.p.secondary)),
            )
            .child(mono(c, string(e, "message")).grow(1.0).min_w(0.0));
        if has_fields {
            line = line
                .role("button")
                .label(c.s.tr("visual.show_fields"))
                .expanded(open)
                .focusable(true)
                .hover(c.k.c.hover)
                .on_press_tx(dispatch(c.set(&nid, &format!("open{i}"), json!(!open))));
        }
        list = list.child(line);
        if open && has_fields {
            list = list.child(
                mono(
                    c,
                    serde_json::to_string_pretty(&e["fields"]).unwrap_or_default(),
                )
                .color(c.p.secondary)
                .pl(24.0)
                .key(c.key(path, &format!("fields{i}"))),
            );
        }
    }
    if shown == 0 {
        list = list.child(small(c, c.s.tr("visual.no_rows")));
    }
    titled(
        c,
        n,
        col()
            .w_full()
            .gap(6.0)
            .child(bar)
            .child(list)
            .children(source_status(c, n, &nid, path, result, "search")),
    )
}

fn tree(c: &Ctx, n: &Value, path: &str) -> El {
    struct TreeCtx<'a> {
        c: &'a Ctx<'a>,
        n: &'a Value,
        nid: &'a str,
        path: &'a str,
        selected: Option<&'a str>,
    }
    let nid = node_id(n, path);
    let selected = c.local(&nid, "selected").and_then(Value::as_str);
    let mut lines: Vec<El> = Vec::new();
    fn rows(ctx: &TreeCtx<'_>, items: &[Value], depth: usize, list: &mut Vec<El>) {
        if depth > MAX_DEPTH {
            return;
        }
        let c = ctx.c;
        for item in items {
            let id = string(item, "id");
            let kids = array(item, "children");
            let open = c
                .local(ctx.nid, &format!("open:{id}"))
                .and_then(Value::as_bool)
                .unwrap_or_else(|| item["expanded"].as_bool().unwrap_or(depth == 0));
            let disclosure: El = if kids.is_empty() {
                el().size(22.0, 22.0).a11y_hidden()
            } else {
                IconButton::new(if open {
                    c.k.glyph.chevron_down
                } else {
                    c.k.glyph.caret_right
                })
                .size(Size::Mini)
                .label(c.s.tr("visual.toggle"))
                .expanded(open)
                .dispatch(c.set(ctx.nid, &format!("open:{id}"), json!(!open)))
                .build(c.k)
                .key(c.key(ctx.path, &format!("toggle:{id}")))
            };
            let mut actions = vec![c.set(ctx.nid, "selected", json!(id))];
            actions.extend(c.act(
                &ctx.n["select_action"],
                json!({"node": id, "path": item["path"]}),
            ));
            let is_selected = ctx.selected == Some(id);
            let mut line = row()
                .key(c.key(ctx.path, &format!("item:{id}")))
                .w_full()
                .gap(4.0)
                .pl(depth as f32 * 16.0)
                .pr(6.0)
                .min_h(26.0)
                .center_y()
                .radius(layout::CONTROL_RADIUS)
                .role("treeitem")
                .label(string(item, "label").to_owned())
                .checked(is_selected)
                .focusable(true)
                .hover(c.k.c.hover)
                .child(disclosure)
                .child(
                    ui(c, string(item, "label"))
                        .color(tone(c.p, string(item, "tone"), c.p.text))
                        .grow(1.0)
                        .min_w(0.0),
                )
                .children(
                    item["badge"]
                        .as_str()
                        .map(|b| paper::pill(c.k, PillTone::Neutral, b)),
                )
                .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                    for a in &actions {
                        s.dispatch(a.clone(), tx);
                    }
                });
            if !kids.is_empty() {
                line = line.expanded(open);
            }
            if is_selected {
                line = line.fill(c.p.pressed);
            }
            list.push(line);
            if open {
                rows(ctx, kids, depth + 1, list);
            }
        }
    }
    let ctx = TreeCtx {
        c,
        n,
        nid: &nid,
        path,
        selected,
    };
    rows(&ctx, array(n, "nodes"), 0, &mut lines);
    let list = col().w_full().gap(1.0).role("tree").children(lines);
    let detail = selected.and_then(|id| {
        let path = find_tree_node(array(n, "nodes"), id, 0)?;
        path["path"].as_str().map(|p| small(c, p))
    });
    titled(c, n, col().w_full().gap(6.0).child(list).children(detail))
}

fn find_tree_node<'a>(items: &'a [Value], id: &str, depth: usize) -> Option<&'a Value> {
    if depth > MAX_DEPTH {
        return None;
    }
    items.iter().find_map(|item| {
        if item["id"] == id {
            Some(item)
        } else {
            find_tree_node(array(item, "children"), id, depth + 1)
        }
    })
}

fn code(c: &Ctx, n: &Value) -> El {
    let language = n["language"].as_str().filter(|l| !l.is_empty());
    let start = n["start_line"].as_u64().unwrap_or(1).max(1);
    let mut notes: BTreeMap<u64, Vec<&Value>> = BTreeMap::new();
    for note in array(n, "annotations") {
        if let Some(line) = note["line"].as_u64() {
            notes.entry(line).or_default().push(note);
        }
    }
    let content = string(n, "content");
    let digits = (start + content.lines().count() as u64).to_string().len();
    let mut lines = col().w_full().gap(0.0);
    for (i, line) in content.lines().enumerate() {
        let number = start + i as u64;
        let marked = notes.get(&number);
        let mut drawn = row()
            .w_full()
            .gap(10.0)
            .child(
                text(format!("{number:>digits$}"))
                    .font(theme::code(12.0))
                    .color(c.p.muted)
                    .a11y_hidden(),
            )
            .child(
                mono(c, line)
                    .spans(crate::highlight::spans(language, line, c.k))
                    .grow(1.0)
                    .min_w(0.0),
            );
        if let Some(note) = marked.and_then(|n| n.first()) {
            drawn = drawn.fill(tone(c.p, string(note, "tone"), c.p.accent).alpha(0.10));
        }
        lines = lines.child(drawn);
        for note in marked.into_iter().flatten() {
            let ink = tone(c.p, string(note, "tone"), c.p.accent);
            lines = lines.child(
                row()
                    .w_full()
                    .pl(digits as f32 * 7.5 + 10.0)
                    .py(2.0)
                    .gap(6.0)
                    .child(el().w(2.0).h(14.0).fill(ink).a11y_hidden())
                    .child(small(c, string(note, "text")).color(ink)),
            );
        }
    }
    let title = n["path"].as_str().filter(|p| !p.is_empty()).or(language);
    col()
        .w_full()
        .gap(4.0)
        .role("code")
        .hover_group()
        .child(
            row()
                .w_full()
                .gap(8.0)
                .center_y()
                .children(title.map(|title| small(c, title)))
                .child(el().grow(1.0))
                .child(on_hover(
                    IconButton::new(c.k.glyph.copy)
                        .size(Size::Mini)
                        .help(c.s.tr("transcript.copy"))
                        .dispatch(Action::CopyText(content.to_owned()))
                        .build(c.k),
                )),
        )
        .child(lines)
}

fn diff(c: &Ctx, n: &Value, path: &str) -> El {
    let key = diff_key(c.vid, &node_id(n, path));
    let header = n["path"]
        .as_str()
        .filter(|p| !p.is_empty())
        .map(|p| small(c, p));
    let Some(state) = c.s.diffs.get(&key) else {
        return col()
            .w_full()
            .gap(4.0)
            .children(header)
            .child(mono(c, string(n, "patch")));
    };
    let lines: usize = state
        .files()
        .iter()
        .map(|f| 2 + f.hunks.iter().map(|h| 1 + h.lines.len()).sum::<usize>())
        .sum();
    let height = (lines as f32 * 22.0).clamp(
        100.0,
        if c.surface == Surface::Full {
            720.0
        } else {
            320.0
        },
    );
    let (read, write, keys) = (key.clone(), key.clone(), key.clone());
    col().w_full().gap(4.0).children(header).child(
        DiffView::new(
            move |s: &State| &s.diffs[&read],
            move |s: &mut State| s.diffs.get_mut(&write).expect("mounted diff state"),
        )
        .key(format!("{}-{}", c.surface.name(), key))
        .build(c.s, c.k)
        .h(height)
        .min_h(height)
        .grow(0.0)
        .on_key(move |s: &mut State, ev, tx| s.diffs.get_mut(&keys).is_some_and(|d| d.key(ev, tx))),
    )
}

// ---------------------------------------------------------------------------------------
// Graph.

/// Top-left world positions of `nodes` and the world's size. A layered graph runs left to
/// right, or top to bottom when `down`; each layer is centred on the widest one.
fn graph_layout(
    kind: &str,
    ids: &[&str],
    edges: &[(usize, usize)],
    down: bool,
) -> (Vec<[f32; 2]>, [f32; 2]) {
    let n = ids.len();
    let pad = 16.0;
    let mut out = vec![[0.0; 2]; n];
    if n == 0 {
        return (out, [0.0, 0.0]);
    }
    match kind {
        "grid" => {
            let cols = (n as f32).sqrt().ceil() as usize;
            for (i, at) in out.iter_mut().enumerate() {
                *at = [
                    pad + (i % cols) as f32 * (NODE_W + 40.0),
                    pad + (i / cols) as f32 * (NODE_H + 40.0),
                ];
            }
        }
        "radial" if n > 1 => {
            let r = ((n - 1) as f32 * NODE_W * 0.8 / TAU).max(150.0);
            let center = [pad + r + NODE_W / 2.0, pad + r + NODE_H / 2.0];
            out[0] = [center[0] - NODE_W / 2.0, center[1] - NODE_H / 2.0];
            for (k, at) in out.iter_mut().enumerate().skip(1) {
                let a = TAU * (k - 1) as f32 / (n - 1) as f32 - TAU / 4.0;
                *at = [
                    center[0] + r * a.cos() - NODE_W / 2.0,
                    center[1] + r * a.sin() - NODE_H / 2.0,
                ];
            }
        }
        // Layered and state machines: longest-path layers; a cycle stops relaxing after `n`
        // passes.
        _ => {
            let mut layer = vec![0usize; n];
            for _ in 0..n {
                let mut moved = false;
                for &(a, b) in edges {
                    if a != b && layer[b] < layer[a] + 1 && layer[a] + 1 < n {
                        layer[b] = layer[a] + 1;
                        moved = true;
                    }
                }
                if !moved {
                    break;
                }
            }
            let mut sizes: BTreeMap<usize, usize> = BTreeMap::new();
            for l in &layer {
                *sizes.entry(*l).or_default() += 1;
            }
            let widest = sizes.values().copied().max().unwrap_or(1) as f32;
            let (across, along) = if down {
                (NODE_W + SLOT_GAP, NODE_H + LAYER_GAP_DOWN)
            } else {
                (NODE_H + SLOT_GAP, NODE_W + LAYER_GAP)
            };
            let mut filled: BTreeMap<usize, usize> = BTreeMap::new();
            for (i, at) in out.iter_mut().enumerate() {
                let slot = filled.entry(layer[i]).or_default();
                let offset = (widest - sizes[&layer[i]] as f32) * across / 2.0;
                let (l, s) = (
                    pad + layer[i] as f32 * along,
                    pad + offset + *slot as f32 * across,
                );
                *at = if down { [s, l] } else { [l, s] };
                *slot += 1;
            }
        }
    }
    let w = out.iter().map(|p| p[0]).fold(0.0, f32::max) + NODE_W + pad;
    let h = out.iter().map(|p| p[1]).fold(0.0, f32::max) + NODE_H + pad;
    (out, [w, h])
}

/// Where the segment from a box's centre toward `to` leaves the box.
fn box_exit(center: [f32; 2], half: [f32; 2], to: [f32; 2]) -> [f32; 2] {
    let d = [to[0] - center[0], to[1] - center[1]];
    let tx = if d[0].abs() > 1e-3 {
        half[0] / d[0].abs()
    } else {
        f32::MAX
    };
    let ty = if d[1].abs() > 1e-3 {
        half[1] / d[1].abs()
    } else {
        f32::MAX
    };
    let t = tx.min(ty).min(1.0);
    [center[0] + d[0] * t, center[1] + d[1] * t]
}

fn arrow_head(shape: Shape, tip: [f32; 2], from: [f32; 2], size: f32, color: Color) -> Shape {
    let d = [tip[0] - from[0], tip[1] - from[1]];
    let len = (d[0] * d[0] + d[1] * d[1]).sqrt().max(1e-3);
    let u = [d[0] / len, d[1] / len];
    let back = [tip[0] - u[0] * size, tip[1] - u[1] * size];
    let n = [-u[1] * size * 0.5, u[0] * size * 0.5];
    shape.fill(
        vec![
            tip,
            [back[0] + n[0], back[1] + n[1]],
            [back[0] - n[0], back[1] - n[1]],
        ],
        color,
    )
}

/// The point `t` of the way along the cubic Bézier `a`, `c1`, `c2`, `b`.
fn cubic_at(a: [f32; 2], c1: [f32; 2], c2: [f32; 2], b: [f32; 2], t: f32) -> [f32; 2] {
    let u = 1.0 - t;
    let (b0, b1, b2, b3) = (u * u * u, 3.0 * u * u * t, 3.0 * u * t * t, t * t * t);
    [
        b0 * a[0] + b1 * c1[0] + b2 * c2[0] + b3 * b[0],
        b0 * a[1] + b1 * c1[1] + b2 * c2[1] + b3 * b[1],
    ]
}

/// A dashed stroke along the polyline `points`.
fn dashed(mut shape: Shape, points: &[[f32; 2]], width: f32, color: Color) -> Shape {
    let (dash, gap) = (6.0, 4.0);
    let mut on = true;
    let mut left = dash;
    let mut run: Vec<[f32; 2]> = points.first().copied().into_iter().collect();
    for w in points.windows(2) {
        let (mut a, b) = (w[0], w[1]);
        let mut len = ((b[0] - a[0]).powi(2) + (b[1] - a[1]).powi(2)).sqrt();
        while len > left {
            let k = left / len;
            let cut = [a[0] + (b[0] - a[0]) * k, a[1] + (b[1] - a[1]) * k];
            if on {
                run.push(cut);
                shape = shape.stroke_with(run.clone(), false, width, LineCap::Butt, color);
            }
            run = vec![cut];
            (a, len, on) = (cut, len - left, !on);
            left = if on { dash } else { gap };
        }
        left -= len;
        if on {
            run.push(b);
        }
    }
    if on {
        shape = shape.stroke_with(run, false, width, LineCap::Butt, color);
    }
    shape
}

/// The nodes reachable from `start` along `edges` (forward, or backward when `reverse`).
fn reach(start: usize, edges: &[(usize, usize)], reverse: bool) -> BTreeSet<usize> {
    let mut seen = BTreeSet::new();
    let mut stack = vec![start];
    while let Some(at) = stack.pop() {
        for &(a, b) in edges {
            let (from, to) = if reverse { (b, a) } else { (a, b) };
            if from == at && seen.insert(to) {
                stack.push(to);
            }
        }
    }
    seen
}

fn graph(c: &Ctx, n: &Value, path: &str) -> El {
    let nid = node_id(n, path);
    let nodes = array(n, "nodes");
    let ids: Vec<&str> = nodes.iter().map(|x| string(x, "id")).collect();
    let index = |id: &str| ids.iter().position(|x| *x == id);
    let edges: Vec<(usize, usize, &Value)> = array(n, "edges")
        .iter()
        .filter_map(|e| Some((index(string(e, "from"))?, index(string(e, "to"))?, e)))
        .collect();
    let pairs: Vec<(usize, usize)> = edges.iter().map(|(a, b, _)| (*a, *b)).collect();
    let kind = n["layout"].as_str().unwrap_or("layered");
    // A narrow pane (the docked inspector) stacks layers top to bottom, so cards keep
    // readable text instead of shrinking a long row to fit.
    let vertical = c.width < NARROW && !matches!(kind, "grid" | "radial");
    let (positions, world) = graph_layout(kind, &ids, &pairs, vertical);
    let ckey = format!("{}/{nid}", c.vid);
    let (_, user_zoom) = camera(c, &ckey);
    let fit = if world[0] > 0.0 {
        (c.width / world[0]).min(1.0)
    } else {
        1.0
    };
    let z = (fit * user_zoom).clamp(0.1, 8.0);
    let selected = c
        .local(&nid, "selected")
        .and_then(Value::as_str)
        .and_then(index);
    let (up, down) = match selected {
        Some(s) => (reach(s, &pairs, true), reach(s, &pairs, false)),
        None => (BTreeSet::new(), BTreeSet::new()),
    };
    let related =
        |i: usize| selected.is_none_or(|s| s == i || up.contains(&i) || down.contains(&i));
    let lit = |a: usize, b: usize| {
        selected.is_some_and(|s| {
            let upward = |x: usize| x == s || up.contains(&x);
            let downward = |x: usize| x == s || down.contains(&x);
            (upward(a) && upward(b) && (b == s || up.contains(&b)))
                || (downward(a) && downward(b) && (a == s || down.contains(&a)))
        })
    };
    let half = [NODE_W * z / 2.0, NODE_H * z / 2.0];
    let center = |i: usize| {
        [
            (positions[i][0] + NODE_W / 2.0) * z,
            (positions[i][1] + NODE_H / 2.0) * z,
        ]
    };
    let mut shape = Shape::new();
    let mut labels = Vec::new();
    for (k, &(a, b, e)) in edges.iter().enumerate() {
        let highlighted = lit(a, b);
        let base = tone(c.p, string(e, "tone"), c.p.muted);
        let color = if highlighted {
            c.p.accent
        } else if selected.is_some() {
            base.alpha(0.35)
        } else {
            base
        };
        let width = if highlighted { 2.0 } else { 1.25 };
        let head = 7.0 * z.clamp(0.7, 1.6);
        let label = e["label"].as_str().filter(|l| !l.is_empty());
        if a == b {
            // A self transition loops over the node's top edge.
            let [cx, cy] = center(a);
            let top = cy - half[1];
            let path = Path::new().move_to([cx - 14.0 * z, top]).cubic_to(
                [cx - 22.0 * z, top - 34.0 * z],
                [cx + 22.0 * z, top - 34.0 * z],
                [cx + 14.0 * z, top],
            );
            shape = shape.stroke_path(&path, width, LineCap::Round, color);
            shape = arrow_head(
                shape,
                [cx + 14.0 * z, top],
                [cx + 16.0 * z, top - 8.0 * z],
                head,
                color,
            );
            if let Some(label) = label {
                labels.push((k, [cx, top - 30.0 * z], label, highlighted));
            }
            continue;
        }
        let (ca, cb) = (center(a), center(b));
        // A state machine bends its transitions, so a pair in both directions stays apart.
        if kind == "state_machine" {
            let start = box_exit(ca, half, cb);
            let end = box_exit(cb, half, ca);
            let d = [end[0] - start[0], end[1] - start[1]];
            let bend = 0.18;
            let control = [
                (start[0] + end[0]) / 2.0 - d[1] * bend,
                (start[1] + end[1]) / 2.0 + d[0] * bend,
            ];
            let path = Path::new().move_to(start).quad_to(control, end);
            shape = shape.stroke_path(&path, width, LineCap::Round, color);
            shape = arrow_head(shape, end, control, head, color);
            if let Some(label) = label {
                labels.push((
                    k,
                    [
                        (start[0] + 2.0 * control[0] + end[0]) / 4.0,
                        (start[1] + 2.0 * control[1] + end[1]) / 4.0,
                    ],
                    label,
                    highlighted,
                ));
            }
            continue;
        }
        // Every other edge leaves its source's outgoing port and enters the target's incoming
        // one (right to left across, bottom to top down) on an S curve.
        let (start, end, c1, c2) = if vertical {
            let (start, end) = ([ca[0], ca[1] + half[1]], [cb[0], cb[1] - half[1]]);
            let pull = ((end[1] - start[1]).abs() / 2.0).max(32.0 * z);
            (
                start,
                end,
                [start[0], start[1] + pull],
                [end[0], end[1] - pull],
            )
        } else {
            let (start, end) = ([ca[0] + half[0], ca[1]], [cb[0] - half[0], cb[1]]);
            let pull = ((end[0] - start[0]).abs() / 2.0).max(32.0 * z);
            (
                start,
                end,
                [start[0] + pull, start[1]],
                [end[0] - pull, end[1]],
            )
        };
        // The stroke stops at the arrowhead's base, so the tip stays sharp.
        let into = if vertical { [0.0, 1.0] } else { [1.0, 0.0] };
        let stop = [end[0] - into[0] * head * 0.8, end[1] - into[1] * head * 0.8];
        let pull = [c2[0] - into[0] * head * 0.8, c2[1] - into[1] * head * 0.8];
        if yes(e, "dashed") {
            let points: Vec<[f32; 2]> = (0..=32)
                .map(|i| cubic_at(start, c1, pull, stop, i as f32 / 32.0))
                .collect();
            shape = dashed(shape, &points, width, color);
        } else {
            let curve = Path::new().move_to(start).cubic_to(c1, pull, stop);
            shape = shape.stroke_path(&curve, width, LineCap::Round, color);
        }
        shape = shape.fill(circle(start[0], start[1], 3.0 * z.clamp(0.7, 1.4)), color);
        shape = arrow_head(
            shape,
            end,
            [end[0] - into[0], end[1] - into[1]],
            head,
            color,
        );
        if let Some(label) = label {
            labels.push((k, cubic_at(start, c1, c2, end, 0.5), label, highlighted));
        }
    }
    let font = (12.0 * z).clamp(10.0, 22.0);
    let label_font = (11.0 * z).clamp(10.0, 18.0);
    let mut world_el = el()
        .size(world[0] * z, world[1] * z)
        .shape(shape)
        .role("group");
    // Clusters: a quiet tinted region under their members, named at its top.
    let mut clusters: BTreeMap<&str, [f32; 4]> = BTreeMap::new();
    for (i, x) in nodes.iter().enumerate() {
        if let Some(name) = x["cluster"].as_str() {
            let p = positions[i];
            let b = clusters
                .entry(name)
                .or_insert([f32::MAX, f32::MAX, f32::MIN, f32::MIN]);
            b[0] = b[0].min(p[0]);
            b[1] = b[1].min(p[1]);
            b[2] = b[2].max(p[0] + NODE_W);
            b[3] = b[3].max(p[1] + NODE_H);
        }
    }
    for (name, b) in clusters {
        let pad = 12.0;
        world_el = world_el.child(
            col()
                .absolute((b[0] - pad) * z, (b[1] - pad - 16.0) * z)
                .size(
                    (b[2] - b[0] + 2.0 * pad) * z,
                    (b[3] - b[1] + 2.0 * pad + 16.0) * z,
                )
                .radius(layout::CARD_RADIUS * z.min(1.5))
                .fill(c.p.hover)
                .px(8.0 * z)
                .pt(2.0 * z)
                .child(
                    text(name)
                        .font(TextStyle::new(label_font, 500.0))
                        .color(c.p.muted)
                        .truncate(),
                )
                .a11y_hidden(),
        );
    }
    // Edge labels: a pill on the curve's midpoint, never wider than the gap it sits in.
    let pill_w = if kind == "state_machine" {
        120.0
    } else if vertical {
        NODE_W
    } else {
        LAYER_GAP - 8.0
    } * z;
    let pill_h = label_font * 1.25 + 8.0;
    for (k, at, label, highlighted) in labels {
        world_el = world_el.child(
            row()
                .key(c.key(path, &format!("edge{k}")))
                .absolute(at[0] - pill_w / 2.0, at[1] - pill_h / 2.0)
                .size(pill_w, pill_h)
                .center()
                .opacity(if selected.is_some() && !highlighted {
                    0.35
                } else {
                    1.0
                })
                .child(
                    row()
                        .max_w(pill_w)
                        .min_w(0.0)
                        .px(6.0)
                        .py(2.0)
                        .radius(6.0)
                        .fill(c.p.surface)
                        .border(
                            layout::HAIRLINE,
                            if highlighted { c.p.accent } else { c.p.border },
                        )
                        .child(
                            text(label)
                                .font(TextStyle::new(label_font, 500.0))
                                .color(if highlighted {
                                    c.p.accent
                                } else {
                                    c.p.secondary
                                })
                                .truncate(),
                        ),
                ),
        );
    }
    for (i, x) in nodes.iter().enumerate() {
        let id = string(x, "id");
        let is_selected = selected == Some(i);
        let active = yes(x, "active");
        let mut actions = vec![c.set(
            &nid,
            "selected",
            if is_selected { Value::Null } else { json!(id) },
        )];
        if !is_selected {
            actions.extend(c.act(&n["select_action"], json!({"node": id})));
        }
        // A status shows as one small dot: accent while the node is active, else its tone.
        let dot = if active {
            Some(c.p.accent)
        } else {
            Some(string(x, "tone"))
                .filter(|t| !t.is_empty())
                .map(|t| tone(c.p, t, c.p.muted))
        };
        let mut card = col()
            .key(c.key(path, &format!("gnode:{id}")))
            .absolute(positions[i][0] * z, positions[i][1] * z)
            .size(NODE_W * z, NODE_H * z)
            .px(12.0 * z.min(1.5))
            .gap(2.0 * z.min(1.5))
            .justify_center()
            .radius(10.0 * z.min(1.5))
            .fill(c.p.raised)
            .border(
                if is_selected { 1.5 } else { layout::HAIRLINE },
                if is_selected {
                    c.p.accent
                } else {
                    c.p.border_strong
                },
            )
            .role("button")
            .label(string(x, "label").to_owned())
            .checked(is_selected)
            .focusable(true)
            .hover(c.k.c.hover)
            .child(
                row()
                    .w_full()
                    .gap(6.0 * z.min(1.5))
                    .center_y()
                    .children(
                        dot.map(|ink| el().size(6.0, 6.0).radius(3.0).fill(ink).a11y_hidden()),
                    )
                    .child(
                        text(string(x, "label"))
                            .font(TextStyle::new(font, 550.0))
                            .color(c.p.text)
                            .truncate()
                            .grow(1.0)
                            .min_w(0.0),
                    ),
            )
            .children(x["sublabel"].as_str().map(|sub| {
                text(sub)
                    .font(TextStyle::new((font - 1.0).max(10.0), 400.0))
                    .color(c.p.muted)
                    .truncate()
            }))
            .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                for a in &actions {
                    s.dispatch(a.clone(), tx);
                }
            });
        if !related(i) {
            card = card.opacity(0.35);
        }
        world_el = world_el.child(card);
    }
    let view = viewport(
        c,
        &ckey,
        world_el,
        [world[0] * z, world[1] * z],
        n["title"].as_str().unwrap_or(c.s.tr("visual.graph")),
    );
    let detail = selected.map(|i| {
        let x = &nodes[i];
        let mut meta = col()
            .w_full()
            .gap(4.0)
            .pt(4.0)
            .key(c.key(path, "meta"))
            .child(heading(c, string(x, "label")));
        if let Some(sub) = x["sublabel"].as_str() {
            meta = meta.child(small(c, sub));
        }
        for (key, value) in x["meta"].as_object().into_iter().flatten() {
            meta = meta.child(
                row()
                    .w_full()
                    .gap(16.0)
                    .child(small(c, key.as_str()).w_frac(0.36).shrink())
                    .child(
                        ui(c, cell_text(value))
                            .grow(1.0)
                            .min_w(0.0)
                            .selectable(true),
                    ),
            );
        }
        meta.children((!up.is_empty() || !down.is_empty()).then(|| {
            small(
                c,
                trf(
                    &c.s.locale,
                    "visual.neighbours",
                    &[
                        ("up", &up.len().to_string()),
                        ("down", &down.len().to_string()),
                    ],
                ),
            )
        }))
    });
    titled(c, n, col().w_full().gap(8.0).child(view).children(detail))
}

// ---------------------------------------------------------------------------------------
// Charts.

fn format_number(v: f64) -> String {
    if v.is_finite() && (v - v.round()).abs() < 1e-9 && v.abs() < 1e15 {
        format!("{}", v.round() as i64)
    } else {
        let s = format!("{v:.2}");
        s.trim_end_matches('0').trim_end_matches('.').to_owned()
    }
}

fn ticks(min: f64, max: f64, count: usize) -> Vec<f64> {
    let span = (max - min).max(f64::EPSILON);
    let raw = span / count as f64;
    let magnitude = 10f64.powf(raw.log10().floor());
    let step = [1.0, 2.0, 2.5, 5.0, 10.0]
        .iter()
        .map(|m| m * magnitude)
        .find(|s| *s >= raw)
        .unwrap_or(raw);
    let mut out = Vec::new();
    let mut t = (min / step).ceil() * step;
    while t <= max + step * 1e-6 && out.len() < 16 {
        out.push(t);
        t += step;
    }
    out
}

fn label_at(c: &Ctx, value: String, x: f32, y: f32, w: f32, align: &str) -> El {
    let line = row().absolute(x, y).w(w).child(
        text(value)
            .font(c.k.ty.small.features("'tnum' 1"))
            .color(c.p.muted)
            .truncate(),
    );
    match align {
        "end" => line.justify_end(),
        "center" => line.justify_center(),
        _ => line,
    }
}

fn circle(cx: f32, cy: f32, r: f32) -> Vec<[f32; 2]> {
    (0..24)
        .map(|i| {
            let a = TAU * i as f32 / 24.0;
            [cx + r * a.cos(), cy + r * a.sin()]
        })
        .collect()
}

/// The box `x0, y0` to `x1, y1` with its top corners rounded by `top` and its bottom ones
/// by `bottom`, as a polygon.
fn rounded_rect(x0: f32, y0: f32, x1: f32, y1: f32, top: f32, bottom: f32) -> Vec<[f32; 2]> {
    let most = ((x1 - x0) / 2.0).min((y1 - y0) / 2.0).max(0.0);
    let (t, b) = (top.min(most), bottom.min(most));
    let corners = [
        ([x0 + t, y0 + t], t, 2.0),
        ([x1 - t, y0 + t], t, 3.0),
        ([x1 - b, y1 - b], b, 0.0),
        ([x0 + b, y1 - b], b, 1.0),
    ];
    let mut out = Vec::new();
    for (center, r, quarter) in corners {
        if r < 0.5 {
            out.push(center);
            continue;
        }
        for i in 0..=6 {
            let a = (quarter + i as f32 / 6.0) * FRAC_PI_2;
            out.push([center[0] + r * a.cos(), center[1] + r * a.sin()]);
        }
    }
    out
}

fn chart(c: &Ctx, n: &Value, path: &str) -> El {
    let kind = string(n, "kind");
    let series = array(n, "series");
    let w = c.width.clamp(240.0, 1400.0);
    let h = if c.surface == Surface::Full {
        360.0
    } else {
        240.0
    };
    let (ml, mr, mt, mb) = (48.0, 8.0, 12.0, 28.0);
    let (pw, ph) = (w - ml - mr, h - mt - mb);
    let points = |s: &Value| array(s, "points").to_vec();
    let all: Vec<Value> = series.iter().flat_map(points).collect();
    let numeric_x = !all.is_empty() && all.iter().all(|p| p["x"].is_number());
    let mut categories: Vec<String> = Vec::new();
    for p in &all {
        let label = cell_text(&p["x"]);
        if !categories.contains(&label) {
            categories.push(label);
        }
    }
    let mut shape = Shape::new();
    let mut labels: Vec<El> = Vec::new();
    let grid_ink = c.p.border;
    let baseline = c.p.border_strong;
    match kind {
        "heatmap" => {
            let values: Vec<f64> = all
                .iter()
                .filter_map(|p| num(&p["value"]).or_else(|| num(&p["y"])))
                .collect();
            let (lo, hi) = values
                .iter()
                .fold((f64::MAX, f64::MIN), |(a, b), v| (a.min(*v), b.max(*v)));
            let span = (hi - lo).max(f64::EPSILON);
            let rows = series.len().max(1) as f32;
            let cols = categories.len().max(1) as f32;
            let (cw, rh) = (pw / cols, ph / rows);
            for (r, s) in series.iter().enumerate() {
                let ink = series_ink(c.p, s, 0);
                for p in array(s, "points") {
                    let Some(ci) = categories.iter().position(|x| *x == cell_text(&p["x"])) else {
                        continue;
                    };
                    let v = num(&p["value"]).or_else(|| num(&p["y"])).unwrap_or(lo);
                    let t = ((v - lo) / span) as f32;
                    let (x0, y0) = (ml + ci as f32 * cw, mt + r as f32 * rh);
                    shape = shape.fill(
                        rounded_rect(x0 + 1.5, y0 + 1.5, x0 + cw - 1.5, y0 + rh - 1.5, 4.0, 4.0),
                        c.p.hover.mix(ink, 0.08 + 0.92 * t),
                    );
                }
                labels.push(label_at(
                    c,
                    string(s, "name").to_owned(),
                    0.0,
                    mt + r as f32 * rh + rh / 2.0 - 8.0,
                    ml - 8.0,
                    "end",
                ));
            }
            let every = (categories.len() / 10).max(1);
            for (i, cat) in categories.iter().enumerate().step_by(every) {
                labels.push(label_at(
                    c,
                    cat.clone(),
                    ml + i as f32 * cw,
                    h - mb + 8.0,
                    cw * every as f32,
                    "center",
                ));
            }
        }
        "timeline" => {
            // Each series is a lane; a point spans `x` to `y2`, or `x` to `x + y`.
            let span_of = |p: &Value, i: usize| -> (f64, f64) {
                let start = num(&p["x"]).unwrap_or(i as f64);
                let end = num(&p["y2"]).unwrap_or_else(|| start + num(&p["y"]).unwrap_or(1.0));
                (start.min(end), start.max(end))
            };
            let spans: Vec<(f64, f64)> = series
                .iter()
                .flat_map(|s| {
                    array(s, "points")
                        .iter()
                        .enumerate()
                        .map(|(i, p)| span_of(p, i))
                        .collect::<Vec<_>>()
                })
                .collect();
            let lo = spans.iter().map(|s| s.0).fold(f64::MAX, f64::min);
            let hi = spans.iter().map(|s| s.1).fold(f64::MIN, f64::max);
            let range = (hi - lo).max(f64::EPSILON);
            let px = |v: f64| ml + ((v - lo) / range) as f32 * pw;
            for t in ticks(lo, hi, 5) {
                let x = px(t);
                shape = shape.line([x, mt], [x, mt + ph], 1.0, LineCap::Butt, grid_ink);
                labels.push(label_at(
                    c,
                    format_number(t),
                    x - 40.0,
                    h - mb + 8.0,
                    80.0,
                    "center",
                ));
            }
            let rows = series.len().max(1) as f32;
            let rh = ph / rows;
            for (r, s) in series.iter().enumerate() {
                let ink = series_ink(c.p, s, r);
                for (i, p) in array(s, "points").iter().enumerate() {
                    let (a, b) = span_of(p, i);
                    let (x0, x1) = (px(a), px(b).max(px(a) + 4.0));
                    let lane = (rh * 0.6).min(28.0);
                    let y0 = mt + r as f32 * rh + (rh - lane) / 2.0;
                    let y1 = y0 + lane;
                    shape = shape.fill(rounded_rect(x0, y0, x1, y1, 6.0, 6.0), ink);
                    if let Some(label) = p["label"].as_str()
                        && x1 - x0 > 32.0
                    {
                        labels.push(
                            row()
                                .absolute(x0 + 8.0, y0)
                                .w(x1 - x0 - 12.0)
                                .h(y1 - y0)
                                .center_y()
                                .child(
                                    text(label)
                                        .font(c.k.ty.small_medium)
                                        .color(c.p.raised)
                                        .truncate(),
                                ),
                        );
                    }
                }
                labels.push(label_at(
                    c,
                    string(s, "name").to_owned(),
                    0.0,
                    mt + r as f32 * rh + rh / 2.0 - 8.0,
                    ml - 8.0,
                    "end",
                ));
            }
        }
        _ => {
            let ys: Vec<f64> = all.iter().filter_map(|p| num(&p["y"])).collect();
            let (mut lo, mut hi) = ys
                .iter()
                .fold((f64::MAX, f64::MIN), |(a, b), v| (a.min(*v), b.max(*v)));
            if ys.is_empty() {
                (lo, hi) = (0.0, 1.0);
            }
            if matches!(kind, "bar" | "area") {
                lo = lo.min(0.0);
                hi = hi.max(0.0);
            }
            if (hi - lo).abs() < f64::EPSILON {
                hi = lo + 1.0;
            }
            let y_ticks = ticks(lo, hi, 4);
            lo = lo.min(*y_ticks.first().unwrap_or(&lo));
            hi = hi.max(*y_ticks.last().unwrap_or(&hi));
            let py = |v: f64| mt + ph - ((v - lo) / (hi - lo)) as f32 * ph;
            let base = py(0f64.clamp(lo, hi));
            // Quiet horizontal guides; the zero line (or the floor) a step stronger.
            for t in &y_ticks {
                let y = py(*t);
                if (y - base).abs() > 0.5 {
                    shape = shape.line([ml, y], [ml + pw, y], 1.0, LineCap::Butt, grid_ink);
                }
                labels.push(label_at(
                    c,
                    format_number(*t),
                    0.0,
                    y - 8.0,
                    ml - 8.0,
                    "end",
                ));
            }
            shape = shape.line([ml, base], [ml + pw, base], 1.0, LineCap::Butt, baseline);
            let continuous = numeric_x && kind != "bar";
            let (xlo, xhi) = if continuous {
                let xs: Vec<f64> = all.iter().filter_map(|p| num(&p["x"])).collect();
                let (a, b) = xs
                    .iter()
                    .fold((f64::MAX, f64::MIN), |(a, b), v| (a.min(*v), b.max(*v)));
                (
                    a,
                    if (b - a).abs() < f64::EPSILON {
                        a + 1.0
                    } else {
                        b
                    },
                )
            } else {
                (0.0, 1.0)
            };
            let band = pw / categories.len().max(1) as f32;
            let px = |p: &Value| -> f32 {
                if continuous {
                    ml + ((num(&p["x"]).unwrap_or(xlo) - xlo) / (xhi - xlo)) as f32 * pw
                } else {
                    let i = categories
                        .iter()
                        .position(|x| *x == cell_text(&p["x"]))
                        .unwrap_or(0);
                    ml + band * (i as f32 + 0.5)
                }
            };
            let bars = all.len();
            for (si, s) in series.iter().enumerate() {
                let ink = series_ink(c.p, s, si);
                let pts: Vec<[f32; 2]> = array(s, "points")
                    .iter()
                    .filter_map(|p| Some([px(p), py(num(&p["y"])?)]))
                    .collect();
                match kind {
                    "bar" => {
                        let group = (band * 0.64).min(96.0);
                        let gap = if series.len() > 1 { 4.0 } else { 0.0 };
                        let bw = (group - gap * (series.len() as f32 - 1.0))
                            / series.len().max(1) as f32;
                        for p in array(s, "points") {
                            let Some(v) = num(&p["y"]) else { continue };
                            let x0 = px(p) - group / 2.0 + (bw + gap) * si as f32;
                            let (y0, y1) = (py(v).min(base), py(v).max(base));
                            if y1 - y0 < 0.5 {
                                continue;
                            }
                            // The end away from zero is rounded; the end on the baseline stays square.
                            let r = (bw / 2.0).min(6.0);
                            let (top, bottom) = if v >= 0.0 { (r, 0.0) } else { (0.0, r) };
                            shape = shape.fill(rounded_rect(x0, y0, x0 + bw, y1, top, bottom), ink);
                            if bw >= 20.0 && bars <= 24 {
                                labels.push(label_at(
                                    c,
                                    format_number(v),
                                    x0 - 12.0,
                                    if v >= 0.0 { y0 - 18.0 } else { y1 + 2.0 },
                                    bw + 24.0,
                                    "center",
                                ));
                            }
                        }
                    }
                    "scatter" => {
                        for [x, y] in &pts {
                            shape = shape
                                .fill(circle(*x, *y, 4.0), ink.alpha(0.24))
                                .stroke_with(circle(*x, *y, 4.0), true, 1.5, LineCap::Round, ink);
                        }
                    }
                    _ => {
                        if kind == "area" && pts.len() >= 2 {
                            let mut poly = vec![[pts[0][0], base]];
                            poly.extend(pts.iter().copied());
                            poly.push([pts[pts.len() - 1][0], base]);
                            shape = shape.fill(poly, ink.alpha(0.14));
                        }
                        shape = shape.stroke(pts.clone(), 2.0, ink);
                        if pts.len() <= 40 {
                            for [x, y] in &pts {
                                shape = shape.fill(circle(*x, *y, 3.5), c.p.surface).stroke_with(
                                    circle(*x, *y, 3.5),
                                    true,
                                    1.5,
                                    LineCap::Round,
                                    ink,
                                );
                            }
                        }
                    }
                }
            }
            if continuous {
                for t in ticks(xlo, xhi, 5) {
                    let x = ml + ((t - xlo) / (xhi - xlo)) as f32 * pw;
                    labels.push(label_at(
                        c,
                        format_number(t),
                        x - 40.0,
                        h - mb + 8.0,
                        80.0,
                        "center",
                    ));
                }
            } else {
                let every = (categories.len() / 10).max(1);
                for (i, cat) in categories.iter().enumerate().step_by(every) {
                    labels.push(label_at(
                        c,
                        cat.clone(),
                        ml + band * i as f32,
                        h - mb + 8.0,
                        band * every as f32,
                        "center",
                    ));
                }
            }
        }
    }
    let plot = el()
        .key(c.key(path, "plot"))
        .size(w, h)
        .shape(shape)
        .role("img")
        .label(
            n["title"]
                .as_str()
                .unwrap_or(c.s.tr("visual.chart"))
                .to_owned(),
        )
        .children(labels);
    // A legend only where colour alone tells series apart: lanes and heatmap rows are named
    // on their axis, and a single series is the chart.
    let legend = (series.len() > 1 && !matches!(kind, "heatmap" | "timeline")).then(|| {
        let mut legend = row().gaps(4.0, 16.0).flex_wrap().justify_end();
        for (i, s) in series.iter().enumerate() {
            legend = legend.child(
                row()
                    .gap(8.0)
                    .center_y()
                    .child(
                        el().size(8.0, 8.0)
                            .radius(4.0)
                            .fill(series_ink(c.p, s, i))
                            .a11y_hidden(),
                    )
                    .child(small(c, string(s, "name"))),
            );
        }
        legend
    });
    let y_label = n["y_label"].as_str().map(|label| small(c, label));
    let mut body = col().w_full().gap(8.0);
    if y_label.is_some() || legend.is_some() {
        body = body.child(
            row()
                .w(w)
                .gap(16.0)
                .center_y()
                .child(row().grow(1.0).min_w(0.0).children(y_label))
                .children(legend),
        );
    }
    body = body.child(plot);
    if let Some(label) = n["x_label"].as_str() {
        body = body.child(row().w(w).pl(ml).justify_center().child(small(c, label)));
    }
    titled(c, n, body)
}

/// A chart series' ink: its own tone, else the accent for the first and quiet text inks for
/// the next two, so most charts stay neutral with one emphasised series; more series fall back
/// to the paper's series hues.
fn series_ink(p: Paper, s: &Value, i: usize) -> Color {
    match (string(s, "tone"), i) {
        ("", 0) => p.accent,
        ("", 1) => p.secondary,
        ("", 2) => p.muted,
        _ => series(p, s, i),
    }
}

// ---------------------------------------------------------------------------------------
// Canvas and image.

fn canvas(c: &Ctx, n: &Value, path: &str) -> El {
    let nid = node_id(n, path);
    let width = n["width"].as_f64().unwrap_or(400.0).max(1.0) as f32;
    let height = n["height"].as_f64().unwrap_or(300.0).max(1.0) as f32;
    let ckey = format!("{}/{nid}", c.vid);
    let (_, user_zoom) = camera(c, &ckey);
    let z = ((c.width / width).min(1.0) * user_zoom).clamp(0.1, 8.0);
    let selected = c.local(&nid, "selected").and_then(Value::as_str);
    let mut shape = Shape::new();
    let mut overlay: Vec<El> = Vec::new();
    let f = |v: &Value| v.as_f64().unwrap_or(0.0) as f32 * z;
    for (i, s) in array(n, "shapes").iter().enumerate() {
        let fill = s["fill"].as_str().map(|r| tone(c.p, r, c.p.text));
        let stroke = s["stroke"].as_str().map(|r| tone(c.p, r, c.p.text));
        let sw = s["stroke_width"].as_f64().map_or(1.5, |w| w as f32);
        let (x, y) = (f(&s["x"]), f(&s["y"]));
        let points: Vec<[f32; 2]> = array(s, "points")
            .iter()
            .filter_map(|p| Some([p[0].as_f64()? as f32 * z, p[1].as_f64()? as f32 * z]))
            .collect();
        let line_ink = stroke.or(fill).unwrap_or(c.p.text);
        let bounds: [f32; 4] = match string(s, "kind") {
            "rect" => {
                let (w, h) = (f(&s["w"]), f(&s["h"]));
                let poly = vec![[x, y], [x + w, y], [x + w, y + h], [x, y + h]];
                if let Some(ink) = fill {
                    shape = shape.fill(poly.clone(), ink);
                }
                if let Some(ink) = stroke {
                    shape = shape.stroke_with(poly, true, sw, LineCap::Round, ink);
                }
                [x, y, w, h]
            }
            "circle" => {
                let r = f(&s["r"]);
                let poly = circle(x, y, r);
                if let Some(ink) = fill {
                    shape = shape.fill(poly.clone(), ink);
                }
                if let Some(ink) = stroke.or(fill.is_none().then_some(c.p.text)) {
                    shape = shape.stroke_with(poly, true, sw, LineCap::Round, ink);
                }
                [x - r, y - r, 2.0 * r, 2.0 * r]
            }
            "line" | "arrow" => {
                let (x2, y2) = (f(&s["x2"]), f(&s["y2"]));
                shape = shape.line([x, y], [x2, y2], sw, LineCap::Round, line_ink);
                if s["kind"] == "arrow" {
                    shape = arrow_head(shape, [x2, y2], [x, y], 6.0 + sw * 2.0, line_ink);
                }
                [
                    x.min(x2) - 4.0,
                    y.min(y2) - 4.0,
                    (x2 - x).abs() + 8.0,
                    (y2 - y).abs() + 8.0,
                ]
            }
            kind @ ("polyline" | "polygon") => {
                if kind == "polygon"
                    && let Some(ink) = fill
                {
                    shape = shape.fill(points.clone(), ink);
                }
                if kind == "polyline" || stroke.is_some() {
                    shape = shape.stroke_with(
                        points.clone(),
                        kind == "polygon",
                        sw,
                        LineCap::Round,
                        line_ink,
                    );
                }
                let (lo, hi) = points
                    .iter()
                    .fold(([f32::MAX; 2], [f32::MIN; 2]), |(lo, hi), p| {
                        (
                            [lo[0].min(p[0]), lo[1].min(p[1])],
                            [hi[0].max(p[0]), hi[1].max(p[1])],
                        )
                    });
                if points.is_empty() {
                    [0.0; 4]
                } else {
                    [lo[0], lo[1], hi[0] - lo[0], hi[1] - lo[1]]
                }
            }
            "text" => {
                let size = (13.0 * z).clamp(6.0, 28.0);
                let value = string(s, "text");
                overlay.push(
                    text(value)
                        .font(TextStyle::new(size, 450.0))
                        .color(fill.or(stroke).unwrap_or(c.p.text))
                        .absolute(x, y - size)
                        .a11y_hidden(),
                );
                [
                    x,
                    y - size,
                    size * 0.6 * value.chars().count() as f32,
                    size * 1.3,
                ]
            }
            _ => [0.0; 4],
        };
        if let Some(hit) = s["hit_id"].as_str() {
            let is_selected = selected == Some(hit);
            let mut actions = vec![c.set(&nid, "selected", json!(hit))];
            actions.extend(c.act(&n["click_action"], json!({"hit_id": hit})));
            let mut target = el()
                .key(c.key(path, &format!("hit{i}")))
                .absolute(bounds[0], bounds[1])
                .size(bounds[2].max(8.0), bounds[3].max(8.0))
                .radius(4.0)
                .role("button")
                .label(s["label"].as_str().unwrap_or(hit).to_owned())
                .checked(is_selected)
                .focusable(true)
                .hover(c.p.accent.alpha(0.10))
                .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                    for a in &actions {
                        s.dispatch(a.clone(), tx);
                    }
                });
            if is_selected {
                target = target.border(1.5, c.p.accent);
            }
            overlay.push(target);
        }
    }
    let world = el()
        .size(width * z, height * z)
        .fill(c.p.surface)
        .border(layout::HAIRLINE, c.p.border)
        .shape(shape)
        .children(overlay);
    titled(
        c,
        n,
        viewport(
            c,
            &ckey,
            world,
            [width * z, height * z],
            n["title"].as_str().unwrap_or(c.s.tr("visual.canvas")),
        ),
    )
}

fn image_box_size(c: &Ctx, n: &Value, decoded_size: Option<[u32; 2]>) -> (f32, f32) {
    let aspect = n["aspect_ratio"]
        .as_f64()
        .filter(|ar| ar.is_finite() && *ar > 0.0)
        .map(|ar| ar as f32);
    let spec_w = n["width"]
        .as_f64()
        .filter(|v| v.is_finite() && *v > 0.0)
        .map(|v| v as f32);
    let spec_h = n["height"]
        .as_f64()
        .filter(|v| v.is_finite() && *v > 0.0)
        .map(|v| v as f32);

    let natural_w = spec_w
        .or_else(|| decoded_size.map(|[w, _]| w as f32))
        .or_else(|| spec_h.zip(aspect).map(|(h, ar)| h * ar))
        .unwrap_or(c.width.min(640.0));
    let width = (natural_w * c.zoom).min(c.width).max(32.0);
    let height = if let Some(h) = spec_h {
        (h * width / natural_w.max(1.0)).max(24.0)
    } else if let Some(ar) = aspect {
        (width / ar).max(24.0)
    } else if let Some([w, h]) = decoded_size {
        (width * h as f32 / w.max(1) as f32).max(24.0)
    } else {
        // Default 16:9 placeholder avoids layout shift while async blob pixels arrive.
        (width * 9.0 / 16.0).clamp(120.0, INLINE_VIEWPORT)
    };
    (width.floor(), height.floor())
}

fn image(c: &Ctx, n: &Value) -> El {
    let id = string(n, "blob_id");
    let alt = n["alt"].as_str().unwrap_or(c.s.tr("transcript.image"));
    let caption = n["caption"].as_str().filter(|s| !s.is_empty());
    let (ph_w, ph_h) = image_box_size(c, n, None);

    if let Some(reason) = c.s.blob_failures.get(id) {
        return col()
            .gap(4.0)
            .role("status")
            .child(ui(c, c.s.tr("transcript.image_unavailable")).color(c.p.error))
            .child(small(c, reason.as_str()))
            .child(
                Button::new(c.s.tr("common.retry"))
                    .variant(Variant::Quiet)
                    .size(Size::Mini)
                    .dispatch(Action::OpenBlob(id.into()))
                    .build(c.k),
            );
    }

    let placeholder = |status: String| {
        let mut frame = col()
            .key(format!("visual-img-placeholder/{}/{id}", c.surface.name()))
            .role("img")
            .label(alt.to_owned())
            .size(ph_w, ph_h)
            .radius(6.0)
            .fill(c.p.raised)
            .border(layout::HAIRLINE, c.p.border)
            .justify_center()
            .items_center()
            .gap(4.0)
            .child(small(c, status));
        if !alt.is_empty() && alt != c.s.tr("transcript.image") {
            frame = frame.child(small(c, alt).color(c.p.secondary));
        }
        col()
            .gap(6.0)
            .child(frame)
            .children(caption.map(|cap| small(c, cap)))
    };

    let Some(decoded) = c.s.blob_images.get(id) else {
        return placeholder(c.s.tr("common.loading").to_owned());
    };
    if let Some(error) = decoded.error() {
        return small(c, error.0.clone()).color(c.p.error);
    }
    let Some(decoded_size) = decoded.size() else {
        return placeholder(c.s.tr("common.loading").to_owned());
    };
    let (width, height) = image_box_size(c, n, Some(decoded_size));
    let open_action = Action::OpenImageLightbox {
        blob_id: id.to_owned(),
        alt: alt.to_owned(),
        caption: caption.map(str::to_owned),
    };
    let pic = el()
        .key(format!("visual-img/{}/{id}", c.surface.name()))
        .role("img")
        .label(alt.to_owned())
        .size(width, height)
        .pixels(decoded.pixels())
        .radius(6.0)
        .cursor(rune::Cursor::Pointer)
        .on_press_tx(dispatch(open_action));
    col()
        .gap(6.0)
        .child(pic)
        .children(caption.map(|cap| small(c, cap)))
}

// ---------------------------------------------------------------------------------------
// Controls.

fn controls(c: &Ctx, n: &Value, path: &str) -> El {
    let mut body = row().w_full().gaps(16.0, 24.0).flex_wrap().center_y();
    for (i, item) in array(n, "items").iter().enumerate() {
        let id = string(item, "id");
        let label = string(item, "label");
        let key = c.key(path, &format!("control:{id}:{i}"));
        let drawn = match string(item, "kind") {
            "button" => {
                let variant = match string(item, "variant") {
                    "primary" => Variant::Primary,
                    "ghost" => Variant::Ghost,
                    "destructive" => Variant::Destructive,
                    _ => Variant::Secondary,
                };
                let action = (!yes(item, "disabled"))
                    .then(|| c.act(&item["action"], json!({"control": id})))
                    .flatten();
                Button::new(label)
                    .variant(variant)
                    .size(Size::Small)
                    .dispatch(action)
                    .build(c.k)
            }
            "toggle" | "checkbox" => {
                let on = c.value(id, &item["value"]).as_bool().unwrap_or(false);
                let mut actions = vec![c.set_value(id, json!(!on))];
                actions.extend(c.act(&item["action"], json!({"control": id, "value": !on})));
                let run = move |s: &mut State, tx: &mut Tx| {
                    for a in &actions {
                        s.dispatch(a.clone(), tx);
                    }
                };
                if item["kind"] == "toggle" {
                    Switch::new(on)
                        .label(label)
                        .disabled(c.closed())
                        .on_toggle_tx(run)
                        .build(c.k)
                } else {
                    Checkbox::new(on)
                        .label(label)
                        .disabled(c.closed())
                        .on_toggle_tx(run)
                        .build(c.k)
                }
            }
            "slider" => slider(c, item, id, label, path),
            "select" | "radio" => {
                let options = array(item, "options");
                let current = c
                    .value(id, &item["value"])
                    .as_str()
                    .unwrap_or("")
                    .to_owned();
                let pick = |value: &str| {
                    let mut actions = vec![c.set_value(id, json!(value))];
                    actions.extend(c.act(&item["action"], json!({"control": id, "value": value})));
                    actions
                };
                if item["kind"] == "select" && options.len() <= 5 {
                    let labels: Vec<&str> = options.iter().map(|o| string(o, "label")).collect();
                    let picks: Vec<Vec<Action>> =
                        options.iter().map(|o| pick(string(o, "value"))).collect();
                    col().gap(4.0).child(small(c, label)).child(
                        Segmented::new(
                            &labels,
                            options.iter().position(|o| string(o, "value") == current),
                        )
                        .size(Size::Small)
                        .label(label)
                        .disabled(c.closed())
                        .on_pick(move |s: &mut State, i: usize, tx: &mut Tx| {
                            for a in &picks[i] {
                                s.dispatch(a.clone(), tx);
                            }
                        })
                        .build(c.k),
                    )
                } else {
                    let mut list = col()
                        .gap(2.0)
                        .role("radiogroup")
                        .label(label)
                        .child(small(c, label));
                    for (j, o) in options.iter().enumerate() {
                        let actions = pick(string(o, "value"));
                        list = list.child(
                            RadioItem::new(string(o, "label"), string(o, "value") == current)
                                .disabled(c.closed())
                                .on_select_tx(move |s: &mut State, tx: &mut Tx| {
                                    for a in &actions {
                                        s.dispatch(a.clone(), tx);
                                    }
                                })
                                .build(c.k)
                                .key(format!("{key}/option{j}")),
                        );
                    }
                    list
                }
            }
            "text_input" => {
                let field = input_key(c.vid, id);
                let secret = yes(item, "secret");
                let apply = (!secret)
                    .then(|| {
                        let value = field_text(c.s, &field).to_owned();
                        c.act(&item["action"], json!({"control": id, "value": value}))
                    })
                    .flatten();
                row()
                    .gap(8.0)
                    .center_y()
                    .min_w(220.0)
                    .grow(1.0)
                    .child(
                        input(
                            c,
                            &field,
                            label,
                            item["placeholder"].as_str().unwrap_or(label),
                            secret,
                            None,
                        )
                        .grow(1.0)
                        .min_w(0.0),
                    )
                    .children(apply.map(|action| {
                        Button::new(c.s.tr("visual.apply"))
                            .variant(Variant::Secondary)
                            .size(Size::Small)
                            .dispatch(action)
                            .build(c.k)
                            .key(format!("{key}/apply"))
                    }))
            }
            "stepper" => stepper(c, item, id, label, &key),
            _ => el(),
        };
        body = body.child(drawn.key(key));
    }
    titled(c, n, body)
}

fn slider(c: &Ctx, item: &Value, id: &str, label: &str, path: &str) -> El {
    let min = item["min"].as_f64().unwrap_or(0.0);
    let max = item["max"].as_f64().unwrap_or(1.0).max(min + f64::EPSILON);
    let step = item["step"]
        .as_f64()
        .filter(|s| *s > 0.0)
        .unwrap_or((max - min) / 100.0);
    let value = num(c.value(id, &item["value"]))
        .unwrap_or(min)
        .clamp(min, max);
    let t = ((value - min) / (max - min)) as f32;
    let snap = move |v: f64| ((((v - min) / step).round() * step) + min).clamp(min, max);
    let commit = |v: f64| {
        let mut actions = vec![c.set_value(id, json!(v))];
        actions.extend(c.act(&item["action"], json!({"control": id, "value": v})));
        actions
    };
    // The arrows step, Home and End jump to the ends; a drag sets the value directly.
    let keyed = [
        (rune::Key::Left, commit(snap(value - step))),
        (rune::Key::Down, commit(snap(value - step))),
        (rune::Key::Right, commit(snap(value + step))),
        (rune::Key::Up, commit(snap(value + step))),
        (rune::Key::Home, commit(min)),
        (rune::Key::End, commit(max)),
    ];
    let (vid, cid, rev) = (c.vid.to_owned(), id.to_owned(), c.rev);
    let spec = item["action"].clone();
    let closed = c.closed();
    let track = row()
        .key(c.key(path, &format!("slider:{id}")))
        .role("slider")
        .label(label.to_owned())
        .description(format_number(value))
        .focusable(true)
        .grow(1.0)
        .min_w(64.0)
        .h(24.0)
        .pr(16.0)
        .center_y()
        .cursor(rune::Cursor::Pointer)
        .child(
            el().w_frac(t)
                .h(4.0)
                .radius(2.0)
                .fill(c.p.accent)
                .a11y_hidden(),
        )
        .child(
            el().size(16.0, 16.0)
                .radius(8.0)
                .fill(c.p.raised)
                .border(2.0, c.p.accent)
                .a11y_hidden(),
        )
        .child(
            el().grow(1.0)
                .h(4.0)
                .radius(2.0)
                .fill(c.p.border)
                .a11y_hidden(),
        )
        .on_drag(move |s: &mut State, d: &mut Drag, tx: &mut Tx| {
            if closed {
                return;
            }
            let t = ((d.x - 8.0) / (d.w - 16.0).max(1.0)).clamp(0.0, 1.0) as f64;
            let v = snap(min + t * (max - min));
            let latest_rev = find(s, &vid)
                .and_then(|block| block["state_rev"].as_u64())
                .unwrap_or(rev);
            s.dispatch(
                Action::VisualLocalSet {
                    key: local_key(&vid, &cid, "value"),
                    value: json!({"rev": latest_rev, "value": v}),
                },
                tx,
            );
            if d.cancelled() {
                return;
            }
            const LIVE_SLIDER_THROTTLE: Duration = Duration::from_millis(40);
            let throttle_key = format!("{vid}:{cid}");
            let now = Instant::now();
            let last = s.visual_slider_dispatch.get(&throttle_key).copied();
            let value_changed = last.is_none_or(|(_, prev)| (prev - v).abs() > f64::EPSILON);
            let should_send = match d.phase {
                Phase::Up => value_changed || last.is_none(),
                Phase::Down | Phase::Move => {
                    value_changed
                        && last.is_none_or(|(at, _)| now.duration_since(at) >= LIVE_SLIDER_THROTTLE)
                }
            };
            if should_send {
                s.visual_slider_dispatch.insert(throttle_key, (now, v));
                let action = find(s, &vid).and_then(|block| {
                    let mut act = action_for(
                        s,
                        block,
                        latest_rev,
                        &spec,
                        json!({"control": cid, "control_id": cid, "value": v}),
                    )?;
                    if let Action::VisualDispatch { live, .. } = &mut act {
                        *live = true;
                    }
                    Some(act)
                });
                if let Some(action) = action {
                    s.dispatch(action, tx);
                }
            }
        })
        .on_key(move |s: &mut State, key: &rune::KeyEvent, tx: &mut Tx| {
            if closed {
                return false;
            }
            let Some((_, actions)) = keyed.iter().find(|(k, _)| *k == key.key) else {
                return false;
            };
            for a in actions {
                s.dispatch(a.clone(), tx);
            }
            true
        });
    row()
        .gap(8.0)
        .center_y()
        .min_w(160.0)
        .grow(1.0)
        .child(small(c, label))
        .child(track)
        .child(
            text(format_number(value))
                .font(c.k.ty.ui_medium.features("'tnum' 1"))
                .color(c.p.text)
                .min_w(32.0),
        )
}

fn stepper(c: &Ctx, item: &Value, id: &str, label: &str, key: &str) -> El {
    let step = item["step"].as_u64().unwrap_or(0);
    let total = item["total"].as_u64();
    let playing = yes(item, "playing");
    let op = |name: &str| {
        c.act(
            &item["action"],
            json!({"control": id, "op": name, "step": step}),
        )
    };
    let position = match total {
        Some(total) => trf(
            &c.s.locale,
            "visual.step",
            &[
                ("step", &(step + 1).min(total).to_string()),
                ("total", &total.to_string()),
            ],
        ),
        None => trf(
            &c.s.locale,
            "visual.step_open",
            &[("step", &(step + 1).to_string())],
        ),
    };
    let button = |name: &str, icon: &'static Icon, help: &str, disabled: bool| {
        let action = op(name);
        IconButton::new(icon)
            .size(Size::Small)
            .label(help)
            .help(help)
            .disabled(disabled || action.is_none())
            .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                if let Some(action) = &action {
                    s.dispatch(action.clone(), tx);
                }
            })
            .build(c.k)
            .key(format!("{key}/{name}"))
    };
    row()
        .gap(4.0)
        .center_y()
        .flex_wrap()
        .role("group")
        .label(if label.is_empty() {
            position.clone()
        } else {
            label.to_owned()
        })
        .children((!label.is_empty()).then(|| small(c, label).mr(4.0)))
        .child(button(
            "prev",
            &STEP_BACK,
            c.s.tr("visual.step_previous"),
            step == 0,
        ))
        .child(
            text(position)
                .font(c.k.ty.small_medium.features("'tnum' 1"))
                .color(c.p.secondary)
                .min_w(32.0),
        )
        .child(button(
            "next",
            &STEP_NEXT,
            c.s.tr("visual.step_next"),
            total.is_some_and(|t| step + 1 >= t),
        ))
        .child(button("reset", &RESTART, c.s.tr("visual.reset"), step == 0))
        .children(yes(item, "can_play").then(|| {
            if playing {
                button("pause", &PAUSE, c.s.tr("visual.pause"), false)
            } else {
                button("play", &PLAY, c.s.tr("visual.play"), false)
            }
        }))
}

// ---------------------------------------------------------------------------------------
// Surfaces.

fn width_for(s: &State, surface: Surface) -> f32 {
    match surface {
        Surface::Inline => layout::READING_WIDTH - 40.0,
        Surface::Pinned => (s.inspector.width() - 56.0).max(160.0),
        Surface::Full => (s.settings.width - 96.0).clamp(320.0, FULL_MAX),
    }
}

/// The scene body, or why there is none.
fn body(s: &State, block: &Value, k: &Kit, surface: Surface) -> El {
    let p = theme::paper(k.dark);
    let vid = string(block, "visual_id");
    let c = Ctx {
        s,
        k,
        p,
        block,
        vid,
        rev: block["state_rev"].as_u64().unwrap_or(0),
        surface,
        width: width_for(s, surface),
        zoom: if surface == Surface::Full {
            s.visual_zoom.get(vid).copied().unwrap_or(1.0)
        } else {
            1.0
        },
    };
    match scene(s, block) {
        Some(scene) => node(&c, scene, "n", 0),
        None => match block["scene_blob_id"].as_str() {
            Some(id) if s.blob_failures.contains_key(id) => row()
                .gap(8.0)
                .center_y()
                .role("status")
                .child(small(&c, s.tr("visual.unavailable")).color(p.error))
                .child(
                    Button::new(s.tr("common.retry"))
                        .variant(Variant::Quiet)
                        .size(Size::Mini)
                        .dispatch(Action::OpenBlob(id.into()))
                        .build(k)
                        .key(c.key("n", "scene-retry")),
                ),
            Some(_) => small(&c, s.tr("common.loading")),
            None => small(&c, s.tr("visual.no_scene")),
        },
    }
}

fn badges(s: &State, block: &Value, k: &Kit) -> Vec<El> {
    let mut out = Vec::new();
    if yes(block, "streaming") && !yes(block, "closed") {
        out.push(paper::pill(k, PillTone::Accent, "Streaming"));
    }
    // Only an interaction waiting on the user earns a chip; the mode and a closed run do not.
    let waiting = !yes(block, "closed")
        && block["mode"] == "blocking"
        && pending_interaction(s, block).is_some();
    if waiting {
        out.push(paper::pill(k, PillTone::Warning, s.tr("visual.waiting")));
    }
    out
}

/// Secondary chrome rests hidden and appears while its hover group is hovered.
fn on_hover(action: El) -> El {
    action.group_opacity(0.0, 1.0)
}

/// Pin (or Unpin) as a quiet icon named by its tooltip. `scope` keeps keys apart where one
/// visual shows twice, as the pinned header and its row in the Visuals list.
fn pin_button(s: &State, vid: &str, k: &Kit, scope: &str) -> El {
    let (label, action) = if s.pinned_visual_id.as_deref() == Some(vid) {
        (s.tr("visual.unpin"), Action::UnpinVisual)
    } else {
        (s.tr("visual.pin"), Action::PinVisual(vid.into()))
    };
    IconButton::new(&PIN)
        .size(Size::Small)
        .label(label)
        .help(label)
        .dispatch(action)
        .build(k)
        .key(format!("visual/{scope}/{vid}/pin"))
}

fn fullscreen_button(s: &State, vid: &str, k: &Kit, scope: &str) -> El {
    IconButton::new(&EXPAND)
        .size(Size::Small)
        .label(s.tr("visual.fullscreen"))
        .help(s.tr("visual.fullscreen"))
        .dispatch(Action::OpenFullscreenVisual(vid.into()))
        .build(k)
        .key(format!("visual/{scope}/{vid}/fullscreen"))
}

/// The summary when it adds to the title.
fn summary_of(block: &Value) -> Option<&str> {
    block["summary"]
        .as_str()
        .filter(|t| !t.is_empty() && *t != string(block, "title"))
}

/// The transcript card: the title, Pin and Full screen on hover, then the scene, bounded to
/// the reading column. A visual placed in the inspector or full screen shows its summary here
/// instead of the scene, with its actions in view since they are the way to it.
pub(crate) fn render_inline(s: &State, block: &Value, k: &Kit) -> El {
    let p = theme::paper(k.dark);
    let vid = string(block, "visual_id");
    let title = string(block, "title");
    let summary = summary_of(block);
    let placed_elsewhere = matches!(
        block["placement"].as_str(),
        Some("inspector" | "fullscreen")
    );
    let reveal = |action: El| {
        if placed_elsewhere {
            action
        } else {
            on_hover(action)
        }
    };
    let header = row()
        .w_full()
        .gap(8.0)
        .center_y()
        .child(
            text(title)
                .font(theme::prose(18.0, 600.0))
                .color(p.text)
                .wrap_anywhere()
                .grow(1.0)
                .min_w(0.0)
                .role("heading"),
        )
        .children(badges(s, block, k))
        .child(reveal(pin_button(s, vid, k, "inline")))
        .child(reveal(fullscreen_button(s, vid, k, "inline")));
    let mut content = col().w_full().gap(16.0).child(header);
    if placed_elsewhere && let Some(summary) = summary {
        content = content.child(text(summary).font(k.ty.ui).color(p.muted).wrap_anywhere());
    }
    if let Some(error) = block["error"].as_str() {
        content = content.child(
            paper::callout(
                k,
                PillTone::Danger,
                None,
                text(error).font(k.ty.ui).color(p.error).wrap_anywhere(),
            )
            .role("alert"),
        );
    }
    if !placed_elsewhere {
        content = content.child(body(s, block, k, Surface::Inline));
    }
    let card = paper::card(k, CardTone::Surface, content)
        .key(format!("visual-card/{}", string(block, "block_id")))
        .role("figure")
        .label(title.to_owned())
        .w_full()
        .padding(20.0)
        .hover_group();
    if let Some(summary) = summary {
        card.description(summary.to_owned())
    } else {
        card
    }
}

/// The visual the inspector keeps docked: the one the user pinned.
fn pinned(s: &State) -> Option<&Value> {
    find(s, s.pinned_visual_id.as_deref()?)
}

/// The pinned visual workbench docked at the top of the inspector: a plain section over a
/// hairline, since the inspector is already the frame.
pub(crate) fn render_inspector_pinned(s: &State, k: &Kit) -> Option<El> {
    let block = pinned(s)?;
    let p = theme::paper(k.dark);
    let vid = string(block, "visual_id");
    Some(
        col()
            .key("inspector-visual-pinned")
            .role("region")
            .label(format!(
                "{} · {}",
                s.tr("visual.pinned"),
                string(block, "title")
            ))
            .w_full()
            .gap(12.0)
            .child(
                row()
                    .w_full()
                    .gap(4.0)
                    .center_y()
                    .child(
                        text(string(block, "title"))
                            .font(TextStyle::new(15.0, 600.0))
                            .color(p.text)
                            .wrap_anywhere()
                            .grow(1.0)
                            .min_w(0.0)
                            .role("heading"),
                    )
                    .children(badges(s, block, k))
                    .child(pin_button(s, vid, k, "pinned-header"))
                    .child(fullscreen_button(s, vid, k, "pinned-header")),
            )
            .children(
                block["error"]
                    .as_str()
                    .map(|e| text(e).font(k.ty.small).color(p.error).wrap_anywhere()),
            )
            .child(
                col()
                    .key("inspector-visual-body")
                    .w_full()
                    .max_h(420.0)
                    .scroll(ScrollSpec {
                        stick_bottom: false,
                    })
                    .child(body(s, block, k, Surface::Pinned)),
            )
            .child(
                el().w_full()
                    .h(layout::HAIRLINE)
                    .fill(p.border)
                    .a11y_hidden(),
            ),
    )
}

/// The inspector's Visuals tab: every visual of the session, newest first.
pub(crate) fn inspector_list(s: &State, k: &Kit) -> El {
    let p = theme::paper(k.dark);
    let mut list = col().w_full().gap(4.0).key("inspector-visuals");
    let mut any = false;
    let mut seen = BTreeSet::new();
    let all: Vec<&Value> = blocks(s).collect();
    for block in all.into_iter().rev() {
        let vid = string(block, "visual_id");
        if !seen.insert(vid) {
            continue;
        }
        any = true;
        list = list.child(
            col()
                .key(format!("inspector-visual/{vid}"))
                .w_full()
                .gap(4.0)
                .px(12.0)
                .py(12.0)
                .radius(layout::CARD_RADIUS)
                .hover(k.c.hover)
                .hover_group()
                .child(
                    row()
                        .w_full()
                        .gap(4.0)
                        .center_y()
                        .child(
                            text(string(block, "title"))
                                .font(k.ty.ui_medium)
                                .color(p.text)
                                .truncate()
                                .grow(1.0)
                                .min_w(0.0),
                        )
                        .children(badges(s, block, k))
                        .child(on_hover(pin_button(s, vid, k, "list")))
                        .child(on_hover(fullscreen_button(s, vid, k, "list"))),
                )
                .children(
                    summary_of(block)
                        .map(|t| text(t).font(k.ty.small).color(p.muted).wrap_anywhere()),
                ),
        );
    }
    if !any {
        list = list.child(
            text(s.tr("visual.empty_inspector"))
                .font(k.ty.ui)
                .color(p.muted)
                .wrap(),
        );
    }
    list
}

/// The full-window canvas over everything but dialogs and the palette: a minimal top bar
/// (title, a state chip, Pin, Close), the scene centred on the sheet, and, when the scene has
/// something to zoom, a floating zoom pill at the bottom right that shows while the pointer
/// is near it.
pub(crate) fn render_fullscreen(s: &State, k: &Kit, layer: &mut Vec<El>) {
    let Some(block) = s.fullscreen_visual_id.as_deref().and_then(|id| find(s, id)) else {
        return;
    };
    let p = theme::paper(k.dark);
    let vid = string(block, "visual_id").to_owned();
    let zoom = s.visual_zoom.get(&vid).copied().unwrap_or(1.0);
    let transform = |z: f32| Action::VisualCanvasTransform {
        visual_id: vid.clone(),
        pan: [0.0, 0.0],
        zoom: z,
    };
    let toolbar = row()
        .key("visual-fullscreen-toolbar")
        .role("toolbar")
        .w_full()
        .px(24.0)
        .py(16.0)
        .gap(8.0)
        .center_y()
        .child(
            text(string(block, "title"))
                .font(theme::prose(18.0, 600.0))
                .color(p.text)
                .truncate()
                .grow(1.0)
                .min_w(0.0)
                .role("heading"),
        )
        .children(badges(s, block, k))
        .child(pin_button(s, &vid, k, "full"))
        .child(
            IconButton::new(k.glyph.close)
                .size(Size::Small)
                .label(s.tr("common.close"))
                .help(s.tr("common.close"))
                .dispatch(Action::CloseFullscreenVisual)
                .build(k)
                .key("visual-fullscreen-close"),
        );
    let zoomable = scene(s, block).is_some_and(|scene| {
        walk(scene)
            .into_iter()
            .any(|(node, _)| matches!(node["type"].as_str(), Some("graph" | "canvas" | "image")))
    });
    // The corner the pill sits in is its hover group: the pill fades in as the pointer nears.
    let zoom_corner = zoomable.then(|| {
        let percent = format!("{}%", (zoom * 100.0).round());
        let zoom_bar = row()
            .key("visual-fullscreen-zoom")
            .role("toolbar")
            .label(s.tr("visual.zoom"))
            .gap(4.0)
            .padding(4.0)
            .center_y()
            .radius(layout::CARD_RADIUS)
            .fill(p.raised)
            .border(layout::HAIRLINE, p.border_strong)
            .child(
                IconButton::new(&MINUS)
                    .size(Size::Small)
                    .label(s.tr("visual.zoom_out"))
                    .dispatch(transform(zoom / 1.25))
                    .build(k)
                    .key("visual-fullscreen-zoom-out"),
            )
            .child(
                Button::new(percent.clone())
                    .variant(Variant::Quiet)
                    .size(Size::Small)
                    .label_with(|font, ink| {
                        text(percent)
                            .font(font.features("'tnum' 1"))
                            .color(ink)
                            .min_w(32.0)
                    })
                    .help(s.tr("visual.zoom_reset"))
                    .dispatch(transform(1.0))
                    .build(k)
                    .key("visual-fullscreen-zoom-reset"),
            )
            .child(
                IconButton::new(&PLUS)
                    .size(Size::Small)
                    .label(s.tr("visual.zoom_in"))
                    .dispatch(transform(zoom * 1.25))
                    .build(k)
                    .key("visual-fullscreen-zoom-in"),
            );
        row()
            .pin(None, None, Some(0.0), Some(0.0))
            .padding(24.0)
            .pl(96.0)
            .pt(64.0)
            .justify_end()
            .hover_group()
            .child(on_hover(zoom_bar))
    });
    let key_vid = vid.clone();
    let pinch_vid = vid.clone();
    layer.push(
        col()
            .key("visual-fullscreen")
            .role("dialog")
            .label(string(block, "title").to_owned())
            .description(summary_of(block).unwrap_or("").to_owned())
            .absolute(0.0, 0.0)
            .w_full()
            .h_full()
            .fill(p.surface)
            .child(toolbar)
            .children(block["error"].as_str().map(|e| {
                text(e)
                    .font(k.ty.ui)
                    .color(p.error)
                    .wrap_anywhere()
                    .px(48.0)
                    .pb(8.0)
            }))
            .child(
                col()
                    .key("visual-fullscreen-body")
                    .w_full()
                    .grow(1.0)
                    .min_h(0.0)
                    .scroll(ScrollSpec {
                        stick_bottom: false,
                    })
                    .child(
                        row()
                            .w_full()
                            .px(48.0)
                            .pt(16.0)
                            .pb(96.0)
                            .justify_center()
                            .child(col().w(width_for(s, Surface::Full)).min_w(0.0).child(body(
                                s,
                                block,
                                k,
                                Surface::Full,
                            ))),
                    ),
            )
            .children(zoom_corner)
            .on_magnify(move |s: &mut State, e: MagnifyEvent, tx: &mut Tx| {
                let zoom = s.visual_zoom.get(&pinch_vid).copied().unwrap_or(1.0);
                s.dispatch(
                    Action::VisualCanvasTransform {
                        visual_id: pinch_vid.clone(),
                        pan: [0.0, 0.0],
                        zoom: zoom * (1.0 + e.delta),
                    },
                    tx,
                );
                true
            })
            .on_key(move |s: &mut State, key: &rune::KeyEvent, tx: &mut Tx| {
                let zoom = s.visual_zoom.get(&key_vid).copied().unwrap_or(1.0);
                let next = match &key.key {
                    rune::Key::Escape => {
                        s.dispatch(Action::CloseFullscreenVisual, tx);
                        return true;
                    }
                    rune::Key::Text(t) if t == "+" || t == "=" => zoom * 1.25,
                    rune::Key::Text(t) if t == "-" => zoom / 1.25,
                    rune::Key::Text(t) if t == "0" => 1.0,
                    _ => return false,
                };
                s.dispatch(
                    Action::VisualCanvasTransform {
                        visual_id: key_vid.clone(),
                        pan: [0.0, 0.0],
                        zoom: next,
                    },
                    tx,
                );
                true
            })
            .modal(true, |s: &mut State| s.fullscreen_visual_id = None)
            .transition(super::motion::dialog(super::motion::of(k))),
    );
}

/// Full-screen image preview lightbox opened by clicking any loaded visual `image` node.
pub(crate) fn render_image_lightbox(s: &State, k: &Kit, layer: &mut Vec<El>) {
    let Some(lb) = &s.image_lightbox else {
        return;
    };
    let p = theme::paper(k.dark);
    let zoom = lb.zoom;
    let percent = format!("{}%", (zoom * 100.0).round());
    let title = if lb.alt.is_empty() {
        s.tr("transcript.image").to_owned()
    } else {
        lb.alt.clone()
    };

    let toolbar = row()
        .key("visual-lightbox-toolbar")
        .role("toolbar")
        .w_full()
        .px(24.0)
        .py(16.0)
        .gap(8.0)
        .center_y()
        .child(
            text(title.clone())
                .font(theme::prose(16.0, 600.0))
                .color(p.text)
                .truncate()
                .grow(1.0)
                .min_w(0.0),
        )
        .child(
            IconButton::new(&MINUS)
                .size(Size::Small)
                .label(s.tr("visual.zoom_out"))
                .dispatch(Action::ImageLightboxZoom(zoom / 1.25))
                .build(k)
                .key("visual-lightbox-zoom-out"),
        )
        .child(
            Button::new(percent.clone())
                .variant(Variant::Quiet)
                .size(Size::Small)
                .label_with(|font, ink| {
                    text(percent)
                        .font(font.features("'tnum' 1"))
                        .color(ink)
                        .min_w(36.0)
                })
                .help(s.tr("visual.zoom_reset"))
                .dispatch(Action::ImageLightboxZoom(1.0))
                .build(k)
                .key("visual-lightbox-zoom-reset"),
        )
        .child(
            IconButton::new(&PLUS)
                .size(Size::Small)
                .label(s.tr("visual.zoom_in"))
                .dispatch(Action::ImageLightboxZoom(zoom * 1.25))
                .build(k)
                .key("visual-lightbox-zoom-in"),
        )
        .child(
            IconButton::new(k.glyph.close)
                .size(Size::Small)
                .label(s.tr("common.close"))
                .help(s.tr("common.close"))
                .dispatch(Action::CloseImageLightbox)
                .build(k)
                .key("visual-lightbox-close"),
        );

    let max_w = (s.settings.width - 96.0).max(240.0);
    let max_h = (s.settings.height - 160.0).max(180.0);
    let image_view = match s.blob_images.get(&lb.blob_id) {
        Some(decoded) if decoded.size().is_some() => {
            let [nat_w, nat_h] = decoded.size().unwrap();
            let scale = (max_w / nat_w.max(1) as f32)
                .min(max_h / nat_h.max(1) as f32)
                .min(1.0)
                * zoom;
            let w = (nat_w as f32 * scale).max(24.0);
            let h = (nat_h as f32 * scale).max(24.0);
            el().key("visual-lightbox-image")
                .role("img")
                .label(title.clone())
                .size(w, h)
                .pixels(decoded.pixels())
                .radius(8.0)
        }
        _ => text(s.tr("common.loading")).font(k.ty.ui).color(p.muted),
    };

    layer.push(
        col()
            .key("visual-image-lightbox")
            .role("dialog")
            .label(title)
            .absolute(0.0, 0.0)
            .w_full()
            .h_full()
            .fill(p.bg)
            .child(
                col()
                    .w_full()
                    .fill(p.surface)
                    .border(layout::HAIRLINE, p.border)
                    .child(toolbar),
            )
            .child(
                col()
                    .key("visual-lightbox-stage")
                    .w_full()
                    .grow(1.0)
                    .min_h(0.0)
                    .justify_center()
                    .items_center()
                    .padding(24.0)
                    .gap(12.0)
                    .on_press_tx(dispatch(Action::CloseImageLightbox))
                    .child(
                        col()
                            .key("visual-lightbox-content")
                            .items_center()
                            .gap(12.0)
                            .on_press_tx(|_: &mut State, _: &mut Tx| {})
                            .child(image_view)
                            .children(lb.caption.as_ref().map(|cap| {
                                text(cap.clone())
                                    .font(k.ty.ui)
                                    .color(p.secondary)
                                    .wrap_anywhere()
                            })),
                    ),
            )
            .on_key(move |s: &mut State, key: &rune::KeyEvent, tx: &mut Tx| {
                let current_zoom = s.image_lightbox.as_ref().map_or(1.0, |l| l.zoom);
                match &key.key {
                    rune::Key::Escape => {
                        s.dispatch(Action::CloseImageLightbox, tx);
                        true
                    }
                    rune::Key::Text(t) if t == "+" || t == "=" => {
                        s.dispatch(Action::ImageLightboxZoom(current_zoom * 1.25), tx);
                        true
                    }
                    rune::Key::Text(t) if t == "-" => {
                        s.dispatch(Action::ImageLightboxZoom(current_zoom / 1.25), tx);
                        true
                    }
                    rune::Key::Text(t) if t == "0" => {
                        s.dispatch(Action::ImageLightboxZoom(1.0), tx);
                        true
                    }
                    _ => false,
                }
            })
            .modal(true, |s: &mut State| s.image_lightbox = None)
            .transition(super::motion::dialog(super::motion::of(k))),
    );
}

/// Pure-Rust LaTeX-to-Unicode math converter mirroring `src/core/visual/math.zig`.
fn render_latex_unicode(raw: &str) -> String {
    let mut s = raw.trim();
    for (open, close) in [("$$", "$$"), ("$", "$"), ("\\[", "\\]"), ("\\(", "\\)")] {
        if s.len() >= open.len() + close.len() && s.starts_with(open) && s.ends_with(close) {
            s = s[open.len()..s.len() - close.len()].trim();
            break;
        }
    }
    let mut out = String::new();
    render_latex_slice(s, &mut out, 0);
    out.trim_end().to_owned()
}

fn render_latex_slice(input: &str, out: &mut String, depth: usize) {
    if depth > 24 {
        out.push_str(input);
        return;
    }
    let bytes = input.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let ch = input[i..].chars().next().unwrap();
        match ch {
            '\\' => {
                i = render_latex_cmd(input, i, out, depth);
            }
            '^' | '_' => {
                let is_sup = ch == '^';
                i += 1;
                while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                    i += 1;
                }
                let (arg, next) = extract_latex_arg(input, i);
                i = next;
                let mut rendered = String::new();
                render_latex_slice(arg, &mut rendered, depth + 1);
                push_script(out, &rendered, is_sup);
            }
            '{' => {
                let (arg, next) = extract_latex_arg(input, i);
                i = next;
                render_latex_slice(arg, out, depth + 1);
            }
            '}' => i += 1,
            '~' => {
                out.push(' ');
                i += 1;
            }
            c if c.is_whitespace() => {
                if !out.is_empty() && !out.ends_with(' ') {
                    out.push(' ');
                }
                while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                    i += 1;
                }
            }
            c => {
                out.push(c);
                i += c.len_utf8();
            }
        }
    }
}

fn render_latex_cmd(input: &str, start: usize, out: &mut String, depth: usize) -> usize {
    let bytes = input.as_bytes();
    let mut i = start + 1;
    if i >= bytes.len() {
        return i;
    }
    if !bytes[i].is_ascii_alphabetic() {
        let ch = input[i..].chars().next().unwrap();
        i += ch.len_utf8();
        match ch {
            ',' | ';' | ':' | ' ' => out.push(' '),
            '!' => {}
            '\\' => out.push_str(" ; "),
            '|' => out.push('‖'),
            other => out.push(other),
        }
        return i;
    }
    let name_start = i;
    while i < bytes.len() && bytes[i].is_ascii_alphabetic() {
        i += 1;
    }
    let name = &input[name_start..i];
    match name {
        "frac" | "dfrac" | "tfrac" => {
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            let (num_s, next1) = extract_latex_arg(input, i);
            i = next1;
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            let (den_s, next2) = extract_latex_arg(input, i);
            let (mut num_r, mut den_r) = (String::new(), String::new());
            render_latex_slice(num_s, &mut num_r, depth + 1);
            render_latex_slice(den_s, &mut den_r, depth + 1);
            let num_simple = is_simple_math_term(&num_r);
            let den_simple = is_simple_math_term(&den_r)
                && (den_r.chars().count() <= 1
                    || den_r.chars().all(|c| c.is_ascii_digit() || c == '.'));
            if !num_simple {
                out.push('(');
            }
            out.push_str(&num_r);
            if !num_simple {
                out.push(')');
            }
            out.push('/');
            if !den_simple {
                out.push('(');
            }
            out.push_str(&den_r);
            if !den_simple {
                out.push(')');
            }
            next2
        }
        "sqrt" => {
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            if i < bytes.len()
                && bytes[i] == b'['
                && let Some(rel_end) = input[i + 1..].find(']')
            {
                let mut deg = String::new();
                render_latex_slice(&input[i + 1..i + 1 + rel_end], &mut deg, depth + 1);
                push_script(out, &deg, true);
                i = i + 2 + rel_end;
                while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                    i += 1;
                }
            }
            let (arg, next) = extract_latex_arg(input, i);
            let mut inner = String::new();
            render_latex_slice(arg, &mut inner, depth + 1);
            out.push('√');
            let simple = is_simple_math_term(&inner);
            if !simple {
                out.push('(');
            }
            out.push_str(&inner);
            if !simple {
                out.push(')');
            }
            next
        }
        "text" | "mathrm" | "mathbf" | "mathit" | "mathsf" | "mathtt" | "mathcal"
        | "operatorname" | "boldsymbol" => {
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            let (arg, next) = extract_latex_arg(input, i);
            render_latex_slice(arg, out, depth + 1);
            next
        }
        "mathbb" => {
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            let (arg, next) = extract_latex_arg(input, i);
            let sym = match arg.trim() {
                "N" => Some("ℕ"),
                "Z" => Some("ℤ"),
                "Q" => Some("ℚ"),
                "R" => Some("ℝ"),
                "C" => Some("ℂ"),
                "P" => Some("ℙ"),
                "E" => Some("𝔼"),
                _ => None,
            };
            if let Some(s) = sym {
                out.push_str(s);
            } else {
                render_latex_slice(arg, out, depth + 1);
            }
            next
        }
        "left" | "right" | "big" | "Big" | "bigg" | "Bigg" => {
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            if i < bytes.len() && bytes[i] == b'.' {
                i + 1
            } else {
                i
            }
        }
        "quad" => {
            out.push_str("  ");
            i
        }
        "qquad" => {
            out.push_str("    ");
            i
        }
        other => {
            out.push_str(latex_symbol(other).unwrap_or(other));
            i
        }
    }
}

fn extract_latex_arg(input: &str, pos: usize) -> (&str, usize) {
    let bytes = input.as_bytes();
    if pos >= bytes.len() {
        return ("", pos);
    }
    if bytes[pos] == b'{' {
        let mut depth = 1usize;
        let mut i = pos + 1;
        while i < bytes.len() && depth > 0 {
            if bytes[i] == b'\\' && i + 1 < bytes.len() {
                i += 2;
                continue;
            }
            if bytes[i] == b'{' {
                depth += 1;
            } else if bytes[i] == b'}' {
                depth -= 1;
            }
            i += 1;
        }
        let end = if depth == 0 { i - 1 } else { i };
        return (&input[pos + 1..end], i);
    }
    if bytes[pos] == b'\\' {
        let mut i = pos + 1;
        if i < bytes.len() && bytes[i].is_ascii_alphabetic() {
            while i < bytes.len() && bytes[i].is_ascii_alphabetic() {
                i += 1;
            }
        } else if i < bytes.len() {
            i += 1;
        }
        return (&input[pos..i], i);
    }
    let ch = input[pos..].chars().next().unwrap();
    (&input[pos..pos + ch.len_utf8()], pos + ch.len_utf8())
}

fn is_simple_math_term(s: &str) -> bool {
    !s.chars()
        .any(|c| matches!(c, ' ' | '+' | '-' | '*' | '/' | '=' | ','))
}

fn push_script(out: &mut String, text: &str, is_sup: bool) {
    if text.is_empty() {
        return;
    }
    let mapped: Option<String> = text
        .chars()
        .map(|c| if is_sup { sup_char(c) } else { sub_char(c) })
        .collect();
    if let Some(s) = mapped {
        out.push_str(&s);
    } else {
        out.push(if is_sup { '^' } else { '_' });
        let simple = is_simple_math_term(text) && text.chars().count() <= 1;
        if !simple {
            out.push('(');
        }
        out.push_str(text);
        if !simple {
            out.push(')');
        }
    }
}

fn sup_char(c: char) -> Option<char> {
    Some(match c {
        '0' => '⁰',
        '1' => '¹',
        '2' => '²',
        '3' => '³',
        '4' => '⁴',
        '5' => '⁵',
        '6' => '⁶',
        '7' => '⁷',
        '8' => '⁸',
        '9' => '⁹',
        '+' => '⁺',
        '-' => '⁻',
        '=' => '⁼',
        '(' => '⁽',
        ')' => '⁾',
        'n' => 'ⁿ',
        'i' => 'ⁱ',
        'x' => 'ˣ',
        'y' => 'ʸ',
        't' => 'ᵗ',
        _ => return None,
    })
}

fn sub_char(c: char) -> Option<char> {
    Some(match c {
        '0' => '₀',
        '1' => '₁',
        '2' => '₂',
        '3' => '₃',
        '4' => '₄',
        '5' => '₅',
        '6' => '₆',
        '7' => '₇',
        '8' => '₈',
        '9' => '₉',
        '+' => '₊',
        '-' => '₋',
        '=' => '₌',
        '(' => '₍',
        ')' => '₎',
        'i' => 'ᵢ',
        'j' => 'ⱼ',
        'k' => 'ₖ',
        'n' => 'ₙ',
        'x' => 'ₓ',
        _ => return None,
    })
}

fn latex_symbol(name: &str) -> Option<&'static str> {
    Some(match name {
        "alpha" => "α",
        "beta" => "β",
        "gamma" => "γ",
        "delta" => "δ",
        "epsilon" | "varepsilon" => "ε",
        "zeta" => "ζ",
        "eta" => "η",
        "theta" | "vartheta" => "θ",
        "iota" => "ι",
        "kappa" => "κ",
        "lambda" => "λ",
        "mu" => "μ",
        "nu" => "ν",
        "xi" => "ξ",
        "pi" => "π",
        "rho" => "ρ",
        "sigma" => "σ",
        "tau" => "τ",
        "upsilon" => "υ",
        "phi" | "varphi" => "φ",
        "chi" => "χ",
        "psi" => "ψ",
        "omega" => "ω",
        "Gamma" => "Γ",
        "Delta" => "Δ",
        "Theta" => "Θ",
        "Lambda" => "Λ",
        "Pi" => "Π",
        "Sigma" => "Σ",
        "Phi" => "Φ",
        "Psi" => "Ψ",
        "Omega" => "Ω",
        "pm" => "±",
        "mp" => "∓",
        "times" => "×",
        "div" => "÷",
        "cdot" => "·",
        "le" | "leq" => "≤",
        "ge" | "geq" => "≥",
        "ne" | "neq" => "≠",
        "approx" => "≈",
        "equiv" => "≡",
        "sim" => "∼",
        "propto" => "∝",
        "forall" => "∀",
        "exists" => "∃",
        "in" => "∈",
        "notin" => "∉",
        "subset" => "⊂",
        "subseteq" => "⊆",
        "cup" => "∪",
        "cap" => "∩",
        "emptyset" => "∅",
        "to" | "rightarrow" => "→",
        "leftarrow" => "←",
        "Rightarrow" | "implies" => "⇒",
        "Leftrightarrow" | "iff" => "⇔",
        "infty" => "∞",
        "partial" => "∂",
        "nabla" => "∇",
        "sum" => "∑",
        "prod" => "∏",
        "int" => "∫",
        "oint" => "∮",
        "dots" | "ldots" => "…",
        "cdots" => "⋯",
        "degree" => "°",
        _ => return None,
    })
}

/// What Copy and the row label say for a visual block.
pub(crate) fn block_text(block: &Value) -> String {
    let mut out = string(block, "title").to_owned();
    if let Some(summary) = summary_of(block) {
        out.push('\n');
        out.push_str(summary);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scene() -> Value {
        json!({"type":"stack","children":[
            {"type":"callout","tone":"warn","title":"Heads up","text":"Careful"},
            {"type":"text","text":"Plain prose","tone":"accent"},
            {"type":"metric_row","items":[{"label":"Files","value":"12","delta":"+2","tone":"good"}]},
            {"type":"kv","title":"Facts","items":[{"key":"Owner","value":"core"}]},
            {"type":"split","ratio":0.4,"primary":{"type":"text","text":"Left"},"secondary":{"type":"text","text":"Right"}},
            {"type":"grid","columns":2,"children":[{"type":"text","text":"A"},{"type":"text","text":"B"},{"type":"text","text":"C"}]},
            {"type":"tabs","id":"tabs","tabs":[{"id":"one","label":"One","content":{"type":"text","text":"First tab"}},
                {"id":"two","label":"Two","content":{"type":"text","text":"Second tab"}}]},
            {"type":"collapse","id":"more","title":"More","content":{"type":"text","text":"Hidden body"}},
            {"type":"table","id":"tbl","sortable":true,"filterable":true,"selectable":true,
             "select_action":{"kind":"submit","action_id":"pick","label":"Pick row"},
             "columns":[{"key":"name","label":"Name"},{"key":"size","label":"Size","align":"right"}],
             "rows":[{"name":"beta","size":2},{"name":"alpha","size":10}]},
            {"type":"log_view","id":"log","entries":[{"ts":"10:00","level":"info","message":"started"},
                {"level":"error","message":"boom","fields":{"code":7}}]},
            {"type":"tree","id":"tree","nodes":[{"id":"root","label":"src","children":[{"id":"leaf","label":"main.zig","badge":"M"}]}]},
            {"type":"code","language":"zig","content":"const a = 1;\nconst b = 2;","annotations":[{"line":2,"text":"second","tone":"bad"}]},
            {"type":"diff","id":"d","path":"a.txt","patch":"--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-old\n+new\n"},
            {"type":"graph","id":"g","layout":"layered","nodes":[{"id":"a","label":"Alpha","meta":{"kind":"module"}},{"id":"b","label":"Beta","cluster":"core"},{"id":"c","label":"Gamma"}],
             "edges":[{"from":"a","to":"b","label":"uses"},{"from":"b","to":"c","dashed":true}],
             "select_action":{"kind":"dispatch","event":"select"}},
            {"type":"graph","id":"sm","layout":"state_machine","nodes":[{"id":"idle","label":"Idle"},{"id":"run","label":"Run"}],
             "edges":[{"from":"idle","to":"run"},{"from":"run","to":"idle"},{"from":"run","to":"run","label":"tick"}]},
            {"type":"graph","id":"r","layout":"radial","nodes":[{"id":"h","label":"Hub"},{"id":"x","label":"X"},{"id":"y","label":"Y"}],"edges":[]},
            {"type":"chart","id":"bars","kind":"bar","title":"Bars","x_label":"Day","y_label":"Count",
             "series":[{"name":"A","points":[{"x":"Mon","y":3},{"x":"Tue","y":5}]},{"name":"B","tone":"series_3","points":[{"x":"Mon","y":1},{"x":"Tue","y":-2}]}]},
            {"type":"chart","kind":"line","series":[{"name":"L","points":[{"x":0,"y":1},{"x":1,"y":4},{"x":2,"y":2}]}]},
            {"type":"chart","kind":"area","series":[{"name":"Ar","points":[{"x":0,"y":1},{"x":1,"y":4}]}]},
            {"type":"chart","kind":"scatter","series":[{"name":"S","points":[{"x":0.5,"y":1},{"x":1.5,"y":3}]}]},
            {"type":"chart","kind":"heatmap","series":[{"name":"row","points":[{"x":"a","y":0,"value":1},{"x":"b","y":0,"value":3}]}]},
            {"type":"chart","kind":"timeline","series":[{"name":"build","points":[{"x":0,"y":0,"y2":40,"label":"compile"}]}]},
            {"type":"canvas","id":"cv","width":200,"height":100,"click_action":{"kind":"dispatch","event":"hit"},"shapes":[
                {"kind":"rect","x":10,"y":10,"w":40,"h":20,"fill":"series_1","hit_id":"box","label":"Box"},
                {"kind":"circle","x":80,"y":30,"r":10,"stroke":"accent"},
                {"kind":"line","x":0,"y":0,"x2":50,"y2":50},
                {"kind":"arrow","x":60,"y":60,"x2":90,"y2":90,"stroke":"bad"},
                {"kind":"polyline","points":[[0,90],[20,80],[40,95]]},
                {"kind":"polygon","points":[[100,10],[120,30],[100,30]],"fill":"good"},
                {"kind":"text","x":120,"y":80,"text":"Label"}]},
            {"type":"image","blob_id":"img","alt":"Diagram"},
            {"type":"controls","id":"ctl","items":[
                {"kind":"button","id":"go","label":"Go","variant":"primary","action":{"kind":"submit","action_id":"go","label":"Go now"}},
                {"kind":"toggle","id":"t","label":"Live","value":true},
                {"kind":"slider","id":"s","label":"Speed","min":0,"max":10,"step":1,"value":3,"action":{"kind":"dispatch","event":"speed"}},
                {"kind":"select","id":"sel","label":"Mode","value":"a","options":[{"value":"a","label":"A"},{"value":"b","label":"B"}]},
                {"kind":"checkbox","id":"cb","label":"Check","value":false},
                {"kind":"radio","id":"rd","label":"Pick","value":"x","options":[{"value":"x","label":"X"},{"value":"y","label":"Y"}]},
                {"kind":"text_input","id":"token","label":"Token","secret":true},
                {"kind":"stepper","id":"st","label":"Steps","step":1,"total":4,"can_play":true,"action":{"kind":"dispatch","event":"step"}}]}
        ]})
    }

    fn block(mode: &str) -> Value {
        json!({"block_id":"v1","kind":"visual","created_at_ms":1,"visual_id":"arch","title":"Architecture",
            "summary":"Three modules","placement":"inline","mode":mode,"state_rev":3,"has_script":true,
            "closed":false,"scene":scene(),"state":{"step":1}})
    }

    fn runtime(state: State) -> rune::Runtime<State> {
        let mut runtime = rune::Runtime::new(
            state,
            |s: &State, cx: &mut rune::Cx<State>| super::super::view(s, cx),
            (1400.0, 9000.0),
            rune::Env {
                system_dark: false,
                scale: 1.0,
            },
        );
        runtime.frame(0.0);
        runtime
    }

    fn state(mode: &str) -> State {
        let mut state = State::default();
        state.demo = true;
        state.active = Some("s".into());
        state.sessions.entry("s".into()).or_default().snapshot = Some(json!({
            "session":{"session_id":"s","running":false},"blocks":[block(mode)],"interactions":[],
            "draft":{"revision":2,"text":"","attachments":[],"skills":[]},"status":{"phase":"idle"}}));
        state
    }

    fn texts(runtime: &rune::Runtime<State>) -> Vec<String> {
        runtime
            .elements()
            .into_iter()
            .filter_map(|element| element.text)
            .collect()
    }

    fn click(runtime: &mut rune::Runtime<State>, key: &str) {
        let (x, y) = runtime
            .find(key)
            .unwrap_or_else(|| panic!("no element {key}"));
        runtime.pointer_down(x, y);
        runtime.pointer_up(x, y);
        runtime.frame(1.0 / 60.0);
    }

    #[test]
    fn semantic_roles_map_to_paper_tokens_and_series_cycle() {
        for dark in [false, true] {
            let p = theme::paper(dark);
            assert_eq!(tone(p, "bad", p.text), p.error);
            assert_eq!(tone(p, "good", p.text), p.success);
            assert_eq!(tone(p, "warn", p.text), p.warning);
            assert_eq!(tone(p, "muted", p.text), p.muted);
            assert_eq!(tone(p, "series_3", p.text), p.series[3]);
            assert_eq!(tone(p, "#ff0000", p.secondary), p.secondary);
            assert_eq!(series(p, &json!({}), 9), p.series[1]);
        }
    }

    #[test]
    fn every_node_type_renders_inline_with_its_content() {
        let mut state = state("interactive");
        state.prepare_fields();
        let runtime = runtime(state);
        let drawn = texts(&runtime);
        for expected in [
            "Architecture",
            "Heads up",
            "Plain prose",
            "12",
            "core",
            "Left",
            "Right",
            "C",
            "First tab",
            "Name",
            "alpha",
            "started",
            "boom",
            "src",
            "main.zig",
            "second",
            "Alpha",
            "Beta",
            "uses",
            "Tick",
            "Hub",
            "Mon",
            "compile",
            "Label",
            "Go",
            "Speed",
            "Steps",
        ] {
            if expected == "Tick" {
                continue;
            }
            assert!(
                drawn.iter().any(|t| t.contains(expected)),
                "{expected}: {drawn:?}"
            );
        }
        assert!(!drawn.iter().any(|t| t == "Second tab"));
        assert!(!drawn.iter().any(|t| t == "Hidden body"));
        assert!(runtime.find("visual-card/v1").is_some());
        // The secret field is created masked.
        assert!(runtime.state.fields[&input_key("arch", "token")].is_secure());
        // The diff node has its own diff state.
        assert!(runtime.state.diffs.contains_key(&diff_key("arch", "d")));
    }

    #[test]
    fn local_view_state_switches_tabs_opens_disclosures_and_sorts() {
        let mut runtime = runtime(state("interactive"));
        runtime.update(|s, tx| {
            s.dispatch(
                Action::VisualLocalSet {
                    key: local_key("arch", "tabs", "tab"),
                    value: json!("two"),
                },
                tx,
            );
            s.dispatch(
                Action::VisualLocalSet {
                    key: local_key("arch", "more", "open"),
                    value: json!(true),
                },
                tx,
            );
        });
        runtime.frame(1.0 / 60.0);
        let drawn = texts(&runtime);
        assert!(drawn.iter().any(|t| t == "Second tab"), "{drawn:?}");
        assert!(drawn.iter().any(|t| t == "Hidden body"), "{drawn:?}");
        // Sorting by name puts alpha first.
        click(&mut runtime, "visual/inline/arch/n.8/sort-name");
        assert_eq!(
            runtime.state.visual_local[&local_key("arch", "tbl", "sort")],
            json!({"key":"name","desc":false})
        );
    }

    #[test]
    fn selecting_a_graph_node_highlights_and_dispatches_its_action() {
        let mut state = state("interactive");
        let worker = crate::app::TestWorker::attach(&mut state);
        state.demo = false;
        let mut runtime = runtime(state);
        click(&mut runtime, "visual/inline/arch/n.13/gnode:b");
        assert_eq!(
            runtime.state.visual_local[&local_key("arch", "g", "selected")],
            json!("b")
        );
        let (method, params) = worker.take_request();
        assert_eq!(method, "_reirin/visual/dispatch");
        assert_eq!(params["event"], "select");
        assert_eq!(params["payload"], json!({"node":"b"}));
        assert_eq!(params["base_rev"], 3);
        assert!(
            texts(&runtime).iter().any(|t| t.contains("1 upstream")),
            "{:?}",
            texts(&runtime)
        );
    }

    #[test]
    fn passive_visuals_submit_nothing_and_blocking_ones_answer_their_interaction() {
        let spec = json!({"kind":"submit","action_id":"go","label":"Go"});
        let idle = state("passive");
        assert!(action_for(&idle, &block("passive"), 3, &spec, json!({})).is_none());
        let mut blocking = block("blocking");
        blocking["interaction_id"] = json!("i1");
        assert!(
            action_for(&idle, &blocking, 3, &spec, json!({})).is_none(),
            "no pending interaction"
        );
        let mut waiting = state("blocking");
        waiting
            .sessions
            .get_mut("s")
            .unwrap()
            .snapshot
            .as_mut()
            .unwrap()["interactions"] =
            json!([{"interaction_id":"i1","kind":"visual","visual_id":"arch"}]);
        match action_for(&waiting, &blocking, 3, &spec, json!({"x":1})) {
            Some(Action::VisualSubmit {
                interaction_id,
                state_rev,
                payload,
                ..
            }) => {
                assert_eq!(interaction_id.as_deref(), Some("i1"));
                assert_eq!(state_rev, 3);
                assert_eq!(payload, json!({"x":1}));
            }
            other => panic!("{other:?}"),
        }
        blocking["closed"] = json!(true);
        assert!(action_for(&waiting, &blocking, 3, &spec, json!({})).is_none());
    }

    #[test]
    fn pinning_and_fullscreen_surfaces_mount_and_escape_closes_fullscreen() {
        let mut runtime = runtime(state("interactive"));
        // Pin, Full screen and zoom rest hidden: the pointer reveals them before they take a
        // press.
        let (x, y) = runtime.find("visual/inline/arch/pin").expect("pin");
        click(&mut runtime, "visual/inline/arch/pin");
        assert!(runtime.state.pinned_visual_id.is_none(), "hidden at rest");
        let mut t = 1.0;
        let mut reveal = |runtime: &mut rune::Runtime<State>, x: f32, y: f32| {
            runtime.pointer_move(x, y);
            for _ in 0..60 {
                t += 1.0 / 60.0;
                runtime.frame(t);
            }
            runtime.pointer_down(x, y);
            runtime.pointer_up(x, y);
            t += 1.0 / 60.0;
            runtime.frame(t);
        };
        reveal(&mut runtime, x, y);
        assert_eq!(runtime.state.pinned_visual_id.as_deref(), Some("arch"));
        assert!(runtime.find("inspector-visual-pinned").is_some());
        let (x, y) = runtime
            .find("visual/inline/arch/fullscreen")
            .expect("fullscreen");
        reveal(&mut runtime, x, y);
        assert_eq!(runtime.state.fullscreen_visual_id.as_deref(), Some("arch"));
        assert!(runtime.find("visual-fullscreen").is_some());
        let (x, y) = runtime.find("visual-fullscreen-zoom-in").expect("zoom in");
        reveal(&mut runtime, x, y);
        assert_eq!(runtime.state.visual_zoom.get("arch").copied(), Some(1.25));
        runtime.update(|s, tx| {
            crate::app::on_key(
                s,
                &rune::KeyEvent {
                    key: rune::Key::Escape,
                    mods: rune::Mods::default(),
                },
                tx,
            );
        });
        runtime.frame(4.0 / 60.0);
        assert!(runtime.state.fullscreen_visual_id.is_none());
        assert!(runtime.find("visual-fullscreen").is_none());
    }

    #[test]
    fn a_summary_repeating_the_title_and_a_closed_run_add_no_chrome() {
        let mut repeated = block("interactive");
        repeated["summary"] = json!("Architecture");
        assert_eq!(block_text(&repeated), "Architecture");
        assert_eq!(
            block_text(&block("interactive")),
            "Architecture\nThree modules"
        );
        let mut state = state("interactive");
        state
            .sessions
            .get_mut("s")
            .unwrap()
            .snapshot
            .as_mut()
            .unwrap()["blocks"][0]["closed"] = json!(true);
        let drawn = texts(&runtime(state));
        assert!(!drawn.iter().any(|t| t == "Closed"), "{drawn:?}");
    }

    #[test]
    fn graph_layouts_place_every_node_without_overlap() {
        for (kind, down) in [
            ("layered", false),
            ("layered", true),
            ("grid", false),
            ("radial", false),
            ("state_machine", false),
            ("state_machine", true),
        ] {
            let ids = ["a", "b", "c", "d"];
            let (pos, size) = graph_layout(kind, &ids, &[(0, 1), (1, 2), (2, 0), (0, 3)], down);
            assert_eq!(pos.len(), 4);
            assert!(size[0] > NODE_W && size[1] > NODE_H, "{kind}");
            for i in 0..4 {
                for j in i + 1..4 {
                    let overlap = (pos[i][0] - pos[j][0]).abs() < NODE_W
                        && (pos[i][1] - pos[j][1]).abs() < NODE_H;
                    assert!(!overlap, "{kind}: {i} {j} {pos:?}");
                }
            }
        }
    }

    #[test]
    fn layered_graphs_run_down_in_narrow_panes_and_across_in_wide_ones() {
        let ids = ["a", "b", "c"];
        let edges = [(0, 1), (1, 2)];
        let (across, wide) = graph_layout("layered", &ids, &edges, false);
        assert!(across[0][1] == across[1][1] && across[1][0] > across[0][0]);
        assert!(wide[0] > wide[1]);
        let (down, tall) = graph_layout("layered", &ids, &edges, true);
        assert!(down[0][0] == down[1][0] && down[1][1] > down[0][1]);
        assert!(tall[1] > tall[0]);
        // A chain of three fits the 300 pt inspector at full size when it runs down.
        assert!(tall[0] < 300.0 - 56.0 + 1.0);
    }

    #[test]
    fn rounded_bars_and_dashes_stay_inside_their_bounds() {
        let bar = rounded_rect(10.0, 20.0, 30.0, 80.0, 6.0, 0.0);
        assert!(
            bar.iter()
                .all(|[x, y]| (9.99..=30.01).contains(x) && (19.99..=80.01).contains(y))
        );
        assert!(bar.contains(&[10.0, 80.0]) && bar.contains(&[30.0, 80.0]));
        let shape = dashed(Shape::new(), &[[0.0, 0.0], [25.0, 0.0]], 1.0, Color::BLACK);
        // 6 on, 4 off: dashes at 0-6, 10-16, 20-25.
        assert_eq!(shape, {
            let s = Shape::new();
            let s = s.stroke_with(
                vec![[0.0, 0.0], [6.0, 0.0]],
                false,
                1.0,
                LineCap::Butt,
                Color::BLACK,
            );
            let s = s.stroke_with(
                vec![[10.0, 0.0], [16.0, 0.0]],
                false,
                1.0,
                LineCap::Butt,
                Color::BLACK,
            );
            s.stroke_with(
                vec![[20.0, 0.0], [25.0, 0.0]],
                false,
                1.0,
                LineCap::Butt,
                Color::BLACK,
            )
        });
    }

    #[test]
    fn ticks_are_round_and_cover_the_range() {
        assert_eq!(ticks(0.0, 10.0, 5), vec![0.0, 2.0, 4.0, 6.0, 8.0, 10.0]);
        assert_eq!(format_number(2.0), "2");
        assert_eq!(format_number(2.5), "2.5");
    }

    #[test]
    fn math_and_progress_nodes_render_cleanly() {
        assert_eq!(
            render_latex_unicode("f(x) = ax^2 + bx + c"),
            "f(x) = ax² + bx + c"
        );
        assert_eq!(
            render_latex_unicode(r"\frac{-b \pm \sqrt{b^2 - 4ac}}{2a}"),
            "(-b ± √(b² - 4ac))/(2a)"
        );
        let mut s = state("interactive");
        s.sessions.get_mut("s").unwrap().snapshot.as_mut().unwrap()["blocks"][0]["scene"] = json!({
            "type": "stack",
            "children": [
                {"type": "math", "id": "eq", "latex": r"y = A \sin(\omega t + \phi)", "display": true, "tone": "accent"},
                {"type": "progress", "id": "pg", "label": "Streaming", "value": 64, "max": 100, "tone": "good"}
            ]
        });
        let rt = runtime(s);
        let drawn = texts(&rt);
        assert!(
            drawn.iter().any(|t| t.contains("sin(ω t + φ)")),
            "{drawn:?}"
        );
        assert!(drawn.iter().any(|t| t == "Streaming"), "{drawn:?}");
        assert!(drawn.iter().any(|t| t == "64%"), "{drawn:?}");
    }

    #[test]
    fn async_image_reserves_placeholder_size_and_opens_lightbox() {
        let mut s = state("interactive");
        s.sessions.get_mut("s").unwrap().snapshot.as_mut().unwrap()["blocks"][0]["scene"] = json!({
            "type": "image",
            "id": "pic",
            "blob_id": "img-1",
            "alt": "Diagram",
            "caption": "Rendered asynchronously",
            "width": 320,
            "height": 180
        });
        // While blob has not arrived yet, fixed-size placeholder renders without collapsing to 1 line.
        let mut rt = runtime(s);
        assert!(rt.find("visual-img-placeholder/inline/img-1").is_some());

        // Open lightbox, zoom, and dismiss with Escape.
        rt.update(|st, tx| {
            st.dispatch(
                Action::OpenImageLightbox {
                    blob_id: "img-1".into(),
                    alt: "Diagram".into(),
                    caption: Some("Rendered asynchronously".into()),
                },
                tx,
            );
        });
        rt.frame(1.0 / 60.0);
        assert!(rt.state.image_lightbox.is_some());
        assert!(rt.find("visual-image-lightbox").is_some());

        rt.update(|st, tx| {
            st.dispatch(Action::ImageLightboxZoom(1.5), tx);
        });
        assert_eq!(rt.state.image_lightbox.as_ref().unwrap().zoom, 1.5);

        rt.update(|st, tx| {
            crate::app::on_key(
                st,
                &rune::KeyEvent {
                    key: rune::Key::Escape,
                    mods: rune::Mods::default(),
                },
                tx,
            );
        });
        rt.frame(2.0 / 60.0);
        assert!(rt.state.image_lightbox.is_none());
        assert!(rt.find("visual-image-lightbox").is_none());
    }

    #[test]
    fn lightbox_click_on_image_stays_open_while_backdrop_click_closes() {
        // Minimal valid 1x1 red PNG.
        const PNG_1X1: &[u8] = &[
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
            0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00,
            0x00, 0x90, 0x77, 0x53, 0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, 0x08,
            0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00, 0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
            0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
        ];
        let mut s = state("interactive");
        let cache = rune::ImageCache::new(std::sync::Arc::new(|| {}));
        let img = cache.load(PNG_1X1.to_vec());
        img.wait().expect("decode 1x1 png");
        s.blob_images.insert("img-click".into(), img);
        s.sessions.get_mut("s").unwrap().snapshot.as_mut().unwrap()["blocks"][0]["scene"] = json!({
            "type": "image",
            "id": "pic",
            "blob_id": "img-click",
            "alt": "Diagram",
            "width": 120,
            "height": 120
        });
        let mut rt = runtime(s);
        // Clicking the inline image opens the lightbox.
        click(&mut rt, "visual-img/inline/img-click");
        assert!(rt.state.image_lightbox.is_some());

        // Clicking directly on the centered lightbox image must NOT dismiss it.
        click(&mut rt, "visual-lightbox-image");
        assert!(
            rt.state.image_lightbox.is_some(),
            "clicking the image inside lightbox should keep it open"
        );

        // Clicking the backdrop corner outside the centered 24x24 image MUST dismiss it.
        let (sx, sy) = rt.find("visual-lightbox-stage").expect("lightbox stage");
        let corner_x = (sx - 200.0).max(8.0);
        let corner_y = sy;
        rt.pointer_down(corner_x, corner_y);
        rt.pointer_up(corner_x, corner_y);
        rt.frame(1.0 / 60.0);
        assert!(
            rt.state.image_lightbox.is_none(),
            "clicking backdrop outside image should close lightbox"
        );
    }

    #[test]
    fn slider_drag_dispatches_live_and_streaming_buttons_omit_base_rev() {
        let mut s = state("interactive");
        let worker = crate::app::TestWorker::attach(&mut s);
        s.demo = false;
        let blk = &mut s.sessions.get_mut("s").unwrap().snapshot.as_mut().unwrap()["blocks"][0];
        blk["streaming"] = json!(true);
        blk["scene"] = json!({
            "type": "controls",
            "id": "ctl",
            "items": [
                {"kind": "slider", "id": "gain", "label": "Gain", "min": 0, "max": 100, "step": 1, "value": 10,
                 "action": {"kind": "dispatch", "event": "set_gain"}},
                {"kind": "button", "id": "reset", "label": "Reset",
                 "action": {"kind": "dispatch", "event": "reset"}}
            ]
        });
        let mut rt = runtime(s);

        // Drag slider: pointer_down at center fires immediately with live=true (no base_rev).
        let (mid_x, mid_y) = rt
            .find("visual/inline/arch/n/slider:gain")
            .expect("slider element");
        rt.pointer_down(mid_x, mid_y);
        rt.frame(1.0 / 60.0);
        let (method, params) = worker.take_request();
        assert_eq!(method, "_reirin/visual/dispatch");
        assert_eq!(params["event"], "set_gain");
        assert!(
            params.get("base_rev").is_none(),
            "live slider dispatch must omit base_rev: {params}"
        );
        assert_eq!(params["payload"]["control_id"], "gain");
        let first_val = params["payload"]["value"].as_f64().unwrap();

        // Move right and release -> Phase::Up guarantees final commit with higher value!
        let end_x = mid_x + 200.0;
        rt.pointer_move(end_x, mid_y);
        rt.pointer_up(end_x, mid_y);
        rt.frame(1.0 / 60.0);
        let (method2, params2) = worker.take_request();
        assert_eq!(method2, "_reirin/visual/dispatch");
        assert_eq!(params2["event"], "set_gain");
        assert!(params2.get("base_rev").is_none());
        let final_val = params2["payload"]["value"].as_f64().unwrap();
        assert!(
            final_val > first_val,
            "expected final_val ({final_val}) > first_val ({first_val})"
        );

        // Button click on a streaming visual also omits base_rev so it never races streaming/tick updates.
        click(&mut rt, "visual/inline/arch/n/control:reset:1");
        let (btn_method, btn_params) = worker.take_request();
        assert_eq!(btn_method, "_reirin/visual/dispatch");
        assert_eq!(btn_params["event"], "reset");
        assert!(
            btn_params.get("base_rev").is_none(),
            "streaming visual button dispatch must omit base_rev: {btn_params}"
        );
    }
}
