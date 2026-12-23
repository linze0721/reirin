//! Session navigation: New session, one daemon-backed search, workspace sections and session
//! rows. Rows and workspace headers share one menu, opened from their hover `…` button or a
//! secondary press (right click, the Menu key or Shift+F10). Rename, delete and fork stay
//! pending until the daemon replies; a failure restores the row and shows the error inline.

use std::collections::BTreeMap;

use rune::{El, Icon, Key, PointerPress, TextEdit, Tx, col, edit_access, el, icon, row, text};
use rune_kit::shell::{Sidebar, SidebarSection};
use rune_kit::{Kit, Menu, MenuItem, TextInput, context_menu};
use serde_json::{Value, json};

use super::paper::{self, Button, IconButton, PillTone, Segmented, Size, Variant};
use super::shell::{
    MACHINE, MORE, PLUS, SLASH, SLIDERS, detach, open_dialog, picked, reveal_sidebar, str_of,
    title_of,
};
use crate::app::{Action, State};
use crate::theme::Paper;
use crate::theme::layout::HAIRLINE;

static STOP: Icon = Icon {
    name: "reirin-stop",
    view: 16.0,
    body: r#"<rect x="4.5" y="4.5" width="7" height="7" rx="1.5" stroke="currentColor" stroke-width="1.3" fill="none"/>"#,
};

/// The search field's text.
pub(crate) const SEARCH: &str = "sidebar:search";
/// Which row or header menu is open: `[target, x?, y?]`, a point for a secondary press.
const MENU: &str = "sidebar:menu";
/// Sessions with a rename, delete or fork the daemon has not answered yet.
pub(crate) const PENDING: &str = "sidebar:pending";
/// The search results the daemon returned for the current query, in its order.
pub(crate) const RESULTS: &str = "sidebar:results";
/// A session's rejected change, shown under its row: `sidebar:error:{id}`.
const ROW_ERROR: &str = "sidebar:error:";
/// How many results the sidebar asks for per search.
pub(crate) const SEARCH_LIMIT: u64 = 50;

fn last_component(path: &str) -> &str {
    path.trim_end_matches(['/', '\\'])
        .rsplit(['/', '\\'])
        .next()
        .filter(|n| !n.is_empty())
        .unwrap_or(path)
}

/// Section titles for workspace roots: the folder name, with its parent folders prepended
/// until it no longer collides with another root's title.
fn section_titles<'a>(roots: &[&'a str]) -> BTreeMap<&'a str, String> {
    let parts = |root: &'a str| -> Vec<&'a str> {
        root.trim_end_matches(['/', '\\'])
            .split(['/', '\\'])
            .filter(|p| !p.is_empty())
            .collect()
    };
    let title = |root: &'a str, depth: usize| {
        let parts = parts(root);
        let start = parts.len().saturating_sub(depth);
        if parts.is_empty() {
            root.to_owned()
        } else {
            parts[start..].join("/")
        }
    };
    let mut titles = BTreeMap::new();
    for &root in roots {
        let mut depth = 1;
        loop {
            let mine = title(root, depth);
            let collides = roots
                .iter()
                .any(|&other| other != root && title(other, depth) == mine);
            if !collides || depth >= parts(root).len() {
                titles.insert(root, mine);
                break;
            }
            depth += 1;
        }
    }
    titles
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as i64)
}

/// Compact relative time for a narrow sidebar; empty when the timestamp is unknown.
pub(crate) fn ago(s: &State, ms: i64) -> String {
    if ms <= 0 {
        return String::new();
    }
    let minutes = (now_ms() - ms).max(0) / 60_000;
    let n = |key: &str, v: i64| crate::i18n::trf(&s.locale, key, &[("n", &v.to_string())]);
    match minutes {
        0 => s.tr("time.just_now").to_owned(),
        m if m < 60 => n("time.minutes_short", m),
        m if m < 60 * 24 => n("time.hours_short", m / 60),
        m => n("time.days_short", m / (60 * 24)),
    }
}

fn toggle_flag(s: &mut State, key: &str, value: &str) {
    let list = s.selected.entry(key.to_owned()).or_default();
    match list.iter().position(|v| v == value) {
        Some(at) => {
            list.remove(at);
        }
        None => list.push(value.to_owned()),
    }
}

fn set_flag(s: &mut State, key: &str, value: &str, on: bool) {
    let list = s.selected.entry(key.to_owned()).or_default();
    let at = list.iter().position(|v| v == value);
    match (at, on) {
        (None, true) => list.push(value.to_owned()),
        (Some(at), false) => {
            list.remove(at);
        }
        _ => {}
    }
}

fn title_edit(s: &mut State) -> &mut TextEdit {
    s.fields
        .entry("session:title".into())
        .or_insert_with(|| TextEdit::new(""))
}

fn search_edit(s: &mut State) -> &mut TextEdit {
    s.fields
        .entry(SEARCH.into())
        .or_insert_with(|| TextEdit::new(""))
}

/// Shows the sidebar (a drawer on narrow windows) with its search field focused: where
/// saved sessions are found and resumed.
pub(crate) fn focus_search(s: &mut State) {
    s.explorer.files = false;
    reveal_sidebar(s);
    search_edit(s).focused = true;
}

pub(crate) fn start_rename(s: &mut State, id: &str) {
    s.explorer.files = false;
    reveal_sidebar(s);
    let title = title_of(s, id).to_owned();
    let edit = title_edit(s);
    edit.replace_text(title);
    let end = edit.text.len();
    edit.set_selection(0, end);
    edit.focused = true;
    s.selected.insert("ui:renaming".into(), vec![id.to_owned()]);
}

fn commit_rename(s: &mut State, tx: &mut Tx) {
    let Some(id) = s
        .selected
        .remove("ui:renaming")
        .and_then(|ids| ids.into_iter().next())
    else {
        return;
    };
    let title = title_edit(s).text.trim().to_owned();
    title_edit(s).focused = false;
    if title.is_empty() || title == title_of(s, &id) {
        return;
    }
    // The row keeps its title, marked pending, until the daemon's reply or summary event.
    begin_change(s, &id);
    s.dispatch(
        Action::Request {
            method: "_reirin/session/rename".into(),
            params: json!({ "session_id": id, "title": title }),
        },
        tx,
    );
}

/// Starts a search for `query` across every saved session's title, workspace and
/// conversation text, as the daemon indexes them; an empty query lists them all again.
fn search(s: &mut State, tx: &mut Tx) {
    let query = s
        .fields
        .get(SEARCH)
        .map_or("", |edit| edit.text.trim())
        .to_owned();
    if query.is_empty() {
        s.selected.remove(RESULTS);
        return;
    }
    s.dispatch(
        Action::Request {
            method: "_reirin/session/list".into(),
            params: json!({ "query": query, "limit": SEARCH_LIMIT }),
        },
        tx,
    );
}

/// Requests whose row stays pending until the daemon answers.
pub(crate) fn session_change(method: &str) -> bool {
    matches!(
        method,
        "_reirin/session/rename" | "_reirin/session/remove" | "_reirin/session/fork"
    )
}

/// Marks a session's row pending while a rename, delete or fork is with the daemon.
pub(crate) fn begin_change(s: &mut State, id: &str) {
    s.fields.remove(&format!("{ROW_ERROR}{id}"));
    set_flag(s, PENDING, id, true);
}

/// Ends a session's pending change. With `error`, the row keeps its last confirmed state and
/// shows why next to it; a rejected delete leaves the session in place.
pub(crate) fn settle_session_change(s: &mut State, session: Option<&str>, error: Option<String>) {
    let Some(id) = session else {
        return;
    };
    set_flag(s, PENDING, id, false);
    let key = format!("{ROW_ERROR}{id}");
    match error {
        Some(message) => {
            s.fields.insert(key, TextEdit::new(message));
        }
        None => {
            s.fields.remove(&key);
        }
    }
}

/// Keeps a search reply only while it answers the query still in the field, in the daemon's
/// ranking; its summaries also refresh the shared session store.
pub(crate) fn apply_results(s: &mut State, query: &str, value: &Value) {
    let current = s.fields.get(SEARCH).map_or("", |edit| edit.text.trim());
    if current.is_empty() || current != query.trim() {
        return;
    }
    let ids = value["sessions"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|v| v["session_id"].as_str().map(str::to_owned))
        .collect();
    s.selected.insert(RESULTS.into(), ids);
}

fn close_menu(s: &mut State) {
    s.selected.remove(MENU);
}

fn open_menu(s: &mut State, target: String, at: Option<PointerPress>) {
    let mut entry = vec![target];
    if let Some(at) = at {
        entry.extend([at.x.to_string(), at.y.to_string()]);
    }
    s.selected.insert(MENU.into(), entry);
}

/// The menu target that is open, with its secondary-press point when it opened there.
fn open_target(s: &State) -> Option<(&str, Option<PointerPress>)> {
    let entry = s.selected.get(MENU)?;
    let target = entry.first()?;
    let point = match (entry.get(1), entry.get(2)) {
        (Some(x), Some(y)) => Some(PointerPress {
            x: x.parse().ok()?,
            y: y.parse().ok()?,
        }),
        _ => None,
    };
    Some((target.as_str(), point))
}

fn new_session_in(s: &mut State, workspace: &str) {
    s.fields
        .entry("ui:workspace".into())
        .or_insert_with(|| TextEdit::new(""))
        .replace_text(workspace);
    open_dialog(s, vec!["new_session".into()]);
}

fn menu_button(k: &Kit, label: &str, open: bool, target: String, key: String) -> El {
    IconButton::new(&MORE)
        .variant(Variant::Quiet)
        .size(Size::Small)
        .label(label)
        .expanded(open)
        .on_press(move |s: &mut State| {
            if open_target(s).is_some_and(|(t, _)| t == target) {
                close_menu(s);
            } else {
                open_menu(s, target.clone(), None);
            }
        })
        .build(k)
        .key(key)
}

/// One menu for a row or header: under its `…` button, or at the secondary press.
fn attach_menu(
    s: &State,
    k: &Kit,
    target: &str,
    trigger: El,
    items: impl FnOnce() -> Vec<Option<MenuItem>>,
    layer: &mut Vec<El>,
) -> El {
    let key = format!("sidebar-menu-{target}");
    let open = open_target(s).filter(|(t, _)| *t == target);
    let Some((_, point)) = open else {
        return Menu::new(key).trigger(trigger).build(k, layer);
    };
    let mut menu = match point {
        Some(point) => context_menu(key, trigger, Some(point)),
        None => Menu::new(key).trigger(trigger).open(true),
    }
    .min_width(200.0)
    .on_close(close_menu);
    for item in items() {
        menu = match item {
            Some(item) => menu.item(item),
            None => menu.separator(),
        };
    }
    super::motion::menu(k, menu, layer)
}

fn item(label: &str, f: impl Fn(&mut State, &mut Tx) + 'static) -> MenuItem {
    MenuItem::new(label).on_select_tx(move |s: &mut State, tx: &mut Tx| {
        close_menu(s);
        f(s, tx);
    })
}

/// Rename, Fork, Branch history, Close tab when open, Delete: the same menu from the row's
/// `…` button and from a secondary press on the row.
fn session_menu_items(s: &State, id: &str) -> Vec<Option<MenuItem>> {
    let pending = picked(s, PENDING).iter().any(|p| p == id);
    let owned = |id: &str| id.to_owned();
    let (rename, fork, history, folders, close, remove) = (
        owned(id),
        owned(id),
        owned(id),
        owned(id),
        owned(id),
        owned(id),
    );
    let mut items = vec![
        Some(item(s.tr("session.rename"), move |s, _| start_rename(s, &rename)).disabled(pending)),
        Some(
            item(s.tr("session.fork"), move |s, tx| {
                begin_change(s, &fork);
                s.dispatch(
                    Action::Request {
                        method: "_reirin/session/fork".into(),
                        params: json!({ "session_id": fork }),
                    },
                    tx,
                );
            })
            .disabled(pending),
        ),
        Some(item(s.tr("session.branch_history"), move |s, tx| {
            open_history(s, &history, tx)
        })),
        Some(item(s.tr("folders.menu"), move |s, tx| {
            if s.active.as_deref() != Some(folders.as_str()) {
                s.dispatch(Action::Attach(folders.clone()), tx);
            }
            s.dispatch(Action::Surface("folders".into()), tx);
        })),
    ];
    if s.sessions.contains_key(id) {
        items.push(Some(item(s.tr("tabs.close"), move |s, tx| {
            detach(s, &close, tx)
        })));
    }
    items.push(None);
    items.push(Some(
        item(s.tr("session.delete"), move |s, _| {
            open_dialog(s, vec!["remove".into(), remove.clone()])
        })
        .danger(true)
        .disabled(pending),
    ));
    items
}

/// Opens a session's branch history, attaching it first when another one is active.
pub(crate) fn open_history(s: &mut State, id: &str, tx: &mut Tx) {
    if s.active.as_deref() != Some(id) {
        s.dispatch(Action::Attach(id.to_owned()), tx);
    }
    s.dispatch(Action::Surface("tree".into()), tx);
}

/// Absolute time for a tooltip: the host's UTC wall time.
pub(crate) fn absolute(s: &State, ms: i64) -> String {
    crate::views::inspector::chrono_time(ms)
        .map(|time| crate::i18n::trf(&s.locale, "session.updated", &[("time", &time)]))
        .unwrap_or_default()
}

fn session_row(
    s: &State,
    k: &'static Kit,
    p: Paper,
    id: &str,
    v: &Value,
    layer: &mut Vec<El>,
) -> El {
    let attention = v["attention"].as_u64().unwrap_or(0);
    let background = v["background_turns"].as_u64().unwrap_or(0);
    let updated = v["updated_at_ms"].as_i64().unwrap_or(0);
    let detail = ago(s, updated);
    let pending = picked(s, PENDING).iter().any(|p| p == id);
    let menu_open = open_target(s).is_some_and(|(t, _)| t == id);
    let active = s.active.as_deref() == Some(id);
    let work = if active {
        work_rows(s, k, p)
    } else {
        Vec::new()
    };
    let running = v["running"].as_bool().unwrap_or(false);
    let count_label =
        |key: &str, count: u64| crate::i18n::trf(&s.locale, key, &[("count", &count.to_string())]);
    let (status, mark, tone) = if pending {
        (
            s.tr("sidebar.saving").to_owned(),
            paper::status_dot(k, PillTone::Neutral),
            p.muted,
        )
    } else if attention > 0 {
        (
            count_label("sidebar.attention", attention),
            paper::status_dot(k, PillTone::Warning),
            p.warning,
        )
    } else if running {
        (
            s.tr("sidebar.running").to_owned(),
            paper::status_dot(k, PillTone::Accent),
            p.accent,
        )
    } else if background > 0 && work.is_empty() {
        (
            count_label("sidebar.background", background),
            paper::status_dot(k, PillTone::Accent),
            p.accent,
        )
    } else if let Some(count) = v["attached_clients"].as_u64().filter(|&n| n > 1) {
        (
            count_label("sidebar.attached", count),
            paper::status_dot(k, PillTone::Neutral),
            p.muted,
        )
    } else {
        (
            String::new(),
            el().size(6.0, 6.0).radius(3.0).border(HAIRLINE, p.muted),
            p.muted,
        )
    };
    let metadata = match (status.is_empty(), detail.is_empty()) {
        (_, true) => status,
        (true, false) => detail,
        (false, false) => format!("{status} · {detail}"),
    };
    let title = title_of(s, id);
    // Rune truncates after shaping and measures the ellipsis with the active fallback
    // font. Give CJK a full 20-point title line and do not budget width in characters.
    let font = if active { k.ty.ui_medium } else { k.ty.ui };
    let renaming = picked(s, "ui:renaming").first().map(String::as_str) == Some(id);
    let label = if renaming {
        let blank = TextEdit::new("");
        let edit = s.fields.get("session:title").unwrap_or(&blank);
        let input = TextInput::new(edit)
            .label(s.tr("session.rename"))
            .text_style(font)
            .height(24.0)
            .width(None)
            .on_edit(edit_access(title_edit))
            .on_submit(commit_rename)
            .on_key(|s: &mut State, ev, _| {
                if ev.key != Key::Escape {
                    return false;
                }
                s.selected.remove("ui:renaming");
                title_edit(s).focused = false;
                true
            });
        paper::text_field(k, edit.focused, input)
            .key("rename")
            .focus_selected(true)
            .focus_return("sidebar-list")
            .grow(1.0)
            .shrink()
    } else {
        text(title)
            .key("label")
            .font(font)
            .color(p.text)
            .truncate()
            .grow(1.0)
            .shrink()
            .a11y_hidden()
    };
    let copy = col()
        .key("lines")
        .grow(1.0)
        .shrink()
        .min_w(0.0)
        .child(
            row()
                .key("line1")
                .w_full()
                .gap(6.0)
                .center_y()
                .child(
                    row()
                        .key("avatar")
                        .size(16.0, 16.0)
                        .center()
                        .child(mark)
                        .a11y_hidden(),
                )
                .child(label),
        )
        .child(
            row().key("line2").w_full().pl(22.0).child(
                text(&metadata)
                    .key("subtitle")
                    .font(k.ty.small)
                    .color(tone)
                    .truncate()
                    .w_full()
                    .a11y_hidden(),
            ),
        );
    let mut content = row().w_full().min_w(0.0).gap(6.0).center_y().child(copy);
    if !renaming {
        // The same menu is available from the focused row with Menu or Shift+F10.
        content = content.child(
            menu_button(
                k,
                s.tr("sidebar.session_actions"),
                menu_open,
                id.to_owned(),
                format!("session-menu-{id}"),
            )
            .focusable(false)
            .group_opacity(if menu_open { 1.0 } else { 0.0 }, 1.0),
        );
    }
    let mut built = paper::list_row(k, active, content)
        .key(format!("session-{id}"))
        .label(if metadata.is_empty() {
            title.to_owned()
        } else {
            format!("{title}, {metadata}")
        })
        .focusable(!renaming)
        .focus_selected(active && !renaming)
        .hover_group();
    if !renaming {
        let attach = id.to_owned();
        let rename = id.to_owned();
        built = built
            .on_press_tx(move |s: &mut State, tx| s.dispatch(Action::Attach(attach.clone()), tx))
            .on_double_press(move |s: &mut State| start_rename(s, &rename));
    }
    built = built.role("listitem");
    let help = if updated > 0 {
        format!("{title}\n{}", absolute(s, updated))
    } else {
        title.to_owned()
    };
    built = built.help(help);
    let target = id.to_owned();
    built = built.on_secondary_press(move |s: &mut State, at: PointerPress, _: &mut Tx| {
        open_menu(s, target.clone(), Some(at))
    });
    let session = id.to_owned();
    let row = attach_menu(
        s,
        k,
        id,
        built,
        move || session_menu_items(s, &session),
        layer,
    );
    let mut group = col().key(format!("session-group-{id}")).w_full().child(row);
    if let Some(error) = s.fields.get(&format!("{ROW_ERROR}{id}")) {
        group = group.child(row_error(s, k, p, id, &error.text));
    }
    group.children(work)
}

/// Why the daemon rejected this row's last change, under the row, until dismissed.
fn row_error(s: &State, k: &Kit, p: Paper, id: &str, message: &str) -> El {
    let key = format!("{ROW_ERROR}{id}");
    row()
        .key(format!("session-error-{id}"))
        .role("alert")
        .label(message)
        .w_full()
        .pl(8.0)
        .pr(2.0)
        .py(2.0)
        .gap(4.0)
        .center_y()
        .child(
            text(message.to_owned())
                .font(k.ty.small)
                .color(p.error)
                .wrap()
                .grow(1.0)
                .shrink()
                .a11y_hidden(),
        )
        .child(
            IconButton::new(k.glyph.close)
                .variant(Variant::Quiet)
                .size(Size::Mini)
                .label(s.tr("common.dismiss"))
                .on_press(move |s: &mut State| {
                    s.fields.remove(&key);
                })
                .build(k)
                .key(format!("session-error-dismiss-{id}")),
        )
}

/// The active session's running children and background turns under its row: the row opens
/// the work, and a stop button asks before cancelling it.
fn work_rows(s: &State, k: &'static Kit, p: Paper) -> Vec<El> {
    let snapshot = s.snapshot();
    let mut rows = Vec::new();
    let live = |state: &str| {
        matches!(
            state,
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
    };
    for child in snapshot["children"].as_array().into_iter().flatten() {
        let state = str_of(&child["state"]);
        if !live(state) {
            continue;
        }
        let id = str_of(&child["child_id"]).to_owned();
        // An unnamed helper reads as its task, never its id.
        let title = [&child["name"], &child["title"]]
            .into_iter()
            .filter_map(Value::as_str)
            .find(|value| !value.trim().is_empty() && *value != id)
            .unwrap_or(s.tr("transcript.subagent"))
            .to_owned();
        let session = str_of(&child["session_id"]).to_owned();
        rows.push(work_row(
            s,
            k,
            p,
            WorkRow {
                key: format!("child-{id}"),
                title,
                kind: s.tr("inspector.children"),
                open: Action::OpenChild(session),
                stop: ("_reirin/child/cancel", "child_id", id),
            },
        ));
    }
    for turn in snapshot["background"].as_array().into_iter().flatten() {
        let state = str_of(&turn["state"]);
        if !live(state) {
            continue;
        }
        let id = str_of(&turn["turn_id"]).to_owned();
        let title = turn["title"].as_str().unwrap_or(&id).to_owned();
        rows.push(work_row(
            s,
            k,
            p,
            WorkRow {
                key: format!("background-{id}"),
                title,
                kind: s.tr("inspector.background"),
                open: Action::OpenBackground(turn["turn_id"].clone()),
                stop: ("_reirin/turn/cancel_background", "turn_id", id),
            },
        ));
    }
    rows
}

struct WorkRow<'a> {
    key: String,
    title: String,
    kind: &'a str,
    open: Action,
    stop: (&'static str, &'static str, String),
}

fn work_row(s: &State, k: &'static Kit, p: Paper, w: WorkRow<'_>) -> El {
    let confirm_key = format!("sidebar-stop:{}", w.key);
    let line = row().w_full().min_w(0.0).pl(16.0).gap(6.0).center_y();
    if s.expanded.contains(&confirm_key) {
        let (method, param, id) = w.stop;
        let yes_key = confirm_key.clone();
        let no_key = confirm_key.clone();
        return paper::inline_confirm(
            k,
            PillTone::Danger,
            text(s.tr("inspector.confirm_cancel"))
                .font(k.ty.small)
                .color(p.secondary)
                .wrap(),
            Button::new(s.tr("inspector.stop"))
                .variant(Variant::Destructive)
                .size(Size::Mini)
                .key(format!("work-stop-yes-{}", w.key))
                .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                    s.expanded.remove(&yes_key);
                    s.dispatch(
                        Action::Request {
                            method: method.into(),
                            params: json!({ "session_id": s.active, (param): id }),
                        },
                        tx,
                    );
                }),
            Button::new(s.tr("common.cancel"))
                .variant(Variant::Quiet)
                .size(Size::Mini)
                .key(format!("work-stop-no-{}", w.key))
                .on_press(move |s: &mut State| {
                    s.expanded.remove(&no_key);
                }),
        )
        .key(format!("work-{}", w.key))
        .role("group")
        .label(s.tr("inspector.confirm_cancel"));
    }
    let open = w.open;
    let stop_label = s.tr("inspector.stop");
    let stop = IconButton::new(&STOP)
        .variant(Variant::Quiet)
        .size(Size::Mini)
        .label(stop_label)
        .help(stop_label)
        .on_press(move |s: &mut State| {
            s.expanded.insert(confirm_key.clone());
        })
        .build(k)
        .key(format!("work-stop-{}", w.key));
    let label = format!("{}: {}", w.kind, w.title);
    paper::list_row(
        k,
        false,
        line.child(paper::status_dot(k, PillTone::Accent))
            .child(
                text(w.title)
                    .font(k.ty.small)
                    .color(p.secondary)
                    .truncate()
                    .grow(1.0)
                    .shrink()
                    .a11y_hidden(),
            )
            .child(stop),
    )
    .key(format!("work-{}", w.key))
    .role("button")
    .label(label)
    .focusable(true)
    .on_press_tx(move |s: &mut State, tx: &mut Tx| s.dispatch(open.clone(), tx))
}

/// A workspace header's menu: New session here, Choose another folder, and the full path.
fn workspace_menu_items(s: &State, workspace: &str) -> Vec<Option<MenuItem>> {
    let here = workspace.to_owned();
    let path = workspace.to_owned();
    let collapse = format!("ws:{workspace}");
    let collapsed = picked(s, "ui:collapsed").contains(&collapse);
    vec![
        Some(item(s.tr("sidebar.new_session_here"), move |s, _| {
            new_session_in(s, &here)
        })),
        Some(item(
            s.tr(if collapsed {
                "sidebar.expand_section"
            } else {
                "sidebar.collapse_section"
            }),
            move |s, _| toggle_flag(s, "ui:collapsed", &collapse),
        )),
        None,
        Some(
            item(s.tr("sidebar.copy_path"), move |_, tx| {
                tx.copy(path.clone())
            })
            .description(workspace.to_owned()),
        ),
    ]
}

fn search_field(s: &State, k: &'static Kit) -> El {
    let blank = TextEdit::new("");
    let edit = s.fields.get(SEARCH).unwrap_or(&blank);
    // Rune-kit's own clear button is named "Clear" in every language; this one is localized.
    let clear = (!edit.text.is_empty()).then(|| {
        IconButton::new(k.glyph.clear)
            .variant(Variant::Quiet)
            .size(Size::Small)
            .label(s.tr("sidebar.clear_search"))
            .on_press(|s: &mut State| {
                search_edit(s).clear();
                s.selected.remove(RESULTS);
            })
            .build(k)
            .key("sidebar-search-clear")
    });
    let mut input = TextInput::new(edit)
        .placeholder(s.tr("sidebar.search"))
        .label(s.tr("sidebar.search"))
        .height(28.0)
        .text_style(k.ty.ui_compact)
        .width(None)
        .on_edit(edit_access(search_edit))
        .on_change(search);
    if let Some(clear) = clear {
        input = input.trailing(clear);
    }
    paper::search_field(k, edit.focused, input).key("sidebar-search")
}

/// The sessions to show, by workspace root: every top-level saved session, or the daemon's
/// search results while a query is set.
fn visible(s: &State, searching: bool) -> Vec<(&str, &Value)> {
    if searching {
        return picked(s, RESULTS)
            .iter()
            .filter_map(|id| Some((id.as_str(), s.daemon.sessions.get(id)?)))
            .collect();
    }
    s.daemon
        .sessions
        .iter()
        .filter(|(_, v)| v.get("parent_session_id").is_none_or(Value::is_null))
        .map(|(id, v)| (id.as_str(), v))
        .collect()
}

fn empty_sidebar(s: &State, k: &'static Kit, p: Paper, searching: bool) -> El {
    let mut body = col()
        .key("sidebar-empty")
        .w_full()
        .px(8.0)
        .py(12.0)
        .gap(8.0)
        .child(
            text(s.tr(if searching {
                "sidebar.no_matches"
            } else {
                "sidebar.no_sessions"
            }))
            .font(k.ty.ui_compact)
            .color(p.secondary)
            .wrap(),
        );
    if searching {
        return body.child(
            Button::new(s.tr("sidebar.clear_search"))
                .variant(Variant::Quiet)
                .size(Size::Small)
                .on_press(|s: &mut State| {
                    search_edit(s).clear();
                    s.selected.remove(RESULTS);
                })
                .build(k)
                .key("sidebar-empty-clear"),
        );
    }
    body = body.child(
        text(s.tr("sidebar.empty_hint"))
            .font(k.ty.small)
            .color(p.muted)
            .wrap(),
    );
    let mut actions = row().gap(6.0).flex_wrap();
    if !crate::interactions::remote_window() {
        actions = actions.child(
            Button::new(s.tr("workspace.choose"))
                .variant(Variant::Primary)
                .size(Size::Small)
                .on_press_tx(|_: &mut State, tx: &mut Tx| {
                    tx.open_folder(
                        rune::FileDialogOptions::default(),
                        |s: &mut State, result, _: &mut Tx| match result {
                            Ok(Some(folder)) => new_session_in(s, &folder.to_string_lossy()),
                            Ok(None) => {}
                            Err(error) => s.error = Some(error.0),
                        },
                    )
                })
                .build(k)
                .key("sidebar-empty-choose"),
        );
    }
    actions = actions.child(
        Button::new(s.tr("session.new"))
            .variant(Variant::Quiet)
            .size(Size::Small)
            .on_press(|s: &mut State| open_dialog(s, vec!["new_session".into()]))
            .build(k)
            .key("sidebar-empty-new"),
    );
    body.child(actions)
}

fn mode_switch(s: &State, k: &Kit) -> El {
    let labels = [s.tr("sidebar.conversations"), s.tr("explorer.files")];
    // English "Conversations" is the long word; it takes the larger share.
    let weights: &[f32] = if s.locale == "en" { &[1.8, 1.0] } else { &[] };
    Segmented::new(&labels, Some(usize::from(s.explorer.files)))
        .size(Size::Small)
        .label(s.tr("menu.view"))
        .fill(weights)
        .on_pick(|s: &mut State, index, _: &mut Tx| {
            s.explorer.files = index == 1;
            close_menu(s);
        })
        .build(k)
        .key("sidebar-modes")
}

pub(super) fn render(s: &State, k: &'static Kit, p: Paper, layer: &mut Vec<El>) -> El {
    let sb = Sidebar::new()
        .inset(10.0)
        .header_gap(4.0)
        .header_padding(0.0, 6.0)
        .header(mode_switch(s, k));
    let sb = if s.explorer.files {
        super::explorer::populate(s, sb.label(s.tr("explorer.files")), k, p)
    } else {
        conversations(s, sb.label(s.tr("sidebar.conversations")), k, p, layer)
    };
    sb.footer(footer(s, k, p, layer)).build(k)
}

fn conversations(
    s: &State,
    sb: Sidebar,
    k: &'static Kit,
    p: Paper,
    layer: &mut Vec<El>,
) -> Sidebar {
    let searching = s
        .fields
        .get(SEARCH)
        .is_some_and(|edit| !edit.text.trim().is_empty());
    let new_session = Button::new(s.tr("sidebar.new_session"))
        .variant(Variant::Quiet)
        .size(Size::Small)
        .icon(&PLUS)
        .shortcut(if cfg!(target_os = "macos") {
            "⌘N"
        } else {
            "Ctrl+N"
        })
        .on_press(|s: &mut State| open_dialog(s, vec!["new_session".into()]))
        .build(k)
        .key("sidebar-new-session")
        .w_full()
        .justify_start();

    let mut sb = sb
        .row_gap(4.0)
        .header(new_session)
        .header(search_field(s, k));

    // Workspaces, most recently active first, each with its sessions newest first. Search
    // results keep the daemon's ranking within each workspace.
    let mut groups: Vec<(&str, Vec<(&str, &Value)>)> = Vec::new();
    for (id, v) in visible(s, searching) {
        let root = str_of(&v["workspace_root"]);
        match groups.iter_mut().find(|(r, _)| *r == root) {
            Some((_, list)) => list.push((id, v)),
            None => groups.push((root, vec![(id, v)])),
        }
    }
    let newest = |v: &Value| v["updated_at_ms"].as_i64().unwrap_or(0);
    if !searching {
        for (_, list) in &mut groups {
            list.sort_by_key(|(_, v)| std::cmp::Reverse(newest(v)));
        }
        groups.sort_by_key(|(_, list)| {
            std::cmp::Reverse(list.iter().map(|(_, v)| newest(v)).max().unwrap_or(0))
        });
    }
    if groups.is_empty() {
        sb = sb.child(empty_sidebar(s, k, p, searching));
    }
    let roots: Vec<&str> = groups.iter().map(|(root, _)| *root).collect();
    let titles = section_titles(&roots);
    for (workspace, list) in groups {
        let collapse_key = format!("ws:{workspace}");
        let target = format!("ws:{workspace}");
        let menu_open = open_target(s).is_some_and(|(t, _)| t == target);
        let ws = workspace.to_owned();
        let add = IconButton::new(&PLUS)
            .variant(Variant::Quiet)
            .size(Size::Small)
            .label(s.tr("sidebar.new_session_here"))
            .on_press(move |s: &mut State| new_session_in(s, &ws))
            .build(k)
            .key(format!("workspace-new-{workspace}"))
            .group_opacity(0.0, 1.0);
        let more = menu_button(
            k,
            s.tr("sidebar.workspace_actions"),
            menu_open,
            target.clone(),
            format!("workspace-menu-{workspace}"),
        )
        .group_opacity(if menu_open { 1.0 } else { 0.0 }, 1.0);
        let ws = workspace.to_owned();
        let more = attach_menu(
            s,
            k,
            &target,
            more,
            move || workspace_menu_items(s, &ws),
            layer,
        );
        let toggle = collapse_key.clone();
        let title = if workspace.is_empty() {
            s.tr("sidebar.workspaces").to_owned()
        } else {
            titles
                .get(workspace)
                .cloned()
                .unwrap_or_else(|| last_component(workspace).to_owned())
        };
        let rows: Vec<El> = list
            .into_iter()
            .map(|(id, v)| session_row(s, k, p, id, v, layer))
            .collect();
        let section = SidebarSection::new(title)
            .key(format!("workspace-{workspace}"))
            .collapsed(!searching && picked(s, "ui:collapsed").contains(&collapse_key))
            .on_toggle(move |s: &mut State, _: &mut Tx| toggle_flag(s, "ui:collapsed", &toggle))
            .action(row().gap(2.0).center_y().child(add).child(more))
            .rows(rows);
        sb = sb.child(section.build(k).hover_group().help(workspace.to_owned()));
    }

    sb
}

fn footer(s: &State, k: &'static Kit, p: Paper, layer: &mut Vec<El>) -> El {
    col()
        .w_full()
        .gap(2.0)
        .children(super::update::sidebar_row(s, k, p, layer))
        .children(machine_footer(s, k, p))
        .child(
            Button::new(s.tr("menu.command_palette"))
                .variant(Variant::Quiet)
                .size(Size::Mini)
                .icon(&SLASH)
                .selected(s.palette.is_some())
                .on_press_tx(|s: &mut State, tx: &mut Tx| super::palette::open(s, tx, false))
                .build(k)
                .key("sidebar-commands")
                .w_full()
                .justify_start(),
        )
        .child(
            Button::new(s.tr("whiteboard.title"))
                .variant(Variant::Quiet)
                .size(Size::Mini)
                .icon(&super::whiteboard::BOARD_ICON)
                .selected(s.surface == "whiteboard")
                .on_press_tx(|s: &mut State, tx: &mut Tx| {
                    s.dispatch(Action::Surface("whiteboard".into()), tx)
                })
                .build(k)
                .key("sidebar-whiteboard")
                .w_full()
                .justify_start(),
        )
        .child(
            Button::new(s.tr("settings.title"))
                .variant(Variant::Quiet)
                .size(Size::Mini)
                .icon(&SLIDERS)
                .selected(s.surface == "settings")
                .on_press_tx(|s: &mut State, tx: &mut Tx| {
                    s.dispatch(Action::Surface("settings".into()), tx)
                })
                .build(k)
                .key("sidebar-settings")
                .w_full()
                .justify_start(),
        )
}

/// The account's machines as the Remote page lists them (online first), above the Remote
/// page's entry. An online machine connects on click; this machine and offline ones open the
/// Remote page. The separate "This machine" entry shows only while the list has no row of
/// its own for this machine on screen.
fn machine_footer(s: &State, k: &Kit, p: Paper) -> impl Iterator<Item = El> {
    let open_remote = |s: &mut State, tx: &mut Tx| s.dispatch(Action::Surface("remote".into()), tx);
    // Why this machine is unreachable from the account, in place of its presence.
    let access = match s.remote["access_state"].as_str() {
        Some("forgotten") => Some(s.tr("sidebar.removed")),
        Some("disabled") => Some(s.tr("sidebar.remote_off")),
        Some("signed_out") => Some(s.tr("sidebar.signed_out")),
        _ => None,
    };
    let presence = access.unwrap_or_else(|| {
        s.tr(if s.connected {
            "sidebar.online"
        } else {
            "sidebar.offline"
        })
    });
    let local = paper::list_row(
        k,
        s.surface == "remote",
        row()
            .w_full()
            .gap(6.0)
            .center_y()
            .child(icon(&MACHINE, 14.0).color(p.muted).a11y_hidden())
            .child(
                text(s.tr("sidebar.this_machine"))
                    .font(k.ty.ui_compact)
                    .color(p.text)
                    .truncate()
                    .grow(1.0)
                    .min_w(0.0),
            )
            .child(text(presence).font(k.ty.small).color(p.muted)),
    )
    .key("machine-local")
    .label(format!("{}, {presence}", s.tr("sidebar.this_machine")))
    .role("button")
    .focusable(true)
    .on_press_tx(open_remote);
    // The daemon refuses to connect out from a machine missing from its own account list.
    let enrolled = s.daemon.machines.iter().any(|m| m["this_machine"] == true);
    let others = s.daemon.machines.iter().any(|m| m["this_machine"] != true);
    let collapsed = picked(s, "ui:collapsed").iter().any(|v| v == "machines");
    let listed = others.then(|| {
        let machines = SidebarSection::new(s.tr("sidebar.machines"))
            .key("sidebar-machines")
            .collapsed(collapsed)
            .on_toggle(|s: &mut State, _: &mut Tx| toggle_flag(s, "ui:collapsed", "machines"))
            .rows(s.daemon.machines.iter().map(|m| {
                let id = str_of(&m["machine_id"]).to_owned();
                let name = str_of(&m["name"]);
                let online = m["online"].as_bool().unwrap_or(false);
                let this = m["this_machine"] == true;
                let presence = match access.filter(|_| this) {
                    Some(access) => access,
                    None if online => s.tr("sidebar.online"),
                    None => s.tr("sidebar.offline"),
                };
                // Online is a filled dot; offline a hollow ring on a dimmed row, as on the
                // Remote page, so the two differ by shape and not only by hue.
                let dot = if online {
                    paper::status_dot(k, PillTone::Success)
                } else {
                    el().size(6.0, 6.0)
                        .radius(3.0)
                        .border(HAIRLINE, p.muted)
                        .a11y_hidden()
                };
                let selected = this && s.surface == "remote";
                let row = paper::list_row(
                    k,
                    selected,
                    row()
                        .w_full()
                        .gap(6.0)
                        .center_y()
                        .child(icon(&MACHINE, 14.0).color(p.muted).a11y_hidden())
                        .child(
                            text(name)
                                .font(k.ty.ui_compact)
                                .color(p.text)
                                .truncate()
                                .grow(1.0)
                                .min_w(0.0),
                        )
                        .child(dot),
                )
                .role("listitem")
                .focusable(true)
                .focus_selected(selected);
                let row = if online && !this && enrolled {
                    let connect = id.clone();
                    row.on_press_tx(move |s: &mut State, tx: &mut Tx| {
                        s.dispatch(
                            Action::Request {
                                method: "_reirin/remote/connect".into(),
                                params: json!({ "machine_id": connect }),
                            },
                            tx,
                        )
                    })
                } else {
                    row.on_press_tx(open_remote)
                };
                let label = if this {
                    format!("{name}, {}, {presence}", s.tr("sidebar.this_machine"))
                } else {
                    format!("{name}, {presence}")
                };
                // Put the local marker and presence in the tooltip and accessible name
                // instead of squeezing the machine name into what space is left.
                let built = row
                    .key(format!("machine-{id}"))
                    .help(label.clone())
                    .label(label);
                if online || selected {
                    built
                } else {
                    built.opacity(0.6)
                }
            }));
        col()
            .key("sidebar-machines-scroll")
            .w_full()
            .max_h(128.0)
            .min_h(0.0)
            .scroll(rune::ScrollSpec {
                stick_bottom: false,
            })
            .child(machines.build(k))
    });
    let entry = (!others || !enrolled || collapsed).then_some(local);
    listed.into_iter().chain(entry)
}

/// Demo scenes for `--demo-view sidebar-*`, driven through the same handlers a user would.
pub(crate) fn demo(s: &mut State, scene: &str, session: &str, tx: &mut Tx) -> Result<(), String> {
    match scene {
        "conversations" => demo_conversations(s, session),
        "files" | "files-filtered" => {
            super::explorer::demo(s, session, scene == "files-filtered");
        }
        "menu" => open_menu(s, session.to_owned(), None),
        "workspace-menu" => {
            let root = s.daemon.sessions[session]["workspace_root"]
                .as_str()
                .unwrap_or("")
                .to_owned();
            open_menu(s, format!("ws:{root}"), None);
        }
        "rename" => start_rename(s, session),
        "search" => {
            search_edit(s).replace_text("replay");
            search(s, tx);
        }
        "empty" => s.daemon.sessions.clear(),
        // The fixture account's machines in the footer: online first, this machine marked.
        "machines" => {
            if !s.daemon.machines.iter().any(|m| m["this_machine"] != true) {
                return Err("the fixture account has no other machine".into());
            }
        }
        // A delete the daemon refused while the session was busy, through the reply path.
        "error" => {
            begin_change(s, session);
            let message = s.tr("sidebar.demo_busy").to_owned();
            settle_session_change(s, Some(session), Some(message));
        }
        _ => return Err(format!("unknown sidebar demo {scene}")),
    }
    Ok(())
}

fn demo_conversations(s: &mut State, session: &str) {
    let root = s.snapshot()["session"]["workspace_root"].clone();
    let now = now_ms();
    if let Some(summary) = s.daemon.sessions.get_mut(session) {
        summary["running"] = json!(true);
        summary["attention"] = json!(0);
        summary["updated_at_ms"] = json!(now - 120_000);
    }
    let titles = match s.locale.as_str() {
        "zh" => [
            "继续之前确认权限并核对回放机制的边界情况",
            "整理桌面应用工作区的导航和文件索引",
            "发布说明草稿",
        ],
        "ja" => [
            "再開前に権限を確認して再生処理の境界条件を検証する",
            "デスクトップの作業領域とファイル索引を整理する",
            "リリースノートの下書き",
        ],
        _ => [
            "Confirm access before replaying the archived turn",
            "Review workspace navigation and file indexing",
            "Draft release notes",
        ],
    };
    let rows = [
        ("sidebar-demo-attention", titles[0], 9, 2, root.clone()),
        ("sidebar-demo-idle", titles[1], 75, 0, root),
        (
            "sidebar-demo-notes",
            titles[2],
            24 * 60 * 2,
            0,
            json!("/home/alex/projects/notes"),
        ),
    ];
    for (id, title, minutes, attention, workspace) in rows {
        s.daemon.sessions.insert(
            id.into(),
            json!({
                "session_id": id, "title": title, "running": false, "attention": attention,
                "updated_at_ms": now - minutes * 60_000, "workspace_root": workspace,
            }),
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn colliding_basenames_take_their_parent_folders() {
        let titles = section_titles(&[
            "/home/alex/sites/docs",
            "/home/alex/clients/acme/docs",
            "/home/alex/projects/reirin",
        ]);
        assert_eq!(titles["/home/alex/sites/docs"], "sites/docs");
        assert_eq!(titles["/home/alex/clients/acme/docs"], "acme/docs");
        assert_eq!(titles["/home/alex/projects/reirin"], "reirin");
    }

    #[test]
    fn an_unnamed_running_helper_reads_as_its_task_never_its_id() {
        let mut state = State::default();
        crate::fixtures::load(&mut state, "transcript", "en", false).unwrap();
        state.prepare_fields();
        // As a real daemon projects a subagent launched without a name.
        state
            .sessions
            .get_mut(state.active.as_deref().unwrap())
            .unwrap()
            .snapshot
            .as_mut()
            .unwrap()["children"] = json!([{"child_id":"caDMu_jmCmx5","name":null,
            "session_id":"caDMu_jmCmx5","state":"running",
            "title":"Check that README.md describes notes.ts accurately."}]);
        let mut rt = rune::Runtime::new(
            state,
            crate::views::view,
            (1440.0, 940.0),
            rune::Env::new(false, 1.0),
        );
        rt.frame(1.0 / 60.0);
        let drawn: Vec<String> = rt.elements().into_iter().filter_map(|e| e.text).collect();
        assert!(
            !drawn.iter().any(|t| t.contains("caDMu_jmCmx5")),
            "{drawn:?}"
        );
        assert!(
            drawn
                .iter()
                .any(|t| t == "Check that README.md describes notes.ts accurately."),
            "{drawn:?}"
        );
    }
}
