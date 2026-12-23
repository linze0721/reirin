use std::collections::{HashMap, HashSet};

use rune::{Color, El, ScrollSpec, Shape, canvas, col, el, row, text};
use rune_kit::{Kit, Markdown, Menu, MenuItem, Placement};
use serde_json::{Value, json};

use super::paper::{self, Button, IconButton, PillTone, Segmented, Size, Variant};
use crate::app::{Action, State};
use crate::{highlight, i18n, theme};

const TABS: [(&str, &str); 7] = [
    ("progress", "inspector.progress"),
    ("activity", "inspector.activity"),
    ("children", "inspector.children"),
    ("background", "inspector.background"),
    ("usage", "usage.title"),
    ("diff", "inspector.diff"),
    ("visual", "inspector.visual"),
];
const MORE: &str = "inspector:more";

fn label(value: &str, k: &Kit) -> El {
    text(value)
        .font(k.ty.ui)
        .color(k.c.text_base)
        .wrap()
        .w_full()
}

fn muted(value: &str, k: &Kit) -> El {
    text(value)
        .font(k.ty.ui)
        .color(k.c.text_muted)
        .wrap()
        .w_full()
}

fn section_label(value: &str, k: &Kit) -> El {
    paper::section_label(k, value)
}

fn title(value: &str, k: &Kit) -> El {
    label(value, k).font(k.ty.ui_medium)
}

fn rule(k: &Kit) -> El {
    paper::hairline_h(k)
}

fn section(name: &str, k: &Kit) -> El {
    col().w_full().gap(8.0).child(section_label(name, k))
}

fn document(body: El, key: &str, stick_bottom: bool) -> El {
    col()
        .key(key)
        .w_full()
        .h_full()
        .min_h(0.0)
        .scroll(ScrollSpec { stick_bottom })
        .child(
            col().w_full().px(theme::layout::GUTTER).py(24.0).child(
                body.w_full()
                    .max_w(theme::layout::READING_WIDTH)
                    .self_center(),
            ),
        )
}

fn page_title(value: &str, k: &Kit) -> El {
    paper::page_header(k, value, None, None)
}

fn field<'a>(s: &'a State, key: &str) -> &'a str {
    s.fields.get(key).map_or("", |edit| edit.text.as_str())
}

fn selected<'a>(s: &'a State, key: &str) -> &'a str {
    s.selected
        .get(key)
        .and_then(|ids| ids.first())
        .map_or("", String::as_str)
}

fn duration(s: &State, millis: u64) -> String {
    if millis < 60_000 {
        i18n::trf(
            &s.locale,
            "time.seconds",
            &[("n", (millis / 1000).to_string().as_str())],
        )
    } else {
        i18n::trf(
            &s.locale,
            "time.minutes",
            &[
                ("m", (millis / 60_000).to_string().as_str()),
                ("s", ((millis / 1000) % 60).to_string().as_str()),
            ],
        )
    }
}

fn amount(s: &State, value: &Value) -> String {
    value
        .as_u64()
        .map_or_else(|| s.tr("usage.unknown").to_owned(), |n| n.to_string())
}

fn money(s: &State, value: &Value, estimated: bool) -> String {
    value.as_f64().filter(|n| n.is_finite()).map_or_else(
        || s.tr("usage.unknown").to_owned(),
        |n| {
            let precision = if n >= 1.0 { 2 } else { 4 };
            if estimated {
                format!("~${n:.precision$} ({})", s.tr("usage.estimated"))
            } else {
                format!("${n:.precision$}")
            }
        },
    )
}

/// Child phases (`child_state.zig`: idle, queued, running, awaiting_approval, interrupted,
/// finished), background root states and progress node states.
fn state_style<'a>(s: &'a State, state: &str, k: &Kit) -> (&'static str, &'a str, Color) {
    match state {
        "done" | "completed" | "finished" | "idle" => {
            ("✓", s.tr("inspector.state_done"), k.c.success.fg)
        }
        "active" | "running" | "in_progress" | "thinking" | "answering" | "planning"
        | "running_tool" => ("●", s.tr("inspector.state_active"), k.c.text_accent),
        "failed" | "error" => ("×", s.tr("inspector.state_failed"), k.c.danger.fg),
        "blocked" | "held" => ("!", s.tr("inspector.state_blocked"), k.c.warning.fg),
        "waiting" | "awaiting_approval" => ("!", s.tr("inspector.state_waiting"), k.c.warning.fg),
        "cancelled" | "interrupted" => ("■", s.tr("inspector.state_cancelled"), k.c.text_muted),
        "pending" | "queued" => ("○", s.tr("inspector.state_pending"), k.c.text_muted),
        _ => ("?", s.tr("usage.unknown"), k.c.text_muted),
    }
}

/// States the glyph or dot alone does not carry: the ones that need the reader. Done, pending
/// and in-progress read from the mark's colour and the row's accessible description.
fn notable(state: &str) -> bool {
    matches!(
        state,
        "failed"
            | "error"
            | "blocked"
            | "held"
            | "waiting"
            | "awaiting_approval"
            | "cancelled"
            | "interrupted"
    )
}

fn status(s: &State, value: &str, k: &Kit) -> El {
    let (glyph, name, color) = state_style(s, value, k);
    row()
        .center_y()
        .gap(5.0)
        .role("status")
        .label(name)
        .child(text(glyph).font(k.ty.text_small).color(color).a11y_hidden())
        .child(muted(name, k).font(k.ty.text_small))
}

pub fn render(s: &State, k: &Kit) -> El {
    let tab = field(s, "ui:inspector_tab");
    let active = TABS.iter().position(|(id, _)| *id == tab).unwrap_or(0);
    let tab = TABS[active].0;
    // Tabs show whole labels: as many as fit the pane at their measured width, the current
    // one always among them, the rest in More.
    const TAB_PAD: f32 = 16.0;
    const TAB_GAP: f32 = 2.0;
    const MORE_WIDTH: f32 = 22.0;
    let font = rune::TextStyle {
        weight: 480.0,
        ..k.ty.text_xsmall
    };
    let tab_width =
        |name: &str| rune::text::measure(s.tr(name), &[], font, None).0 + TAB_PAD + TAB_GAP;
    let room = s.inspector.width() - 24.0;
    let all: f32 = TABS.iter().map(|(_, name)| tab_width(name)).sum();
    let mut shown = [false; TABS.len()];
    if all <= room {
        shown.fill(true);
    } else {
        let mut left = room - MORE_WIDTH - tab_width(TABS[active].1);
        shown[active] = true;
        for (i, (_, name)) in TABS.iter().enumerate() {
            let width = tab_width(name);
            if i != active && width <= left {
                shown[i] = true;
                left -= width;
            }
        }
    }
    let mut tabs = row()
        .w_full()
        .center_y()
        .gap(TAB_GAP)
        .role("tablist")
        .label(s.tr("inspector.title"));
    for (i, (id, name)) in TABS.iter().copied().enumerate().filter(|(i, _)| shown[*i]) {
        let selected = i == active;
        tabs = tabs.child(
            Button::new(s.tr(name))
                .variant(Variant::Quiet)
                .size(Size::Mini)
                .truncate()
                .selected(selected)
                .on_press_tx(move |s: &mut State, tx| select_tab(s, id, tx))
                .build(k)
                .key(format!("inspector-tab-{id}"))
                .role("tab"),
        );
    }
    let mut layer = Vec::new();
    let mut more = None;
    if shown.iter().any(|shown| !shown) {
        let mut menu = Menu::new("inspector-more")
            .open(s.expanded.contains(MORE))
            .placement(Placement::BottomEnd)
            .on_close(|s: &mut State| {
                s.expanded.remove(MORE);
            })
            .trigger(
                IconButton::new(&super::shell::MORE)
                    .size(Size::Mini)
                    .label(s.tr("inspector.more_tabs"))
                    .help(s.tr("inspector.more_tabs"))
                    .expanded(s.expanded.contains(MORE))
                    .dispatch(Action::ToggleBlock(MORE.into()))
                    .build(k)
                    .key("inspector-more-button"),
            );
        for (_, (id, name)) in TABS.iter().copied().enumerate().filter(|(i, _)| !shown[*i]) {
            menu = menu.item(
                MenuItem::new(s.tr(name))
                    .on_select_tx(move |s: &mut State, tx| select_tab(s, id, tx)),
            );
        }
        more = Some(super::motion::menu(k, menu, &mut layer));
    }
    let body = match tab {
        "activity" => activity(s, k),
        "children" => children(s, k),
        "background" => background(s, k),
        "usage" => usage_body(s, k, true),
        "diff" => changes(s, k),
        "visual" => super::visual::inspector_list(s, k),
        _ => progress_body(s, k),
    };
    col()
        .key("inspector")
        .role("complementary")
        .label(s.tr("inspector.title"))
        .w_full()
        .h_full()
        .gap(8.0)
        .padding(12.0)
        .fill(k.c.bg_base)
        .child(paper::section_label(k, s.tr("inspector.title")))
        .child(
            col()
                .w_full()
                .gap(8.0)
                .child(
                    row()
                        .w_full()
                        .center_y()
                        .child(tabs.grow(1.0).min_w(0.0))
                        .children(more),
                )
                .child(rule(k)),
        )
        // The pinned visual stays docked above the tabs' scrolling body.
        .children(super::visual::render_inspector_pinned(s, k))
        .child(
            col()
                .key("inspector-scroll")
                .w_full()
                .grow(1.0)
                .min_h(0.0)
                .scroll(ScrollSpec {
                    stick_bottom: false,
                })
                .child(body),
        )
        .children(layer)
}

fn tab_action(id: &str) -> Action {
    Action::SetField {
        key: "ui:inspector_tab".into(),
        text: id.into(),
    }
}

/// Switch tabs; opening Usage reads a fresh report rather than re-running a command.
fn select_tab(s: &mut State, id: &str, tx: &mut rune::Tx) {
    s.expanded.remove(MORE);
    s.dispatch(tab_action(id), tx);
    if id == "usage" {
        s.dispatch(usage_request(s), tx);
    }
}

/// The request scope, corresponding snapshot period, and localized picker label.
const USAGE_SCOPES: [(&str, &str, &str); 4] = [
    ("session", "session", "usage.scope_session"),
    ("hours_24", "24h", "usage.scope_day"),
    ("days_7", "7d", "usage.scope_week"),
    ("days_30", "30d", "usage.scope_month"),
];
const USAGE_SCOPE: &str = "usage:scope";

/// `_reirin/usage/get` params for the chosen window.
pub fn usage_params(s: &State) -> Value {
    let scope = USAGE_SCOPES
        .iter()
        .map(|(id, _, _)| *id)
        .find(|id| *id == field(s, USAGE_SCOPE))
        .unwrap_or("session");
    json!({"session_id": s.active, "scope": scope})
}

fn usage_request(s: &State) -> Action {
    Action::Request {
        method: "_reirin/usage/get".into(),
        params: usage_params(s),
    }
}

pub fn progress(s: &State, k: &Kit) -> El {
    document(
        col()
            .gap(20.0)
            .child(page_title(s.tr("inspector.progress"), k))
            .child(progress_body(s, k)),
        "progress-scroll",
        false,
    )
}

fn progress_body(s: &State, k: &Kit) -> El {
    let data = &s.snapshot()["progress"];
    let nodes = data["nodes"].as_array().map(Vec::as_slice).unwrap_or(&[]);
    let content = col().key("progress").w_full().gap(20.0);
    // The tab or the page title above already names this list.
    let mut tasks = col().w_full().gap(8.0);
    if nodes.is_empty() {
        tasks = tasks.child(muted(s.tr("inspector.empty_progress"), k));
    }
    // A parent index supports out-of-order nodes and multiple roots without recursive rendering.
    let index: HashMap<&str, usize> = nodes
        .iter()
        .enumerate()
        .filter_map(|(i, n)| n["id"].as_str().map(|id| (id, i)))
        .collect();
    let mut descendants: Vec<Vec<usize>> = vec![Vec::new(); nodes.len()];
    let mut roots = Vec::new();
    for (i, node) in nodes.iter().enumerate() {
        if let Some(parent) = node["parent"]
            .as_str()
            .and_then(|id| index.get(id))
            .copied()
            .filter(|p| *p != i)
        {
            descendants[parent].push(i);
        } else {
            roots.push(i);
        }
    }
    let mut visited = HashSet::new();
    let mut tree = col()
        .key("progress-tree")
        .w_full()
        .gap(0.0)
        .role("tree")
        .label(s.tr("inspector.progress"))
        .focus_group();
    // Also visit malformed cyclic/orphan components, preserving every protocol node.
    let mut first = true;
    for root in roots.into_iter().chain(0..nodes.len()) {
        if visited.contains(&root) {
            continue;
        }
        let mut stack = vec![(root, 0usize)];
        while let Some((i, depth)) = stack.pop() {
            if !visited.insert(i) {
                continue;
            }
            let node = &nodes[i];
            let id = node["id"].as_str().unwrap_or("");
            let fold = format!("progress-fold:{id}");
            let folded = s.expanded.contains(&fold);
            let has_children = !descendants[i].is_empty();
            let (glyph, state, color) = state_style(s, node["state"].as_str().unwrap_or(""), k);
            let title = node["title"].as_str().unwrap_or("");
            let inset = depth.min(5) as f32 * 10.0;
            let content = row().w_full().items_start().gap(6.0).pl(inset);
            let disclosure = if !has_children {
                ""
            } else if folded {
                "▸"
            } else {
                "▾"
            };
            let mut copy = col()
                .gap(3.0)
                .grow(1.0)
                .min_w(0.0)
                .child(label(title, k))
                .children(
                    notable(node["state"].as_str().unwrap_or(""))
                        .then(|| muted(state, k).font(k.ty.text_small)),
                );
            if let Some(detail) = node["detail"].as_str().filter(|text| !text.is_empty()) {
                copy = copy.child(muted(detail, k).font(k.ty.text_small));
            }
            if !first {
                tree = tree.child(rule(k));
            }
            first = false;
            let content = content
                .child(
                    text(disclosure)
                        .w(8.0)
                        .font(k.ty.text_small)
                        .color(k.c.text_muted)
                        .a11y_hidden(),
                )
                .child(
                    text(glyph)
                        .w(12.0)
                        .font(k.ty.text_small)
                        .color(color)
                        .a11y_hidden(),
                )
                .child(copy);
            let mut entry = if has_children {
                paper::list_row(k, false, content)
                    .expanded(!folded)
                    .on_press_tx(move |s: &mut State, tx: &mut rune::Tx| {
                        s.dispatch(Action::ToggleBlock(fold.clone()), tx)
                    })
            } else {
                content
                    .pl(inset + 8.0)
                    .pr(8.0)
                    .py(4.0)
                    .min_h(theme::layout::ROW_HEIGHT)
            };
            entry = entry
                .key(format!("progress-node-{id}"))
                .role("treeitem")
                .label(format!("{title}, {state}"))
                .focusable(true);
            tree = tree.child(entry);
            if folded {
                let mut hidden = descendants[i].clone();
                while let Some(j) = hidden.pop() {
                    if visited.insert(j) {
                        hidden.extend(descendants[j].iter().copied());
                    }
                }
            } else {
                stack.extend(descendants[i].iter().rev().map(|j| (*j, depth + 1)));
            }
        }
    }
    content
        .child(tasks.child(tree))
        .child(children(s, k))
        .children(services(s, k, false))
}

/// What is under way, one row each: its name and what it is doing. Time, tokens, steps and
/// cost are detail: the row's hover help, and a subagent's row opens its own transcript.
/// Waiting on helpers that have their own rows repeats them, so it is left out.
pub fn activity(s: &State, k: &Kit) -> El {
    let snapshot = s.snapshot();
    let items = snapshot["activity"]
        .as_array()
        .map_or(&[][..], Vec::as_slice);
    let helpers = items.iter().any(|item| item["kind"] == "subagent");
    let items = items
        .iter()
        .filter(|item| !(helpers && item["kind"] == "child_wait"));
    let name = s.tr("inspector.activity");
    let mut list = col().role("list").label(name);
    let mut any = false;
    for item in items {
        any = true;
        let id = item["id"].as_str().unwrap_or("");
        let mut metadata = vec![format!(
            "{} {}",
            s.tr("inspector.elapsed"),
            duration(s, item["elapsed_ms"].as_u64().unwrap_or(0))
        )];
        for (field, key) in [("tokens", "inspector.tokens"), ("steps", "inspector.steps")] {
            if let Some(value) = item[field].as_u64().filter(|value| *value > 0) {
                metadata.push(i18n::trf(&s.locale, key, &[("count", &value.to_string())]));
            }
        }
        if !item["cost"].is_null() {
            metadata.push(format!(
                "{} {}",
                s.tr("usage.cost"),
                money(s, &item["cost"], false)
            ));
        }
        // A helper says what it is doing in its own words; a tool names its target.
        let doing = item["last_sentence"]
            .as_str()
            .or(item["target"].as_str())
            .filter(|value| !value.trim().is_empty());
        let child = (item["kind"] == "subagent")
            .then(|| {
                snapshot["children"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .find(|child| child["child_id"] == id)
            })
            .flatten();
        let heading = child
            .and_then(|child| child["name"].as_str())
            .or(item["title"].as_str())
            .unwrap_or("");
        let content = col()
            .w_full()
            .gap(4.0)
            .child(
                row()
                    .center_y()
                    .gap(7.0)
                    .child(paper::status_dot(k, PillTone::Accent))
                    .child(title(heading, k).grow(1.0).min_w(0.0)),
            )
            .children(doing.map(|doing| muted(doing, k).font(k.ty.text_small).pl(13.0)));
        let entry = if let Some(session) = child.and_then(|child| child["session_id"].as_str()) {
            let session = session.to_owned();
            paper::list_row(k, false, content)
                .role("button")
                .label(heading)
                .focusable(true)
                .on_press_tx(move |s: &mut State, tx| {
                    s.dispatch(Action::OpenChild(session.clone()), tx)
                })
        } else {
            content.px(8.0).py(4.0).role("listitem")
        };
        list = list.child(
            entry
                .key(format!("activity-{id}"))
                .help(metadata.join(" · ")),
        );
    }
    if !any {
        list = list.child(muted(s.tr("inspector.empty_activity"), k));
    }
    col()
        .key("activity")
        .w_full()
        .gap(20.0)
        .child(section(name, k).child(list))
        .children(services(s, k, true))
}

fn cancellable(value: &str) -> bool {
    matches!(
        value,
        "active"
            | "running"
            | "waiting"
            | "awaiting_approval"
            | "pending"
            | "queued"
            | "in_progress"
            | "working"
            | "thinking"
            | "planning"
            | "blocked"
    )
}

fn stop_controls(s: &State, id: &str, child: bool, k: &Kit) -> (Option<El>, Option<El>) {
    let key = format!("cancel-{}:{id}", if child { "child" } else { "background" });
    let description = s.tr(if child {
        "detail.cancel_child"
    } else {
        "detail.cancel_background"
    });
    if !s.expanded.contains(&key) {
        return (
            Some(
                Button::new(s.tr("inspector.stop"))
                    .variant(Variant::Quiet)
                    .size(Size::Small)
                    .expanded(false)
                    .dispatch(Action::ToggleBlock(key.clone()))
                    .build(k)
                    .key(format!("{key}-request"))
                    .label(description),
            ),
            None,
        );
    }
    let (method, param) = if child {
        ("_reirin/child/cancel", "child_id")
    } else {
        ("_reirin/turn/cancel_background", "turn_id")
    };
    let id = id.to_owned();
    let confirm = Button::new(s.tr("inspector.stop"))
        .variant(Variant::Destructive)
        .size(Size::Small)
        .on_press_tx({
            let key = key.clone();
            move |s: &mut State, tx: &mut rune::Tx| {
                s.dispatch(Action::ToggleBlock(key.clone()), tx);
                s.dispatch(
                    Action::Request {
                        method: method.into(),
                        params: json!({"session_id":s.active, (param):id}),
                    },
                    tx,
                );
            }
        })
        .key(format!("{key}-confirm"));
    let dismiss = Button::new(s.tr("inspector.keep_running"))
        .variant(Variant::Quiet)
        .size(Size::Small)
        .dispatch(Action::ToggleBlock(key.clone()))
        .key(format!("{key}-dismiss"));
    (
        None,
        Some(
            paper::inline_confirm(
                k,
                PillTone::Danger,
                muted(s.tr("inspector.confirm_cancel"), k),
                confirm,
                dismiss,
            )
            .role("group")
            .label(s.tr("inspector.confirm_cancel")),
        ),
    )
}

fn cancel_controls(s: &State, id: &str, child: bool, k: &Kit) -> El {
    let (stop, confirm) = stop_controls(s, id, child, k);
    row().children(stop).children(confirm)
}

fn dot(color: Color) -> El {
    el().size(6.0, 6.0).radius(3.0).fill(color).a11y_hidden()
}

fn state_title(s: &State, name: &str, state: &str, k: &Kit) -> El {
    let (_, caption, color) = state_style(s, state, k);
    row()
        .w_full()
        .gap(7.0)
        .center_y()
        .child(dot(color))
        .child(title(name, k).grow(1.0).min_w(0.0))
        .description(caption)
}

fn list_entry(key: String, info: El, open: El, stop: Option<El>, confirm: Option<El>) -> El {
    col()
        .key(key)
        .role("listitem")
        .w_full()
        .py(9.0)
        .gap(6.0)
        .child(
            row()
                .w_full()
                .center_y()
                .gap(6.0)
                .child(info.grow(1.0).min_w(0.0))
                .child(row().gap(2.0).child(open).children(stop)),
        )
        .children(confirm)
}

pub fn children(s: &State, k: &Kit) -> El {
    let name = s.tr("inspector.children");
    let mut list = col().role("list").label(name);
    let children = s.snapshot()["children"]
        .as_array()
        .map_or(&[][..], Vec::as_slice);
    if children.is_empty() {
        list = list.child(muted(s.tr("inspector.empty_children"), k));
    }
    for child in children {
        let id = child["child_id"].as_str().unwrap_or("");
        let state = child["state"].as_str().unwrap_or("");
        let session = child["session_id"].as_str().unwrap_or("").to_owned();
        // An unnamed helper is named by its task; a finished one's title may be its bare id.
        let task = child["title"]
            .as_str()
            .filter(|value| !value.trim().is_empty() && *value != id);
        let name = child["name"]
            .as_str()
            .filter(|value| !value.trim().is_empty() && *value != id);
        let mut info = col().gap(4.0).child(state_title(
            s,
            name.or(task).unwrap_or(s.tr("transcript.subagent")),
            state,
            k,
        ));
        if let Some(description) = task.filter(|_| name.is_some()) {
            info = info.child(muted(description, k).font(k.ty.text_small).pl(13.0));
        }
        if notable(state) {
            info = info.child(
                muted(state_style(s, state, k).1, k)
                    .font(k.ty.text_small)
                    .pl(13.0),
            );
        }
        if let Some(outcome) = child["outcome"].as_str()
            && state_style(s, outcome, k).1 != state_style(s, state, k).1
        {
            info = info.child(status(s, outcome, k).pl(13.0));
        }
        let open = Button::new(s.tr("detail.open"))
            .variant(Variant::Ghost)
            .size(Size::Small)
            .dispatch(Action::OpenChild(session))
            .build(k)
            .key(format!("child-open-{id}"));
        let (stop, confirm) = if cancellable(state) {
            stop_controls(s, id, true, k)
        } else {
            (None, None)
        };
        list = list.child(list_entry(format!("child-{id}"), info, open, stop, confirm));
    }
    section(name, k).key("children").child(list)
}

pub fn background(s: &State, k: &Kit) -> El {
    let turns = s.snapshot()["background"]
        .as_array()
        .map_or(&[][..], Vec::as_slice);
    let name = s.tr("inspector.background");
    let mut list = col().role("list").label(name);
    if turns.is_empty() {
        list = list.child(muted(s.tr("inspector.empty_background"), k));
    }
    for turn in turns {
        let id = turn["turn_id"].as_str().unwrap_or("");
        let state = turn["state"].as_str().unwrap_or("");
        let mut info = col().gap(4.0).child(state_title(
            s,
            turn["title"].as_str().unwrap_or(id),
            state,
            k,
        ));
        if notable(state) {
            info = info.child(
                muted(state_style(s, state, k).1, k)
                    .font(k.ty.text_small)
                    .pl(13.0),
            );
        }
        // A null field is unknown; legacy daemons sent zero for the same case.
        if let Some(started) = turn["started_at_ms"]
            .as_i64()
            .filter(|ms| *ms > 0)
            .and_then(chrono_time)
        {
            info = info.child(
                muted(
                    &i18n::trf(&s.locale, "inspector.started", &[("time", &started)]),
                    k,
                )
                .font(k.ty.text_small)
                .pl(13.0),
            );
        }
        let open = Button::new(s.tr("detail.open"))
            .variant(Variant::Ghost)
            .size(Size::Small)
            .dispatch(Action::OpenBackground(turn["turn_id"].clone()))
            .build(k)
            .key(format!("background-open-{id}"));
        let (stop, confirm) = if cancellable(state) {
            stop_controls(s, id, false, k)
        } else {
            (None, None)
        };
        list = list.child(list_entry(
            format!("background-{id}"),
            info,
            open,
            stop,
            confirm,
        ));
    }
    section(name, k).key("background").child(list)
}

pub(crate) fn chrono_time(millis: i64) -> Option<String> {
    // UTC is explicit so a remote host timestamp never masquerades as local wall time.
    let seconds = millis.checked_div(1000)?;
    if seconds < 0 {
        return None;
    }
    let days = seconds / 86_400;
    let z = days + 719_468;
    let era = z / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let mut year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = mp + if mp < 10 { 3 } else { -9 };
    year += i64::from(month <= 2);
    Some(format!(
        "{year:04}-{month:02}-{day:02} {:02}:{:02}:{:02} UTC",
        seconds / 3600 % 24,
        seconds / 60 % 60,
        seconds % 60
    ))
}

fn metric(name: &str, value: &str, k: &Kit) -> El {
    row()
        .w_full()
        .items_start()
        .gap(10.0)
        .child(muted(name, k).grow(1.0).min_w(0.0))
        .child(
            text(value)
                .font(theme::code(12.0))
                .color(k.c.text_base)
                .wrap()
                .shrink(),
        )
}

/// The report counts caches inside input and reasoning inside output. Split them out
/// so the stacked bar measures each token once. Unreported reasoning stays in output.
fn token_parts(totals: &Value) -> Option<[Option<u64>; 5]> {
    let read = totals["cache_read_tokens"].as_u64()?;
    let write = totals["cache_write_tokens"].as_u64()?;
    let input = totals["input_tokens"]
        .as_u64()?
        .checked_sub(read)?
        .checked_sub(write)?;
    let reasoning = totals["reasoning_tokens"].as_u64();
    let output = totals["output_tokens"]
        .as_u64()?
        .checked_sub(reasoning.unwrap_or(0))?;
    Some([
        Some(input),
        Some(read),
        Some(write),
        Some(output),
        reasoning,
    ])
}

fn scaled(value: u128, total: u128) -> Option<f32> {
    (value > 0 && total > 0 && value <= total).then(|| (value as f64 / total as f64) as f32)
}

/// Stretched to the actual layout width by Rune. Numeric labels, not the colored
/// rectangles, are the accessible representation of every chart.
fn usage_bar(parts: impl IntoIterator<Item = (f32, Color)>, height: f32, k: &Kit) -> El {
    let mut shape = Shape::new().view_box(1.0, 1.0);
    let mut start = 0.0_f32;
    for (width, color) in parts {
        let end = (start + width).min(1.0);
        if end > start {
            shape = shape.fill([[start, 0.0], [end, 0.0], [end, 1.0], [start, 1.0]], color);
        }
        start = end;
    }
    canvas(shape)
        .w_full()
        .h(height)
        .clip_rounded(3.0)
        .fill(k.c.layer_02)
        .a11y_hidden()
}

fn usage_note(value: &str, k: &Kit) -> El {
    muted(value, k).font(k.ty.text_small)
}

fn usage_totals(s: &State, value: &Value, k: &Kit) -> El {
    let mut body = section(s.tr("usage.breakdown"), k).key("usage-composition");
    let Some(parts) = token_parts(value) else {
        // Missing detail or overlapping legacy cache counts cannot form a partition.
        // Keep the raw counters readable, but don't draw a misleading bar.
        return body.children(
            [
                ("input_tokens", "usage.input"),
                ("cache_read_tokens", "usage.cache_read"),
                ("cache_write_tokens", "usage.cache_write"),
                ("output_tokens", "usage.output"),
                ("reasoning_tokens", "usage.reasoning"),
            ]
            .map(|(field, key)| {
                let count = value[field].as_u64().map(u128::from);
                metric(s.tr(key), &usage_tokens(s, count), k).help(usage_count(s, count))
            }),
        );
    };
    let colors = theme::paper(k.dark).series;
    let token_sum = parts.into_iter().flatten().map(u128::from).sum();
    if token_sum > 0 {
        body = body.child(
            usage_bar(
                parts.into_iter().zip(colors).filter_map(|(count, color)| {
                    Some((scaled(u128::from(count?), token_sum)?, color))
                }),
                14.0,
                k,
            )
            .key("usage-composition-bar"),
        );
    }
    let mut legend = row().w_full().gap(12.0).flex_wrap();
    for ((count, color), key) in parts.into_iter().zip(colors).zip([
        "usage.uncached_input",
        "usage.cache_read",
        "usage.cache_write",
        if parts[4].is_some() {
            "usage.non_reasoning_output"
        } else {
            "usage.output"
        },
        "usage.reasoning",
    ]) {
        legend = legend.child(
            row()
                .key(key)
                .center_y()
                .gap(5.0)
                .help(usage_count(s, count.map(u128::from)))
                .child(el().size(8.0, 8.0).radius(2.0).fill(color).a11y_hidden())
                .child(text(s.tr(key)).font(k.ty.text_small).color(k.c.text_muted))
                .child(
                    text(usage_tokens(s, count.map(u128::from)))
                        .font(theme::code(12.0))
                        .color(k.c.text_base),
                ),
        );
    }
    body.child(legend)
}

fn usage_count(s: &State, count: Option<u128>) -> String {
    count.map_or_else(
        || s.tr("usage.unknown").to_owned(),
        |count| count.to_string(),
    )
}

fn usage_tokens(s: &State, count: Option<u128>) -> String {
    match count.and_then(|n| u64::try_from(n).ok()) {
        Some(count) => super::transcript::compact_tokens(&s.locale, count),
        None => usage_count(s, count),
    }
}

fn spend_value(totals: &Value) -> &Value {
    totals.get("spend").unwrap_or(&totals["cost_usd"])
}

struct UsageRank<'a> {
    /// `None` is the combined remainder, not a host-supplied name.
    name: Option<&'a str>,
    tokens: Option<u128>,
    spend: Option<f64>,
    estimated: bool,
    incomplete: bool,
}

fn ranked_usage<'a>(rows: &'a [Value], field: &str, limit: usize) -> Vec<UsageRank<'a>> {
    let mut ranked: Vec<_> = rows
        .iter()
        .filter_map(|row| {
            let totals = &row["totals"];
            Some(UsageRank {
                name: Some(row[field].as_str()?),
                tokens: totals["total_tokens"].as_u64().map(u128::from),
                spend: spend_value(totals)
                    .as_f64()
                    .filter(|n| n.is_finite() && *n >= 0.0),
                estimated: totals["spend_estimated"] == true,
                incomplete: row["complete"] == false || row["incomplete"] == true,
            })
        })
        .collect();
    ranked.sort_unstable_by(|a, b| b.tokens.cmp(&a.tokens).then_with(|| a.name.cmp(&b.name)));
    if ranked.len() > limit {
        let mut other = UsageRank {
            name: None,
            tokens: Some(0),
            spend: Some(0.0),
            estimated: false,
            incomplete: false,
        };
        for row in ranked.drain(limit..) {
            other.tokens = other.tokens.zip(row.tokens).map(|(a, b)| a + b);
            other.spend = other
                .spend
                .zip(row.spend)
                .map(|(a, b)| a + b)
                .filter(|n| n.is_finite());
            other.estimated |= row.estimated;
            other.incomplete |= row.incomplete;
        }
        ranked.push(other);
    }
    ranked
}

fn origin_name<'a>(s: &'a State, origin: &'a str) -> &'a str {
    match origin {
        "architecture" => s.tr("usage.origin_architecture"),
        "planner" => s.tr("usage.origin_planner"),
        "review" => s.tr("usage.origin_review"),
        "retro" => s.tr("usage.origin_retro"),
        "dream" => s.tr("usage.origin_plan"),
        "comic" => s.tr("usage.origin_comic"),
        other => other,
    }
}

fn usage_ranking(s: &State, rows: &[Value], field: &str, k: &Kit) -> El {
    let models = field == "model";
    let ranked = ranked_usage(rows, field, 3);
    let total: Option<u128> = ranked.iter().map(|entry| entry.tokens).sum();
    let mut body = section(
        s.tr(if models {
            "usage.models"
        } else {
            "usage.origins"
        }),
        k,
    )
    .key(format!("usage-ranking-{field}"));
    if total.is_some_and(|n| n > 0) {
        body = body.child(usage_note(s.tr("usage.recorded_share"), k));
    }
    for (index, entry) in ranked.into_iter().enumerate() {
        let name = entry.name.map_or(s.tr("usage.other"), |name| {
            if models { name } else { origin_name(s, name) }
        });
        let tokens = usage_tokens(s, entry.tokens);
        let unit = s.tr("usage.tokens_unit");
        let exact = usage_count(s, entry.tokens);
        let spend = money(s, &Value::from(entry.spend), entry.estimated);
        let exact_spend = entry
            .spend
            .map_or_else(|| spend.clone(), |n| format!("${n}"));
        let mut line = col()
            .key(format!("usage-{field}-row-{index}"))
            .w_full()
            .gap(3.0)
            .child(title(name, k).wrap_anywhere())
            .child(
                usage_note(&format!("{tokens} {unit} · {spend}"), k)
                    .help(format!("{exact} {unit} · {exact_spend}")),
            );
        if entry.incomplete {
            line = line.child(usage_note(s.tr("usage.incomplete"), k));
        }
        if let Some(fraction) = entry
            .tokens
            .zip(total)
            .and_then(|(count, total)| scaled(count, total))
        {
            let color = if entry.name.is_none() {
                k.c.icon_muted
            } else if models {
                k.c.icon_accent
            } else {
                k.c.success.fg
            };
            line = line.child(
                usage_bar([(fraction, color)], 5.0, k).key(format!("usage-{field}-bar-{index}")),
            );
        }
        body = body.child(line);
    }
    body
}

fn usage_activity(s: &State, activity: &Value, k: &Kit) -> El {
    let mut pairs = row().w_full().gap(16.0).flex_wrap();
    for (spec, is_time) in [
        (
            [
                (
                    "api_duration_ms",
                    "api_duration_complete",
                    "usage.api_time",
                    k.c.icon_accent,
                ),
                (
                    "wall_duration_ms",
                    "wall_duration_complete",
                    "usage.wall_time",
                    k.c.icon_muted,
                ),
            ],
            true,
        ),
        (
            [
                (
                    "lines_added",
                    "code_complete",
                    "usage.lines_added",
                    k.c.success.fg,
                ),
                (
                    "lines_removed",
                    "code_complete",
                    "usage.lines_removed",
                    k.c.danger.fg,
                ),
            ],
            false,
        ),
    ] {
        let measured = spec.map(|(field, complete, _, _)| {
            activity[field]
                .as_u64()
                .filter(|_| activity[complete] == true)
        });
        // The pair has a shared axis; don't suggest a comparison if one side is unknown.
        let scale = measured[0]
            .zip(measured[1])
            .map(|(a, b)| u128::from(a.max(b)));
        let mut pair = col().w(220.0).min_w(0.0).shrink().grow(1.0).gap(5.0);
        for ((field, _, key, color), count) in spec.into_iter().zip(measured) {
            let value = match count {
                Some(n) if is_time && n < 1000 => {
                    i18n::trf(&s.locale, "time.milliseconds", &[("n", &n.to_string())])
                }
                Some(n) if is_time && n < 60_000 => {
                    let seconds = format!("{:.1}", n as f64 / 1000.0);
                    i18n::trf(&s.locale, "time.seconds", &[("n", &seconds)])
                }
                Some(n) if is_time => duration(s, n),
                n => usage_count(s, n.map(u128::from)),
            };
            pair = pair.child(metric(s.tr(key), &value, k));
            if let Some(fraction) = count
                .zip(scale)
                .and_then(|(n, max)| scaled(u128::from(n), max))
            {
                pair = pair.child(
                    usage_bar([(fraction, color)], 5.0, k).key(format!("usage-activity-{field}")),
                );
            }
        }
        pairs = pairs.child(pair);
    }
    section(s.tr("usage.session_activity"), k)
        .key("usage-activity")
        .child(pairs)
}

/// One headline figure: a large number over its muted name.
fn figure(name: &str, value: &str, key: &str, size: f32, k: &Kit) -> El {
    col()
        .key(key)
        .gap(2.0)
        .min_w(0.0)
        .role("group")
        .label(format!("{name}: {value}"))
        .child(
            text(value)
                .font(theme::prose(size, 500.0))
                .color(k.c.text_base)
                .truncate(),
        )
        .child(muted(name, k).font(k.ty.text_small))
}

fn figures(s: &State, totals: &Value, compact: bool, k: &Kit) -> El {
    let spend = spend_value(totals);
    let measured_spend = spend.as_f64().filter(|n| n.is_finite());
    let estimated = totals["spend_estimated"] == true && measured_spend.is_some();
    let cost = if compact && estimated {
        "usage.estimated_cost"
    } else {
        "usage.cost"
    };
    let size = if compact { 17.0 } else { 22.0 };
    let tokens = totals["total_tokens"].as_u64().map(u128::from);
    let spend_figure = figure(
        s.tr(cost),
        &money(s, spend, estimated && !compact),
        "usage-cost",
        size,
        k,
    );
    let spend_figure = if let Some(n) = measured_spend {
        spend_figure.help(format!("${n}"))
    } else {
        spend_figure
    };
    row()
        .w_full()
        .gap(if compact { 10.0 } else { 24.0 })
        .flex_wrap()
        .child(
            figure(
                s.tr("usage.total_tokens"),
                &usage_tokens(s, tokens),
                "usage-total_tokens",
                size,
                k,
            )
            .help(usage_count(s, tokens)),
        )
        .child(spend_figure)
        .child(figure(
            s.tr("usage.requests"),
            &amount(s, &totals["request_count"]),
            "usage-request_count",
            size,
            k,
        ))
}

pub(super) const USAGE_LABEL_FIELDS: [(&str, &str); 3] = [
    ("period", "scope_label"),
    ("status", "status_label"),
    ("completeness", "completeness_label"),
];

pub(super) fn usage_display_value<'a>(object: &'a Value, name: &str) -> &'a Value {
    USAGE_LABEL_FIELDS
        .iter()
        .find(|(raw, _)| *raw == name)
        .and_then(|(_, label)| object.get(*label))
        .filter(|label| label.as_str().is_some_and(|text| !text.is_empty()))
        .unwrap_or(&object[name])
}

pub fn usage(s: &State, k: &Kit) -> El {
    document(
        col()
            .gap(16.0)
            .child(page_title(s.tr("usage.title"), k))
            .child(usage_body(s, k, false)),
        "usage-scroll",
        false,
    )
}

fn pick_scope(s: &mut State, index: usize, tx: &mut rune::Tx) {
    s.dispatch(
        Action::SetField {
            key: USAGE_SCOPE.into(),
            text: USAGE_SCOPES[index].0.into(),
        },
        tx,
    );
    s.dispatch(usage_request(s), tx);
}

fn usage_body(s: &State, k: &Kit, compact: bool) -> El {
    let labels = USAGE_SCOPES.map(|(_, _, key)| s.tr(key));
    let current = USAGE_SCOPES
        .iter()
        .position(|(id, _, _)| *id == field(s, USAGE_SCOPE))
        .unwrap_or(0);
    // The narrow Inspector pane shows short captions, sharing its width, and names each
    // segment in full; the page fits every caption whole.
    let scope = if compact {
        let short = [
            "usage.session_short",
            "usage.24h_short",
            "usage.7d_short",
            "usage.30d_short",
        ]
        .map(|key| s.tr(key));
        Segmented::new(&short, Some(current))
            .names(&labels)
            .size(Size::Small)
            .fill(&[])
    } else {
        Segmented::new(&labels, Some(current))
    }
    .label(s.tr("usage.scope"))
    .on_pick(pick_scope)
    .build(k)
    .key("usage-scope");
    let mut body = col()
        .key("usage")
        .w_full()
        .gap(if compact { 16.0 } else { 20.0 })
        .role("region")
        .label(s.tr("usage.title"))
        .child(scope);
    let report = &s.usage_report;
    let is_report = report["period"] == USAGE_SCOPES[current].1;
    if is_report {
        let mut status_row = row()
            .w_full()
            .gap(8.0)
            .flex_wrap()
            .key("usage-report-details");
        for (object, field, name) in [
            (report, "period", "pickers.period"),
            (&report["coverage"], "status", "pickers.coverage"),
            (report, "completeness", "pickers.completeness"),
        ] {
            if let Some(value) = usage_display_value(object, field).as_str() {
                status_row = status_row.child(
                    paper::pill(k, PillTone::Neutral, value)
                        .key(field)
                        .description(s.tr(name)),
                );
            }
        }
        let mut details = col().w_full().gap(6.0).child(status_row);
        if let Some(turns) = report["history_turns"].as_u64() {
            details = details.child(usage_note(
                &format!("{}: {turns}", s.tr("usage.session_turns")),
                k,
            ));
        }
        if report["completeness"]
            .as_str()
            .is_some_and(|c| c != "complete")
        {
            details = details.child(usage_note(s.tr("usage.incomplete_note"), k));
        }
        body = body.child(details);
        if report["totals"].is_object() {
            body = body
                .child(figures(s, &report["totals"], compact, k))
                .child(usage_totals(s, &report["totals"], k));
        } else {
            body = body.child(usage_note(s.tr("usage.no_data"), k).key("usage-no-data"));
        }
        if current == 0 && report["session_activity"].is_object() {
            body = body.child(usage_activity(s, &report["session_activity"], k));
        }
        let mut rankings = if compact { col() } else { row().flex_wrap() }
            .w_full()
            .gap(20.0);
        let mut any = false;
        for (array, field) in [("models", "model"), ("origins", "origin")] {
            if let Some(rows) = report[array].as_array().filter(|rows| !rows.is_empty()) {
                let chart = usage_ranking(s, rows, field, k);
                rankings = rankings.child(if compact {
                    chart
                } else {
                    chart.w(260.0).min_w(0.0).shrink().grow(1.0)
                });
                any = true;
            }
        }
        if any {
            body = body.child(rankings);
        }
    } else {
        // A previous scope's report and live session counters are not rolling measurements.
        body =
            body.child(usage_note(s.tr("usage.awaiting_report"), k).key("usage-awaiting-report"));
    }
    if current != 0 {
        return body;
    }
    let live = &s.snapshot()["usage"];
    let used = live["context_used"].as_u64();
    let size = live["context_size"].as_u64();
    let context_counts = |used: &str, size: &str| {
        i18n::trf(
            &s.locale,
            "usage.context_meter",
            &[("used", used), ("size", size)],
        )
    };
    let mut context = section(s.tr("usage.context"), k)
        .key("usage-context")
        .child(
            label(
                &context_counts(
                    &usage_tokens(s, used.map(u128::from)),
                    &usage_tokens(s, size.map(u128::from)),
                ),
                k,
            )
            .help(context_counts(
                &usage_count(s, used.map(u128::from)),
                &usage_count(s, size.map(u128::from)),
            )),
        );
    if let (Some(used), Some(size)) = (used, size.filter(|n| *n > 0)) {
        let ratio = (used as f64 / size as f64).clamp(0.0, 1.0) as f32;
        context = context.child(
            row()
                .key("context-meter")
                .role("meter")
                .label(s.tr("usage.context"))
                .range_value(ratio as f64, 0.0, 1.0)
                .w_full()
                .h(4.0)
                .radius(2.0)
                .fill(k.c.layer_02)
                .child(el().h(4.0).w_frac(ratio).radius(2.0).fill(if ratio >= 0.9 {
                    k.c.warning.fg
                } else {
                    k.c.text_muted
                })),
        );
    }
    body.child(context)
}

fn changes(s: &State, k: &Kit) -> El {
    let mut body = section(s.tr("inspector.diff"), k).key("inspector-changes");
    let mut any = false;
    for block in s.snapshot()["blocks"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|b| b["kind"] == "diff")
    {
        if any {
            body = body.child(rule(k));
        }
        any = true;
        let id = block["block_id"].as_str().unwrap_or("");
        body = body.child(
            section(block["path"].as_str().unwrap_or(""), k)
                .key(format!("inspector-diff-{id}"))
                .child(patch_rows(block["patch"].as_str().unwrap_or(""), k)),
        );
    }
    if !any {
        body = body.child(muted(s.tr("inspector.empty_diff"), k));
    }
    body
}

fn patch_rows(patch: &str, k: &Kit) -> El {
    // Reuse the Oklab washes and selectable diff rows of editorial Markdown. A longer
    // fence keeps even a context line containing a Markdown fence inside the patch.
    let fence = patch
        .lines()
        .map(|line| line.trim_start().bytes().take_while(|&b| b == b'~').count())
        .max()
        .map_or(3, |length| (length + 1).max(3));
    let mut source = String::with_capacity(2 * fence + patch.len() + 6);
    source.extend(std::iter::repeat_n('~', fence));
    source.push_str("diff\n");
    source.push_str(patch);
    if !patch.ends_with('\n') {
        source.push('\n');
    }
    source.extend(std::iter::repeat_n('~', fence));
    Markdown::new(source)
        .style(theme::markdown(k).code_block_font(theme::code(12.0)))
        .selectable(true)
        .build(k)
        .w_full()
}

/// Review and retro with their latest status and a Run button. With
/// `ran_only` (the Activity tab) a service that never ran this session is left out, and the
/// section with it when none did; the palette still starts them.
fn services(s: &State, k: &Kit, ran_only: bool) -> Option<El> {
    let name = s.tr("inspector.services");
    let mut body = section(name, k)
        .gap(0.0)
        .key("inspector-services")
        .role("region")
        .label(name);
    let mut listed = false;
    for (command, name) in [("review", "surface.review"), ("retro", "surface.retro")] {
        let mut entry = col()
            .w_full()
            .gap(2.0)
            .py(7.0)
            .key(format!("service-{command}"))
            .child(title(s.tr(name), k));
        // Host-owned status and notices are shown verbatim; no inferred completion from prose.
        // This inline summary skips full-only notices; Ctrl+O keeps them.
        let mut found = false;
        for item in s.snapshot()["activity"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|item| {
                item["id"].as_str() == Some(command) || item["target"].as_str() == Some(command)
            })
        {
            found = true;
            entry = entry.child(
                muted(
                    &format!(
                        "{} · {} {}",
                        item["title"].as_str().unwrap_or(""),
                        s.tr("inspector.elapsed"),
                        duration(s, item["elapsed_ms"].as_u64().unwrap_or(0))
                    ),
                    k,
                )
                .font(k.ty.text_small),
            );
            if let Some(sentence) = item["last_sentence"].as_str() {
                entry = entry.child(muted(sentence, k).font(k.ty.text_small));
            }
        }
        let normalized = command.replace('-', "_");
        if let Some(store) = s.active.as_ref().and_then(|id| s.sessions.get(id)) {
            for notice in store
                .notices
                .iter()
                .rev()
                .filter(|notice| {
                    !super::transcript::full_only(notice)
                        && notice["code"].as_str().is_some_and(|code| {
                            code.starts_with(command) || code.starts_with(&normalized)
                        })
                })
                .take(1)
            {
                found = true;
                entry = entry
                    .child(muted(notice["text"].as_str().unwrap_or(""), k).font(k.ty.text_small));
            }
        }
        for notice in s.snapshot()["blocks"]
            .as_array()
            .into_iter()
            .flatten()
            .rev()
            .filter(|b| {
                !super::transcript::full_only(b)
                    && b["code"].as_str().is_some_and(|code| {
                        code.starts_with(command) || code.starts_with(&normalized)
                    })
            })
            .take(1)
        {
            found = true;
            entry =
                entry.child(muted(notice["text"].as_str().unwrap_or(""), k).font(k.ty.text_small));
        }
        let service = normalized.as_str();
        if let Some(reply) = s.fields.get(&reply_key(service)) {
            found = true;
            entry = entry.child(
                muted(&reply.text, k)
                    .font(k.ty.text_small)
                    .key(format!("service-reply-{command}")),
            );
        }
        if let Some(error) = s.fields.get(&error_key(service)) {
            found = true;
            entry = entry.child(
                text(&error.text)
                    .font(k.ty.text_small)
                    .color(k.c.danger.fg)
                    .wrap()
                    .w_full()
                    .role("alert")
                    .key(format!("service-error-{command}")),
            );
        }
        if !found {
            if ran_only && field(s, SERVICE_PENDING) != service {
                continue;
            }
            entry = entry.child(muted(s.tr("inspector.service_idle"), k).font(k.ty.text_small));
        }
        listed = true;
        let label = format!("{} {}", s.tr("inspector.run"), s.tr(name));
        // Pending until the daemon answers; a second press cannot start the service twice.
        let run = if field(s, SERVICE_PENDING) == service {
            text(s.tr("inspector.service_starting"))
                .font(k.ty.text_small)
                .color(k.c.text_muted)
                .px(6.0)
                .py(5.0)
                .role("status")
                .label(label)
                .key(format!("service-run-{command}"))
        } else {
            Button::new(s.tr("inspector.run"))
                .variant(Variant::Ghost)
                .size(Size::Small)
                .dispatch(Action::Request {
                    method: SERVICE_RUN.into(),
                    params: json!({"session_id": s.active, "service": service}),
                })
                .build(k)
                .key(format!("service-run-{command}"))
                .label(label)
        };
        body = body.child(
            row()
                .w_full()
                .center_y()
                .gap(8.0)
                .child(entry.grow(1.0).min_w(0.0))
                .child(run),
        );
    }
    listed.then_some(body)
}

/// The host's `/review` and `/retro` handlers behind the Run buttons.
const SERVICE_RUN: &str = "_reirin/services/run";
/// The service whose Run request awaits the daemon's answer.
const SERVICE_PENDING: &str = "inspector:service_pending";
fn reply_key(service: &str) -> String {
    format!("inspector:service_reply:{service}")
}
fn error_key(service: &str) -> String {
    format!("inspector:service_error:{service}")
}

/// Marks a Run request pending and clears that service's previous answer.
pub(crate) fn start_service_run(s: &mut State, params: &Value) {
    let service = params["service"].as_str().unwrap_or("").to_owned();
    s.fields.remove(&reply_key(&service));
    s.fields.remove(&error_key(&service));
    s.fields
        .entry(SERVICE_PENDING.into())
        .or_insert_with(|| rune::TextEdit::new(""))
        .replace_text(service);
}

/// The host's text answer stays beside its service; an interaction it opened arrives as its
/// own card, and progress as activity and notices.
pub(crate) fn apply_service_run(s: &mut State, value: &Value) {
    let service = s
        .fields
        .remove(SERVICE_PENDING)
        .map(|edit| edit.text.clone())
        .unwrap_or_default();
    if let Some(reply) = value["text"]
        .as_str()
        .filter(|text| !text.trim().is_empty())
    {
        s.fields
            .insert(reply_key(&service), rune::TextEdit::new(reply.trim()));
    }
}

/// Keeps a failed Run beside its service instead of the window banner. Returns whether the
/// failure was claimed.
pub(crate) fn fail_service_run(s: &mut State, method: &str, message: &str) -> bool {
    if method != SERVICE_RUN {
        return false;
    }
    let service = s
        .fields
        .remove(SERVICE_PENDING)
        .map(|edit| edit.text.clone())
        .unwrap_or_default();
    s.fields
        .insert(error_key(&service), rune::TextEdit::new(message));
    true
}

fn raw(value: &str, k: &Kit) -> El {
    text(value)
        .font(theme::code(12.0))
        .color(k.c.text_base)
        .wrap_anywhere()
        .w_full()
        .selectable(true)
        .selection_color(k.selection())
}

fn markdown(value: &str, streaming: bool, k: &Kit) -> El {
    Markdown::new(value)
        .style(theme::markdown(k))
        .highlighter(highlight::for_markdown(value))
        .streaming(streaming)
        .selectable(true)
        .build(k)
        .w_full()
}

fn detail_copy(s: &State, key: &str, name: &str, value: &str, k: &Kit) -> El {
    let action = Action::CopyText(value.to_owned());
    let label = i18n::trf(&s.locale, "detail.copy_value", &[("name", name)]);
    IconButton::new(k.glyph.copy)
        .size(Size::Small)
        .variant(Variant::Quiet)
        .label(&label)
        .on_press_tx(move |s: &mut State, tx| s.dispatch(action.clone(), tx))
        .build(k)
        .key(format!("detail-copy-{key}"))
        .help(label)
}

fn detail_metadata(s: &State, fields: &[(&str, &str, Option<&str>)], k: &Kit) -> El {
    col()
        .key("detail-metadata")
        .w_full()
        .gap(4.0)
        .padding(10.0)
        .radius(theme::layout::CONTROL_RADIUS)
        .fill(k.c.layer_02)
        .children(fields.iter().filter_map(|&(id, key, value)| {
            let value = value.filter(|v| !v.is_empty())?;
            let name = s.tr(key);
            Some(
                row()
                    .key(format!("detail-meta-{id}"))
                    .w_full()
                    .gap(8.0)
                    .center_y()
                    .child(usage_note(name, k).w_frac(0.25).min_w(0.0).shrink())
                    .child(raw(value, k).grow(1.0).min_w(0.0).shrink())
                    .child(detail_copy(s, id, name, value, k)),
            )
        }))
}

fn detail_section(
    s: &State,
    id: &str,
    name: &str,
    value: &str,
    prose: bool,
    streaming: bool,
    k: &Kit,
) -> El {
    col()
        .key(format!("detail-{id}"))
        .w_full()
        .gap(8.0)
        .child(rule(k))
        .child(
            row()
                .w_full()
                .center_y()
                .gap(8.0)
                .child(title(name, k).role("heading").grow(1.0).min_w(0.0))
                .children((!value.is_empty()).then(|| detail_copy(s, id, name, value, k))),
        )
        .child(if prose {
            markdown(value, streaming, k)
        } else {
            raw(value, k)
        })
}

pub fn detail(s: &State, k: &Kit) -> El {
    let session_id = field(s, "ui:detail_session");
    let turn_id = field(s, "ui:detail_turn");
    let block_id = selected(s, "ui:detail");
    let mut body = col()
        .key("detail")
        .w_full()
        .gap(14.0)
        .role("region")
        .label(s.tr("detail.title"))
        .child(page_title(
            s.tr(if !session_id.is_empty() {
                "detail.conversation"
            } else if !turn_id.is_empty() {
                "detail.background"
            } else {
                "detail.title"
            }),
            k,
        ));
    if !session_id.is_empty() {
        // The child's read-only `child_snapshot`; this window never attaches to it.
        let snapshot = s
            .detail_child
            .as_ref()
            .filter(|snapshot| snapshot["session"]["session_id"] == session_id);
        if let Some(name) = snapshot
            .and_then(|snapshot| snapshot["session"]["title"].as_str())
            .filter(|name| !name.is_empty())
        {
            body = body.child(title(name, k).role("heading"));
        }
        body = body.child(detail_metadata(
            s,
            &[
                ("session", "detail.session_id", Some(session_id)),
                (
                    "workspace",
                    "session.workspace",
                    snapshot.and_then(|snapshot| snapshot["session"]["workspace_root"].as_str()),
                ),
            ],
            k,
        ));
        for child in s.snapshot()["children"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|c| c["session_id"] == session_id)
        {
            body = body.child(status(s, child["state"].as_str().unwrap_or(""), k));
            if cancellable(child["state"].as_str().unwrap_or("")) {
                body = body.child(cancel_controls(
                    s,
                    child["child_id"].as_str().unwrap_or(""),
                    true,
                    k,
                ));
            }
        }
        if let Some(snapshot) = snapshot {
            for block in snapshot["blocks"].as_array().into_iter().flatten() {
                body = body.child(conversation_block(s, block, k));
            }
        } else {
            body = body.child(muted(s.tr("detail.loading"), k));
        }
    } else if !turn_id.is_empty() {
        let turn = s.snapshot()["background"]
            .as_array()
            .into_iter()
            .flatten()
            .find(|t| t["turn_id"] == turn_id);
        if let Some(name) = turn
            .and_then(|turn| turn["title"].as_str())
            .filter(|name| !name.is_empty())
        {
            body = body.child(title(name, k).role("heading"));
        }
        let started = turn
            .and_then(|turn| turn["started_at_ms"].as_i64())
            .filter(|&millis| millis > 0)
            .and_then(chrono_time);
        body = body.child(detail_metadata(
            s,
            &[
                ("turn", "detail.turn_id", Some(turn_id)),
                ("started", "detail.started", started.as_deref()),
            ],
            k,
        ));
        if let Some(turn) = turn {
            body = body.child(status(s, turn["state"].as_str().unwrap_or(""), k));
            if cancellable(turn["state"].as_str().unwrap_or("")) {
                body = body.child(cancel_controls(s, turn_id, false, k));
            }
        }
        // The root's own transcript from `background_snapshot`; foreground blocks never
        // carry it.
        match s
            .detail_background
            .as_ref()
            .filter(|detail| detail.turn_id == turn_id && detail.store.snapshot.is_some())
        {
            Some(detail) => {
                for block in detail.store.blocks() {
                    body = body.child(conversation_block(s, block, k));
                }
            }
            None => body = body.child(muted(s.tr("detail.loading"), k)),
        }
    } else if !block_id.is_empty() {
        let owner = selected(s, "ui:detail_owner");
        let owner_snapshot = s
            .sessions
            .get(owner)
            .and_then(|store| store.snapshot.as_ref())
            .unwrap_or_else(|| s.snapshot());
        if let Some(block) = owner_snapshot["blocks"]
            .as_array()
            .into_iter()
            .flatten()
            .find(|b| b["block_id"] == block_id)
        {
            if let Some(name) = block["title"]
                .as_str()
                .or_else(|| block["name"].as_str())
                .or_else(|| block["command"].as_str())
                .filter(|name| !name.is_empty())
            {
                body = body.child(title(name, k).role("heading").wrap_anywhere());
            }
            body = body.child(detail_metadata(
                s,
                &[
                    ("block", "detail.block_id", Some(block_id)),
                    ("turn", "detail.turn_id", block["turn_id"].as_str()),
                    (
                        "tool-call",
                        "detail.tool_call_id",
                        block["tool_call_id"].as_str(),
                    ),
                    ("cwd", "detail.cwd", block["cwd"].as_str()),
                    ("path", "pickers.target_path", block["path"].as_str()),
                ],
                k,
            ));
            if let Some(child_id) = block["child_session_id"].as_str().or_else(|| {
                if block["kind"] == "subagent" {
                    block["session_id"].as_str()
                } else {
                    None
                }
            }) {
                let child = child_id.to_owned();
                body = body.child(
                    Button::new(s.tr("transcript.subagent_open"))
                        .variant(Variant::Ghost)
                        .size(Size::Small)
                        .dispatch(Action::OpenChild(child))
                        .build(k)
                        .key("detail-open-child"),
                );
            }
            let mut present = false;
            for (name, title) in [
                ("output", "detail.output"),
                ("raw_input", "detail.raw_input"),
                ("raw_result", "detail.raw_result"),
                ("thinking", "transcript.thinking"),
                ("text", "detail.output"),
                ("review_correction", "transcript.review_correction"),
            ] {
                let value = s
                    .view_data
                    .get(name)
                    .filter(|v| !v.is_null())
                    .unwrap_or(&block[name]);
                if !value.is_null() {
                    present = true;
                    let serialized;
                    let value = if let Some(value) = value.as_str() {
                        value
                    } else {
                        serialized = value.to_string();
                        &serialized
                    };
                    body = body.child(detail_section(
                        s,
                        name,
                        s.tr(title),
                        value,
                        name == "text",
                        block["streaming"] == true,
                        k,
                    ));
                }
            }
            if block["output_truncated"] == true && s.view_data.is_null() {
                body = body.child(muted(s.tr("detail.loading"), k));
            } else if !present {
                body = body.child(conversation_block(s, block, k));
            }
        } else {
            body = body.child(muted(s.tr("detail.none"), k));
        }
    } else {
        // Ctrl+O without a selection is the full, uncollapsed read-only transcript.
        for block in s.snapshot()["blocks"].as_array().into_iter().flatten() {
            body = body.child(conversation_block(s, block, k));
        }
    }
    if session_id.is_empty() && turn_id.is_empty() {
        body = body.child(children(s, k)).child(background(s, k));
    }
    document(body, "detail-scroll", !session_id.is_empty())
}

fn conversation_block(s: &State, block: &Value, k: &Kit) -> El {
    let id = block["block_id"].as_str().unwrap_or("");
    let mut content = col()
        .key(format!("detail-block-{id}"))
        .w_full()
        .gap(8.0)
        .child(super::transcript::block(s, k, block));
    // Full transcript mode does not inherit the inline tool/thinking folds.
    for (name, title) in [
        ("thinking", "transcript.thinking"),
        ("raw_input", "detail.raw_input"),
        ("raw_result", "detail.raw_result"),
    ] {
        if let Some(value) = block[name].as_str() {
            content = content.child(section(s.tr(title), k).child(raw(value, k)));
        }
    }
    if block["kind"] == "tool"
        && !s.expanded.contains(id)
        && !matches!(block["status"].as_str(), Some("failed" | "held"))
        && let Some(output) = block["output"].as_str()
    {
        content = content.child(section(s.tr("detail.output"), k).child(raw(output, k)));
    }
    if block["output_truncated"] == true {
        content = content.child(
            Button::new(s.tr("transcript.details"))
                .variant(Variant::Ghost)
                .size(Size::Small)
                .dispatch(Action::BlockDetail(id.into()))
                .build(k)
                .key(format!("detail-expand-{id}")),
        );
    }
    content
}

#[cfg(test)]
mod tests {
    use super::*;
    use rune::{Cx, Env, Runtime};

    fn view(s: &State, _: &mut Cx<State>) -> El {
        let k = theme::kit(false, theme::Motion::Off);
        match s.surface.as_str() {
            "progress" => progress(s, k),
            "children" => children(s, k),
            "background" => background(s, k),
            "detail" => detail(s, k),
            "usage" => usage(s, k),
            _ => render(s, k),
        }
    }

    fn state(snapshot: Value, surface: &str) -> State {
        let mut state = State::default();
        state.demo = true;
        state.surface = surface.into();
        state.active = Some("parent".into());
        state.sessions.entry("parent".into()).or_default().snapshot = Some(snapshot);
        state
    }

    #[test]
    fn a_service_run_is_pending_then_answers_beside_its_service() {
        let mut s = State::default();
        s.active = Some("s".into());
        let worker = crate::app::TestWorker::attach(&mut s);
        let mut tx = rune::Tx::default();
        let run = json!({"session_id":"s","service":"review"});
        s.dispatch(
            Action::Request {
                method: SERVICE_RUN.into(),
                params: run.clone(),
            },
            &mut tx,
        );
        assert_eq!(worker.take_request(), (SERVICE_RUN.to_owned(), run));
        assert_eq!(field(&s, SERVICE_PENDING), "review");
        apply_service_run(
            &mut s,
            &json!({"kind":"text","text":"Review requires gateway login. Use /login."}),
        );
        assert!(field(&s, SERVICE_PENDING).is_empty());
        assert_eq!(
            field(&s, &reply_key("review")),
            "Review requires gateway login. Use /login."
        );
        // A refusal stays on its service, not the window banner.
        start_service_run(&mut s, &json!({"service":"review"}));
        assert!(fail_service_run(&mut s, SERVICE_RUN, "session busy"));
        assert_eq!(field(&s, &error_key("review")), "session busy");
        assert!(!fail_service_run(&mut s, "_reirin/usage/get", "x"));
    }

    fn runtime(state: State) -> Runtime<State> {
        let mut runtime = Runtime::new(
            state,
            view,
            (1100.0, 1400.0),
            Env {
                system_dark: false,
                scale: 1.0,
            },
        );
        runtime.frame(0.0);
        runtime
    }

    fn click(runtime: &mut Runtime<State>, key: &str) {
        let (x, y) = runtime
            .find(key)
            .unwrap_or_else(|| panic!("missing inspector key {key}"));
        runtime.pointer_down(x, y);
        runtime.pointer_up(x, y);
        runtime.frame(1.0 / 60.0);
    }

    #[test]
    fn usage_preserves_unknown_and_reported_zero() {
        let mut state = State::default();
        for locale in ["en", "zh", "ja"] {
            state.locale = locale.into();
            assert_eq!(amount(&state, &Value::Null), state.tr("usage.unknown"));
            assert_eq!(amount(&state, &json!(0)), "0");
            assert_eq!(
                money(&state, &Value::Null, false),
                state.tr("usage.unknown")
            );
            assert_eq!(money(&state, &json!(0.0), false), "$0.0000");
            assert_eq!(money(&state, &json!(0.81070), false), "$0.8107");
            assert_eq!(money(&state, &json!(1.47400), false), "$1.47");
            assert!(money(&state, &json!(0.1), true).contains(state.tr("usage.estimated")));
        }
    }

    #[test]
    fn usage_tokens_use_the_same_local_units_as_the_turn_summary() {
        let mut state = State::default();
        for (locale, expected) in [("en", "242k"), ("zh", "24.2万"), ("ja", "24.2万")] {
            state.locale = locale.into();
            assert_eq!(usage_tokens(&state, Some(242_000)), expected);
            assert_eq!(usage_count(&state, Some(242_000)), "242000");
        }
    }

    #[test]
    fn composition_does_not_count_cached_input_or_reasoning_twice() {
        let totals = json!({"input_tokens":100,"cache_read_tokens":60,"cache_write_tokens":10,
            "output_tokens":50,"reasoning_tokens":20});
        assert_eq!(
            token_parts(&totals),
            Some([Some(30), Some(60), Some(10), Some(30), Some(20)])
        );
        let mut partial = totals.clone();
        partial["reasoning_tokens"] = Value::Null;
        assert_eq!(
            token_parts(&partial),
            Some([Some(30), Some(60), Some(10), Some(50), None])
        );
        partial["cache_write_tokens"] = json!(50);
        assert_eq!(token_parts(&partial), None);
    }

    #[test]
    fn ranking_keeps_top_tokens_and_retains_the_remainder_with_unknown_spend() {
        // Defensive: other/older hosts may send null for a model; this host only does so for origins.
        let models = json!([
            {"model":"a","totals":{"total_tokens":5,"spend":null}},
            {"model":"d","totals":{"total_tokens":40,"spend":0.2}},
            {"model":"b","totals":{"total_tokens":15,"spend":0.5}},
            {"model":"c","totals":{"total_tokens":40,"spend":0.3,"spend_estimated":true}}
        ]);
        let rows = ranked_usage(models.as_array().unwrap(), "model", 2);
        assert_eq!(
            rows.iter().map(|r| r.name).collect::<Vec<_>>(),
            [Some("c"), Some("d"), None]
        );
        assert_eq!(rows[0].spend, Some(0.3));
        assert!(rows[0].estimated);
        assert_eq!(rows[2].tokens, Some(20));
        assert_eq!(rows[2].spend, None);
        assert_eq!(scaled(20, 100), Some(0.2));
    }

    #[test]
    fn no_bar_for_zero_or_absent_totals() {
        assert_eq!(scaled(0, 0), None);
        assert_eq!(scaled(0, 100), None);
        assert_eq!(scaled(5, 0), None);
        assert_eq!(token_parts(&Value::Null), None);
    }

    #[test]
    fn usage_hides_stale_scopes_and_incomplete_activity_comparisons() {
        let mut s = state(json!({}), "usage");
        s.demo = false;
        let worker = crate::app::TestWorker::attach(&mut s);
        s.usage_report = json!({"period":"session","totals":{
            "total_tokens":20,"input_tokens":15,"cache_read_tokens":8,"cache_write_tokens":2,"output_tokens":5
        },"session_activity":{
            "api_duration_ms":1200,"api_duration_complete":true,
            "wall_duration_ms":1400,"wall_duration_complete":false,
            "lines_added":6,"lines_removed":0,"code_complete":true
        }});
        let mut runtime = runtime(s);
        assert!(runtime.find("usage-composition-bar").is_some());
        assert!(runtime.find("usage-activity-lines_added").is_some());
        for key in ["api_duration_ms", "wall_duration_ms", "lines_removed"] {
            assert!(runtime.find(&format!("usage-activity-{key}")).is_none());
        }
        click(&mut runtime, "segment2");
        assert_eq!(worker.take_request().1["scope"], "days_7");
        assert!(runtime.find("usage-awaiting-report").is_some());
        assert!(runtime.find("usage-composition-bar").is_none());
        assert!(runtime.find("usage-activity").is_none());
    }

    #[test]
    fn progress_fold_hides_descendants_and_restores_them() {
        let mut runtime = runtime(state(
            json!({"progress":{"nodes":[
            {"id":"child","parent":"root","title":"Child","state":"pending"},
            {"id":"root","title":"Root","state":"active"}]}}),
            "progress",
        ));
        assert!(runtime.find("progress-node-child").is_some());
        click(&mut runtime, "progress-node-root");
        assert!(runtime.state.expanded.contains("progress-fold:root"));
        assert!(runtime.find("progress-node-child").is_none());
        click(&mut runtime, "progress-node-root");
        assert!(runtime.find("progress-node-child").is_some());
    }

    #[test]
    fn activity_names_each_helper_and_what_it_does_with_numbers_behind_hover() {
        let mut s = state(
            json!({"activity":[
                {"id":"wait","kind":"child_wait","title":"Waiting for agents","elapsed_ms":640},
                {"id":"child-a","kind":"subagent","title":"agent 1","target":"Reviewing fields",
                 "elapsed_ms":840,"tokens":620,"cost":0.0018,"steps":3,
                 "last_sentence":"Checking interaction response fields."}],
             "children":[{"child_id":"child-a","name":"Schema review","session_id":"child",
                 "state":"running","title":"Review fields"}]}),
            "transcript",
        );
        s.fields
            .insert("ui:inspector_tab".into(), rune::TextEdit::new("activity"));
        let mut runtime = runtime(s);
        let drawn: Vec<String> = runtime
            .elements()
            .into_iter()
            .filter_map(|e| e.text)
            .collect();
        assert!(drawn.iter().any(|t| t == "Schema review"), "{drawn:?}");
        assert!(
            drawn
                .iter()
                .any(|t| t == "Checking interaction response fields."),
            "{drawn:?}"
        );
        for noise in [
            "Waiting for agents",
            "620",
            "$0.0",
            "3 steps",
            "Elapsed",
            "Not running",
        ] {
            assert!(
                !drawn.iter().any(|t| t.contains(noise)),
                "{noise}: {drawn:?}"
            );
        }
        assert!(!drawn.iter().any(|t| t == "Review"), "{drawn:?}");
        // Review, Retro and Plan never ran, so they are not activity.
        assert!(runtime.find("inspector-services").is_none());
        click(&mut runtime, "activity-child-a");
        assert_eq!(field(&runtime.state, "ui:detail_session"), "child");
    }

    #[test]
    fn cancellation_requires_a_second_explicit_confirmation() {
        let mut runtime = runtime(state(
            json!({"children":[{"child_id":"worker","session_id":"child",
            "name":"Worker","title":"Inspect","state":"running"}]}),
            "children",
        ));
        assert!(runtime.find("cancel-child:worker-confirm").is_none());
        click(&mut runtime, "cancel-child:worker-request");
        assert!(runtime.state.expanded.contains("cancel-child:worker"));
        assert!(runtime.find("cancel-child:worker-confirm").is_some());
        click(&mut runtime, "cancel-child:worker-dismiss");
        assert!(!runtime.state.expanded.contains("cancel-child:worker"));
        assert!(runtime.find("cancel-child:worker-confirm").is_none());
        assert!(runtime.state.error.is_none());
    }

    #[test]
    fn inspector_tabs_show_whole_labels_and_usage_reads_its_report() {
        let mut state = state(json!({}), "transcript");
        state.demo = false;
        let worker = crate::app::TestWorker::attach(&mut state);
        let mut runtime = runtime(state);
        // Every tab is either shown whole or reachable from More, never both.
        let hidden: Vec<&str> = TABS
            .iter()
            .map(|(id, _)| *id)
            .filter(|id| runtime.find(&format!("inspector-tab-{id}")).is_none())
            .collect();
        assert!(
            !hidden.is_empty(),
            "the default pane is narrower than all tabs"
        );
        assert_eq!(
            runtime.find("inspector-more-button").is_some(),
            !hidden.is_empty()
        );
        if let Some(item) = hidden.iter().position(|id| *id == "usage") {
            click(&mut runtime, "inspector-more-button");
            click(&mut runtime, &format!("inspector-more-item{item}"));
        } else {
            click(&mut runtime, "inspector-tab-usage");
        }
        assert!(runtime.find("inspector-tab-usage").is_some());
        assert!(!runtime.state.expanded.contains(MORE));
        assert_eq!(field(&runtime.state, "ui:inspector_tab"), "usage");
        let (method, params) = worker.take_request();
        assert_eq!(method, "_reirin/usage/get");
        assert_eq!(params["scope"], "session");
        assert!(runtime.find("usage-context").is_some());
        assert!(runtime.find("context-meter").is_none());
    }

    #[test]
    fn selected_child_block_detail_uses_owner_without_switching_active() {
        let mut state = state(json!({"blocks":[]}), "detail");
        state
            .selected
            .insert("ui:detail".into(), vec!["tool".into()]);
        state
            .selected
            .insert("ui:detail_owner".into(), vec!["child".into()]);
        state.sessions.entry("child".into()).or_default().snapshot = Some(json!({"blocks":[
            {"block_id":"tool","kind":"tool","title":"Inspect child","raw_input":"{}","output":"short","output_truncated":true}]}));
        state.view_data = json!({"output":"full output","raw_input":"{\"path\":\"file\"}","raw_result":"full result"});
        let runtime = runtime(state);
        assert!(runtime.find("detail-output").is_some());
        assert!(runtime.find("detail-raw_input").is_some());
        assert!(runtime.find("detail-raw_result").is_some());
        assert!(runtime.find("detail-copy-block").is_some());
        assert!(runtime.find("detail-copy-raw_input").is_some());
        assert_eq!(runtime.state.active.as_deref(), Some("parent"));
    }

    #[test]
    fn background_shows_start_only_for_known_timestamps() {
        let runtime = runtime(state(
            json!({"background":[
                {"turn_id":"null","state":"completed","started_at_ms":null},
                {"turn_id":"missing","state":"completed"},
                {"turn_id":"legacy","state":"completed","started_at_ms":0},
                {"turn_id":"known","state":"completed","started_at_ms":951_782_400_000_i64}
            ]}),
            "background",
        ));
        for id in ["null", "missing", "legacy", "known"] {
            assert!(runtime.find(&format!("background-open-{id}")).is_some());
        }
        let starts: Vec<_> = runtime
            .elements()
            .into_iter()
            .filter_map(|element| element.text)
            .filter(|text| text.starts_with("Started "))
            .collect();
        assert_eq!(starts, ["Started 2000-02-29 00:00:00 UTC"]);
    }

    #[test]
    fn utc_timestamp_keeps_remote_time_explicit() {
        assert_eq!(chrono_time(0).as_deref(), Some("1970-01-01 00:00:00 UTC"));
        assert_eq!(
            chrono_time(951_782_400_000).as_deref(),
            Some("2000-02-29 00:00:00 UTC")
        );
        assert_eq!(chrono_time(-1000), None);
    }
}
