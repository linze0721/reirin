//! Pending interactions (protocol section 7) as cards with real controls. Every answer goes
//! through `Action::Respond` or `Action::CancelInteraction`; text lives in `State::fields`
//! (`{interaction_id}:{field}`) and picks in `State::selected` (`{interaction_id}:{question}`).
//! Turn-scoped interactions (what the running turn asks) queue above the composer; app-scoped
//! ones (what a command, a settings action or the host asked) open as a window dialog and
//! never enter the conversation.

use reirin_protocol::{
    DesktopAccess, FileChangePreview, FileLineOp, FormAction, FormActionRole, PermissionFile,
    PermissionFileIntent, PermissionFileKind, PermissionFileScopeKind, PermissionPresentation,
    PermissionPresentationV1,
};
use rune::{Color, El, FileDialogOptions, ScrollSpec, TextEdit, Tx, col, el, row, text};
use rune_kit::{Checkbox, Kit, RadioItem, Switch, TextInput};
use serde_json::{Map, Value, json};

use crate::app::{Action, FileReviewState, State};
use crate::theme::{self, Paper, layout};
use crate::views::motion;
use crate::views::paper::{self, Button, CardTone, IconButton, PillTone, Size, Variant};

/// The turn-scoped pending interactions of the active session as an attention queue: one
/// focused card, the others as one-line rows that focus on click. `None` when nothing waits.
pub fn view(s: &State, k: &'static Kit, p: Paper) -> Option<El> {
    let list: Vec<&Value> = s.snapshot()["interactions"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|it| !app_scoped(it))
        .collect();
    if list.is_empty() {
        return None;
    }
    let first_permission = list
        .iter()
        .find(|i| i["kind"] == "permission")
        .map(|i| str_of(&i["interaction_id"]));
    let focused = focused_index(s, &list);
    let mut queue = col()
        .key("interactions-list")
        .w_full()
        .gap(6.0)
        .px(1.0)
        .pt(2.0)
        .pb(10.0);
    if list.len() > 1 {
        queue = queue.child(
            caption(
                k,
                p,
                crate::i18n::trf(
                    &s.locale,
                    "interaction.queue",
                    &[("count", &list.len().to_string())],
                ),
            )
            .key("interactions-queue")
            .role("heading"),
        );
    }
    for (index, it) in list.iter().copied().enumerate() {
        queue = queue.child(if index == focused {
            card(s, k, p, it, first_permission)
        } else {
            waiting_row(s, k, p, it)
        });
    }
    // Newest last, as the transcript is: the viewport follows its end, so an interaction that
    // opens below others shows beside the composer instead of under the dock's fold.
    Some(
        col()
            .key("interactions")
            .w_full()
            .max_w(layout::READING_WIDTH)
            .self_center()
            .max_h(460.0)
            .shrink()
            .min_h(0.0)
            .scroll(ScrollSpec { stick_bottom: true })
            .child(queue),
    )
}
/// Whether `it` was raised by a user command, a settings action or the host rather than by
/// the running turn (`scope:"app"`). Those never render in the transcript or the composer.
pub(crate) fn app_scoped(it: &Value) -> bool {
    it["scope"] == "app"
}

/// The selected key holding the interaction the user brought forward.
pub(crate) const FOCUS: &str = "ui:interaction_focus";

/// The card shown in full: the one the user focused while it is still pending, else the
/// oldest, which is the one the agent is blocked on longest.
fn focused_index(s: &State, list: &[&Value]) -> usize {
    s.selected
        .get(FOCUS)
        .and_then(|ids| ids.first())
        .and_then(|id| list.iter().position(|i| i["interaction_id"] == id.as_str()))
        .unwrap_or(0)
}

/// A waiting interaction summarized to one row: what kind, its title and where it came from.
fn waiting_row(s: &State, k: &Kit, p: Paper, it: &Value) -> El {
    let id = str_of(&it["interaction_id"]).to_owned();
    let title = str_of(&it["title"]);
    let label = format!("{} · {title}", kind_label(s, str_of(&it["kind"])));
    let content = row()
        .w_full()
        .gap(10.0)
        .center_y()
        .child(paper::status_dot(k, PillTone::Accent))
        .child(
            text(&label)
                .font(k.ty.ui)
                .color(p.text)
                .truncate()
                .grow(1.0)
                .shrink(),
        )
        .child(
            text(origin(s, &it["origin"]))
                .font(k.ty.small)
                .color(p.muted)
                .truncate()
                .shrink(),
        )
        .child(
            text(s.tr("interaction.review"))
                .font(k.ty.small_medium)
                .color(p.text),
        );
    paper::card(
        k,
        CardTone::Raised,
        paper::list_row(k, false, content)
            .key(format!("interaction-waiting-{id}"))
            .role("button")
            .label(label)
            .focusable(true)
            .on_press(move |s: &mut State| set_picked(s, FOCUS, vec![id.clone()])),
    )
    .w_full()
}

fn kind_label<'a>(s: &'a State, kind: &'a str) -> &'a str {
    match kind {
        "permission" => s.tr("interaction.permission"),
        "question" => s.tr("interaction.question"),
        "secret" => s.tr("interaction.secret"),
        "confirm" => s.tr("interaction.confirm"),
        "form" => s.tr("interaction.form"),
        "choice" => s.tr("interaction.choose"),
        "elicitation" => s.tr("interaction.elicitation"),
        _ => s.tr("interaction.unknown"),
    }
}

pub(crate) fn close_dialog(s: &mut State) {
    s.selected.remove("ui:dialog");
}

/// Whether this window is tunnelled to another machine, whose folders the local file dialog
/// cannot see and whose paths name no local file.
pub(crate) fn remote_window() -> bool {
    rune::extra_args().iter().any(|arg| arg == "--machine")
}

/// Window dialogs the shell opens through `State::selected["ui:dialog"]`: `["new_session"]`,
/// `["remove", session_id]` and `["sign_in"]`; else the active session's oldest app-scoped
/// interaction. Contents are mounted into `layer` above the window.
pub fn dialogs(s: &State, k: &'static Kit, p: Paper, layer: &mut Vec<El>) {
    if s.full_access_warning_visible() {
        let title = s.tr("status.full_access_title");
        let description = s.tr("status.full_access_body");
        // The host's acknowledgement is based on a real visible frame; the existing timer
        // dismisses this notice after its display window, not a fabricated response.
        let body = text(description)
            .font(k.ty.ui.lh(20.0))
            .color(p.muted)
            .wrap();
        modal(
            k,
            p,
            layer,
            Modal {
                id: "full-access-warning",
                title,
                description,
                width: 420.0,
                close: None,
                header: None,
                actions: None,
            },
            body,
        );
        return;
    }
    let dialog = s.selected.get("ui:dialog");
    match dialog.and_then(|d| d.first()).map(String::as_str) {
        Some("new_session") => return new_session(s, k, p, layer),
        Some("remove") => {
            if let Some(id) = dialog.and_then(|d| d.get(1)) {
                return remove_session(s, k, p, id, layer);
            }
        }
        Some("sign_in") => return crate::views::account::sign_in_sheet(s, k, p, layer),
        Some("notice") => {
            return notice_dialog(s, k, p, dialog.map_or(&[][..], |d| &d[1..]), layer);
        }
        _ => {}
    }
    if let Some(it) = s.snapshot()["interactions"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|it| app_scoped(it))
    {
        app_dialog(s, k, p, it, layer);
    }
}

/// `_reirin/interaction/notice`: the outcome of an app action (a workspace restore, an MCP
/// change), shown as a dialog over the window instead of a transcript notice. Only the active
/// session's notices show; the dialog holds `["notice", code, level, text]`.
pub(crate) fn app_notice(s: &mut State, params: &Value) {
    if params["session_id"]
        .as_str()
        .is_some_and(|id| s.active.as_deref() != Some(id))
    {
        return;
    }
    let Some(text) = params["text"].as_str().filter(|t| !t.trim().is_empty()) else {
        return;
    };
    s.selected.insert(
        "ui:dialog".into(),
        vec![
            "notice".into(),
            str_of(&params["code"]).to_owned(),
            str_of(&params["level"]).to_owned(),
            text.to_owned(),
        ],
    );
}

/// Brings forward the page that owns a newly opened app prompt, so its dialog opens over it:
/// MCP purposes over the MCP page, provider purposes over Settings › Models & providers.
/// Other purposes open over whatever is on screen.
pub(crate) fn reveal_owner(s: &mut State, it: &Value, tx: &mut Tx) {
    match str_of(&it["purpose"]) {
        "mcp_trust" | "mcp_confirm" | "mcp_resource" if s.surface != "mcp" => {
            s.dispatch(Action::Surface("mcp".into()), tx)
        }
        "provider_credential" | "provider_addition" if s.surface != "settings" => {
            s.dispatch(Action::Surface("settings".into()), tx);
            s.dispatch(
                Action::SetField {
                    key: "settings:category".into(),
                    text: "models".into(),
                },
                tx,
            );
        }
        _ => {}
    }
}

fn notice_dialog(s: &State, k: &'static Kit, p: Paper, notice: &[String], layer: &mut Vec<El>) {
    let [code, level, message] = notice else {
        return;
    };
    let title = match (code.as_str(), level.as_str()) {
        ("workspace_restored", _) => s.tr("app_notice.workspace_restored"),
        ("workspace_restore_failed", _) => s.tr("app_notice.workspace_restore_failed"),
        (_, "error") => s.tr("app_notice.error"),
        (_, "warning") => s.tr("app_notice.warning"),
        _ => s.tr("app_notice.done"),
    };
    let actions = action_row().child(
        Button::new(s.tr("common.ok"))
            .variant(Variant::Primary)
            .on_press_tx(|s: &mut State, _: &mut Tx| close_dialog(s))
            .build(k)
            .key("app-notice-ok"),
    );
    let body = text(message.clone())
        .key("app-notice-text")
        .font(k.ty.ui.lh(20.0))
        .color(if level == "error" {
            p.error
        } else {
            p.secondary
        })
        .wrap()
        .selectable(true)
        .selection_color(k.selection());
    modal(
        k,
        p,
        layer,
        Modal {
            id: "app-notice",
            title,
            description: message,
            width: 440.0,
            close: Some(Box::new(close_dialog)),
            header: None,
            actions: Some(actions),
        },
        body,
    );
}

pub(crate) type CloseHandler = Box<dyn Fn(&mut State)>;

pub(crate) struct Modal<'a> {
    pub id: &'a str,
    pub title: &'a str,
    pub description: &'a str,
    pub width: f32,
    /// Escape and a press on the scrim; `None` makes it an alert that only its actions close.
    pub close: Option<CloseHandler>,
    /// A control at the title's trailing edge, such as a request's Cancel.
    pub header: Option<El>,
    /// The action row, pinned under the body so it stays reachable when the body scrolls.
    pub actions: Option<El>,
}

/// A dialog bounded to the window less 16 points a side: the title and actions stay put and
/// the body scrolls when the window is too short for it.
pub(crate) fn modal(k: &Kit, _p: Paper, layer: &mut Vec<El>, spec: Modal<'_>, body: El) {
    let Modal {
        id,
        title,
        description,
        width,
        close,
        header,
        actions,
    } = spec;
    let level = motion::of(k);
    let alert = close.is_none();
    let content = col()
        .w_full()
        .shrink()
        .min_h(0.0)
        .gap(12.0)
        .child(paper::page_header(k, title, None, header).px(20.0))
        .child(
            col()
                .key(format!("{id}-body"))
                .w_full()
                .shrink()
                .min_h(0.0)
                .scroll(rune::ScrollSpec {
                    stick_bottom: false,
                })
                .scroll_edge_fade(16.0)
                .child(body.px(20.0)),
        )
        .children(actions.map(|row| {
            col()
                .w_full()
                .gap(12.0)
                .child(paper::hairline_h(k))
                .child(row.px(20.0))
        }));
    let mut panel = paper::card(k, CardTone::Raised, content)
        .key(id)
        .role(if alert { "alertdialog" } else { "dialog" })
        .label(title)
        .description(description)
        .w_full()
        .max_w(width)
        .shrink()
        .min_h(0.0)
        .pt(10.0)
        .pb(18.0)
        .clip_rounded(layout::CARD_RADIUS)
        .transition(motion::dialog(level))
        .token_motion(k.motion.overlay);
    if alert {
        panel = panel.live_region(rune::LiveRegion::Assertive);
    }
    for shadow in k.shadow_layers(&k.elevation.overlay) {
        panel = panel.box_shadow(shadow);
    }
    panel = panel.modal(!alert, move |s: &mut State| {
        if let Some(close) = &close {
            close(s);
        }
    });
    layer.push(
        el().key(format!("{id}-scrim"))
            .absolute(0.0, 0.0)
            .w_full()
            .h_full()
            .fill(k.c.scrim)
            .transition(motion::scrim(level))
            .a11y_hidden(),
    );
    layer.push(
        col()
            .key(format!("{id}-layer"))
            .absolute(0.0, 0.0)
            .w_full()
            .h_full()
            .padding(16.0)
            .items_center()
            .justify_center()
            .child(panel),
    );
}

/// An app-scoped request (MCP trust, a restore confirmation, a provider step…) as a dialog
/// over the page that owns it: the same controls a turn card has, never in the conversation.
/// Escape and the scrim cancel it, as the card's close control does.
fn app_dialog(s: &State, k: &'static Kit, p: Paper, it: &Value, layer: &mut Vec<El>) {
    let id = str_of(&it["interaction_id"]);
    let kind = str_of(&it["kind"]);
    let title = str_of(&it["title"]);
    let description = it["description"]
        .as_str()
        .filter(|d| !d.trim().is_empty())
        .or_else(|| it["prompt"].as_str())
        .unwrap_or("");
    let mut body = col().w_full().gap(10.0);
    if kind == "permission" {
        body = body.child(caption(k, p, origin(s, &it["origin"])));
    }
    // The request in the host's words leads; the facts and the controls follow it.
    if let Some(lead) = prompt(it) {
        body = body.child(
            text(lead)
                .key(format!("interaction-prompt-{id}"))
                .font(k.ty.ui.lh(20.0))
                .color(p.text)
                .wrap()
                .selectable(true)
                .selection_color(k.selection()),
        );
    }
    let mut controls_it = it.clone();
    controls_it["prompt"] = Value::Null;
    let it = &controls_it;
    if let Some(text_value) = it["description"].as_str().filter(|d| !d.trim().is_empty()) {
        body = body.child(
            text(text_value.to_owned())
                .key(format!("interaction-description-{id}"))
                .font(k.ty.ui.lh(20.0))
                .color(p.secondary)
                .wrap()
                .selectable(true)
                .selection_color(k.selection()),
        );
    }
    if let Some(rows) = it["review_rows"].as_array().filter(|rows| !rows.is_empty()) {
        body = body.child(review_rows(k, p, id, rows));
    }
    // What the request is about, as the host names it: the server being trusted.
    if let Some(server) = it["project_mcp_server"].as_str().filter(|v| !v.is_empty()) {
        body = body.child(review_rows(
            k,
            p,
            id,
            &[json!({"label": s.tr("interaction.mcp_server"), "value": server})],
        ));
    }
    // Confirm draws its own detail under the prompt; other kinds show it here.
    if kind != "confirm"
        && let Some(detail) = it["detail"].as_str().filter(|d| !d.trim().is_empty())
    {
        body = body.child(
            text(detail.to_owned())
                .font(k.ty.small)
                .color(p.muted)
                .wrap()
                .selectable(true)
                .selection_color(k.selection()),
        );
    }
    let few_choices = kind == "choice"
        && it["multi"] != true
        && it["options"]
            .as_array()
            .is_some_and(|options| (2..=3).contains(&options.len()));
    let controls = if few_choices {
        choice_buttons(k, p, it, id)
    } else {
        kind_body(s, k, p, it, None)
    };
    let interaction = id.to_owned();
    let dialog_key = format!("app-dialog-{id}");
    modal(
        k,
        p,
        layer,
        Modal {
            id: &dialog_key,
            title,
            description,
            width: 480.0,
            close: Some(Box::new(move |s: &mut State| {
                s.dispatch(
                    Action::CancelInteraction(interaction.clone()),
                    &mut Tx::default(),
                )
            })),
            // Confirm and elicitation answer their own Cancel; every other kind cancels here.
            header: (!matches!(kind, "confirm" | "elicitation")).then(|| cancel(s, k, id)),
            actions: None,
        },
        body.child(controls),
    );
}

/// A short single choice as one button per option: the host's first option, its default, is
/// the primary on the right; the rest read leftwards in the host's order.
fn choice_buttons(k: &'static Kit, p: Paper, it: &Value, id: &str) -> El {
    let options = it["options"].as_array().map_or(&[][..], Vec::as_slice);
    let mut row_el = action_row();
    for (index, option) in options.iter().enumerate().rev() {
        let option_id = str_of(&option["id"]).to_owned();
        let interaction = id.to_owned();
        let variant = match index {
            0 => Variant::Primary,
            _ if index + 1 == options.len() => Variant::Ghost,
            _ => Variant::Secondary,
        };
        row_el = row_el.child(
            Button::new(str_of(&option["label"]))
                .variant(variant)
                .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                    s.dispatch(
                        respond(&interaction, json!({ "selected": [option_id] })),
                        tx,
                    )
                })
                .build(k)
                .key(format!("option-{id}-{}", str_of(&option["id"]))),
        );
    }
    col()
        .w_full()
        .gap(10.0)
        .children(prompt(it).map(|prompt| text(prompt).font(k.ty.ui).color(p.text).wrap()))
        .child(row_el)
}

fn create_session(s: &mut State, tx: &mut Tx) {
    let path = field_text(s, "ui:workspace").trim().to_owned();
    if path.is_empty() {
        s.selected.remove("ui:workspace");
    } else {
        s.selected.insert("ui:workspace".into(), vec![path]);
    }
    close_dialog(s);
    s.dispatch(Action::Create, tx);
}

fn set_workspace(s: &mut State, path: &str) {
    s.fields
        .entry("ui:workspace".into())
        .or_insert_with(|| TextEdit::new(""))
        .replace_text(path);
}

/// A folder's name, then the folders that contain it.
pub(crate) fn split_path(path: &str) -> (&str, &str) {
    let trimmed = path.trim_end_matches(['/', '\\']);
    match trimmed.rfind(['/', '\\']) {
        Some(at) if at + 1 < trimmed.len() => (&trimmed[at + 1..], &trimmed[..at.max(1)]),
        _ => (trimmed, ""),
    }
}

/// Workspace roots of saved sessions, most recently used first.
fn recent_workspaces(s: &State) -> Vec<&str> {
    let mut recent: Vec<(&str, i64)> = Vec::new();
    for v in s.daemon.sessions.values() {
        let root = str_of(&v["workspace_root"]);
        let at = v["updated_at_ms"].as_i64().unwrap_or(0);
        match recent.iter_mut().find(|(r, _)| *r == root) {
            Some(entry) => entry.1 = entry.1.max(at),
            None if !root.is_empty() => recent.push((root, at)),
            None => {}
        }
    }
    recent.sort_by_key(|(_, at)| std::cmp::Reverse(*at));
    recent.into_iter().map(|(root, _)| root).collect()
}

fn new_session(s: &State, k: &'static Kit, p: Paper, layer: &mut Vec<El>) {
    let remote = remote_window();
    let recent = recent_workspaces(s);
    let placeholder = if remote {
        s.tr("session.remote_workspace_hint")
    } else {
        s.tr("workspace.add_placeholder")
    };
    let blank = TextEdit::new("");
    let edit = s.fields.get("ui:workspace").unwrap_or(&blank);
    let typed = edit.text.trim().to_owned();
    let path = TextInput::new(edit)
        .placeholder(placeholder)
        .label(s.tr("session.workspace"))
        .width(None)
        .on_edit(rune::edit_access(|s: &mut State| {
            s.fields
                .entry("ui:workspace".into())
                .or_insert_with(|| TextEdit::new(""))
        }))
        .on_submit(create_session);
    let path = paper::text_field(k, edit.focused, path)
        .pl(8.0)
        .key("new-session-workspace");
    let mut path_row = row()
        .w_full()
        .gap(8.0)
        .center_y()
        .child(col().grow(1.0).shrink().child(path));
    if !remote {
        path_row = path_row.child(
            Button::new(s.tr("workspace.choose"))
                .variant(Variant::Quiet)
                .on_press_tx(|_: &mut State, tx: &mut Tx| {
                    tx.open_folder(
                        FileDialogOptions::default(),
                        |s: &mut State, result, _: &mut Tx| match result {
                            Ok(Some(folder)) => set_workspace(s, &folder.to_string_lossy()),
                            Ok(None) => {}
                            Err(error) => s.error = Some(error.0),
                        },
                    )
                })
                .build(k)
                .key("new-session-choose-folder"),
        );
    }
    let mut body =
        col()
            .w_full()
            .gap(12.0)
            .child(section(k, p, s.tr("session.workspace"), path_row));
    if !recent.is_empty() {
        let mut list = col()
            .w_full()
            .gap(2.0)
            .role("list")
            .label(s.tr("session.recent_workspaces"));
        for root in recent.into_iter().take(6) {
            let chosen = typed == root;
            let value = root.to_owned();
            let (name, parent) = split_path(root);
            list = list.child(
                paper::list_row(
                    k,
                    chosen,
                    row()
                        .w_full()
                        .gap(8.0)
                        .center_y()
                        .child(
                            text(name.to_owned())
                                .font(k.ty.ui)
                                .color(p.text)
                                .a11y_hidden(),
                        )
                        .child(
                            text(parent.to_owned())
                                .font(k.ty.small)
                                .color(if chosen { p.secondary } else { p.muted })
                                .truncate_head()
                                .grow(1.0)
                                .shrink()
                                .a11y_hidden(),
                        ),
                )
                .key(format!("new-session-recent-{root}"))
                .role("listitem")
                .label(root.to_owned())
                .checked(chosen)
                .focusable(true)
                .on_press(move |s: &mut State| set_workspace(s, &value)),
            );
        }
        body = body
            .child(caption(k, p, s.tr("session.recent_workspaces").to_owned()))
            .child(list);
    }
    // Where the session will start: the typed folder, else the active session's workspace,
    // else the folder the app runs in, as `Action::Create` resolves it.
    let fallback = s.snapshot()["session"]["workspace_root"]
        .as_str()
        .map(str::to_owned)
        .or_else(|| {
            (!remote)
                .then(|| std::env::current_dir().ok())
                .flatten()
                .map(|dir| dir.to_string_lossy().into_owned())
        });
    let destination = if typed.is_empty() {
        fallback
    } else {
        Some(typed)
    };
    if let Some(destination) = destination {
        let (name, _) = split_path(&destination);
        let line = crate::i18n::trf(&s.locale, "session.starts_in", &[("folder", name)]);
        body = body.child(
            col()
                .key("new-session-destination")
                .role("status")
                .label(format!("{line} {destination}"))
                .w_full()
                .pt(4.0)
                .gap(2.0)
                .child(
                    text(line)
                        .font(k.ty.ui_medium)
                        .color(p.text)
                        .wrap()
                        .a11y_hidden(),
                )
                .child(
                    text(destination.clone())
                        .font(theme::code(12.0))
                        .color(p.muted)
                        .truncate_head()
                        .a11y_hidden(),
                ),
        );
    }
    let actions = action_row()
        .child(
            Button::new(s.tr("common.cancel"))
                .variant(Variant::Ghost)
                .on_press_tx(|s: &mut State, _: &mut Tx| close_dialog(s))
                .build(k)
                .key("new-session-cancel"),
        )
        .child(
            Button::new(s.tr("session.create"))
                .variant(Variant::Primary)
                .on_press_tx(create_session)
                .build(k)
                .key("new-session-create"),
        );
    modal(
        k,
        p,
        layer,
        Modal {
            id: "new-session-dialog",
            title: s.tr("session.new"),
            description: placeholder,
            width: 480.0,
            close: Some(Box::new(close_dialog)),
            header: None,
            actions: Some(actions),
        },
        body,
    );
}

/// Deleting a session's history: the row stays, marked pending, until the daemon confirms.
fn remove_session(s: &State, k: &'static Kit, p: Paper, id: &str, layer: &mut Vec<El>) {
    let title = s
        .daemon
        .sessions
        .get(id)
        .and_then(|v| v["title"].as_str())
        .filter(|t| !t.trim().is_empty())
        .unwrap_or(s.tr("sidebar.untitled"));
    let target = id.to_owned();
    let body = col()
        .w_full()
        .gap(6.0)
        .child(text(title).font(k.ty.ui_medium).color(p.text).wrap())
        .child(
            text(s.tr("session.remove_detail"))
                .font(k.ty.ui.lh(20.0))
                .color(p.secondary)
                .wrap(),
        );
    let actions = action_row()
        .child(
            Button::new(s.tr("common.cancel"))
                .variant(Variant::Ghost)
                .on_press_tx(|s: &mut State, _: &mut Tx| close_dialog(s))
                .build(k)
                .key("remove-session-cancel"),
        )
        .child(
            Button::new(s.tr("common.delete"))
                .variant(Variant::Destructive)
                .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                    close_dialog(s);
                    crate::views::sidebar::begin_change(s, &target);
                    s.dispatch(
                        Action::Request {
                            method: "_reirin/session/remove".into(),
                            params: json!({ "session_id": target }),
                        },
                        tx,
                    );
                })
                .build(k)
                .key("remove-session-confirm"),
        );
    modal(
        k,
        p,
        layer,
        Modal {
            id: "remove-session-dialog",
            title: s.tr("session.remove_title"),
            description: s.tr("session.remove_detail"),
            width: 420.0,
            close: Some(Box::new(close_dialog)),
            header: None,
            actions: Some(actions),
        },
        body,
    );
}

fn respond(id: &str, value: Value) -> Action {
    Action::Respond {
        interaction_id: id.to_owned(),
        value,
    }
}

/// The controls that answer `it`, by kind: the body of a turn card and of an app dialog.
fn kind_body(
    s: &State,
    k: &'static Kit,
    p: Paper,
    it: &Value,
    first_permission: Option<&str>,
) -> El {
    let id = str_of(&it["interaction_id"]);
    match str_of(&it["kind"]) {
        "permission" => permission(s, k, p, it, id, first_permission == Some(id)),
        "question" => question(s, k, p, it, id),
        "secret" => secret(s, k, p, it, id),
        "confirm" => confirm(s, k, p, it, id),
        "form" => form(s, k, p, it, id),
        "choice" => choice(s, k, p, it, id),
        "elicitation" => elicitation(s, k, p, it, id),
        _ => unsupported(s, k, p, it, id),
    }
}

fn card(s: &State, k: &'static Kit, p: Paper, it: &Value, first_permission: Option<&str>) -> El {
    let id = str_of(&it["interaction_id"]);
    let kind = str_of(&it["kind"]);
    let body = kind_body(s, k, p, it, first_permission);
    // Confirm and elicitation answer their own Cancel; every other kind cancels the request.
    let closable = !matches!(kind, "confirm" | "elicitation");
    let tone = if kind == "permission" {
        PillTone::Accent
    } else {
        PillTone::Neutral
    };
    let header = row()
        .w_full()
        .gap(8.0)
        .center_y()
        .child(
            row()
                .grow(1.0)
                .shrink()
                .center_y()
                .gap(8.0)
                .flex_wrap()
                .child(paper::pill(k, tone, kind_label(s, kind)))
                .child(caption(k, p, origin(s, &it["origin"])).shrink()),
        )
        .children(closable.then(|| cancel(s, k, id)));
    let description = it["description"].as_str().filter(|d| !d.trim().is_empty());
    let mut content = col().w_full().gap(7.0).child(header).child(
        text(str_of(&it["title"]).to_owned())
            .role("heading")
            .font(theme::prose(17.0, 600.0))
            .color(p.text)
            .wrap(),
    );
    if let Some(description) = description.filter(|_| kind != "permission") {
        content = content.child(
            text(description.to_owned())
                .key(format!("interaction-description-{id}"))
                .font(theme::prose(15.0, 400.0))
                .color(p.muted)
                .wrap()
                .selectable(true)
                .selection_color(k.selection()),
        );
    }
    if let Some(rows) = it["review_rows"].as_array().filter(|rows| !rows.is_empty()) {
        content = content.child(review_rows(k, p, id, rows));
    }
    paper::card(
        k,
        CardTone::Raised,
        content.child(paper::hairline_h(k)).child(body),
    )
    .key(format!("interaction-{id}"))
    .w_full()
    .px(14.0)
    .py(10.0)
    .role("group")
    .label(str_of(&it["title"]))
    .description(description.unwrap_or_default())
}

/// A kind this client cannot present: say so in words, keep the request's record behind
/// Details, and leave the header's Cancel as the way out.
fn unsupported(s: &State, k: &'static Kit, p: Paper, it: &Value, id: &str) -> El {
    let mut body = col()
        .w_full()
        .gap(8.0)
        .child(caption(k, p, s.tr("interaction.unsupported").to_owned()).color(p.text));
    for field in ["prompt", "message"] {
        if let Some(value) = it[field].as_str().filter(|v| !v.trim().is_empty()) {
            body = body.child(text(value.to_owned()).font(k.ty.ui).color(p.text).wrap());
        }
    }
    body.child(details(s, k, p, id, || {
        code_block(
            k,
            p,
            format!("interaction-raw-{id}"),
            serde_json::to_string_pretty(it).unwrap_or_default(),
        )
    }))
}

fn action_row() -> El {
    row().w_full().center_y().justify_end().flex_wrap().gap(8.0)
}

/// Cancel the request: a quiet close control in the card's header.
fn cancel(s: &State, k: &Kit, id: &str) -> El {
    let interaction = id.to_owned();
    let label = s.tr("interaction.cancel_request");
    IconButton::new(k.glyph.close)
        .size(Size::Small)
        .variant(Variant::Quiet)
        .label(label)
        .on_press_tx(move |s: &mut State, tx: &mut Tx| {
            s.dispatch(Action::CancelInteraction(interaction.clone()), tx)
        })
        .build(k)
        .help(label)
        .key(format!("cancel-{id}"))
}

/// Technical evidence (raw arguments, targets, the request record) behind a disclosure that
/// starts closed.
fn details(s: &State, k: &Kit, p: Paper, id: &str, content: impl FnOnce() -> El) -> El {
    let key = format!("interaction-details/{id}");
    let open = s.expanded.contains(&key);
    let label = s.tr("interaction.details");
    paper::disclosure(
        k,
        format!("interaction-details-fold/{id}"),
        open,
        text(label)
            .font(k.ty.small)
            .color(p.muted)
            .key(key.clone())
            .label(label),
        if open {
            content().px(8.0).pb(4.0)
        } else {
            el()
        },
        move |s, tx| s.dispatch(Action::ToggleBlock(key.clone()), tx),
    )
}

/// Host-localized label/value facts, one aligned row each; values are selectable as code.
fn review_rows(k: &Kit, p: Paper, id: &str, rows: &[Value]) -> El {
    let mut list = col()
        .key(format!("review-rows-{id}"))
        .w_full()
        .gap(4.0)
        .role("list");
    for (index, row_value) in rows.iter().enumerate() {
        list = list.child(
            row()
                .key(format!("review-row-{id}-{index}"))
                .role("listitem")
                .label(format!(
                    "{}: {}",
                    str_of(&row_value["label"]),
                    str_of(&row_value["value"])
                ))
                .w_full()
                .gap(12.0)
                .child(
                    text(str_of(&row_value["label"]).to_owned())
                        .font(k.ty.small)
                        .color(p.muted)
                        .w(120.0)
                        .wrap(),
                )
                .child(
                    text(str_of(&row_value["value"]).to_owned())
                        .font(theme::code(12.0))
                        .color(p.text)
                        .wrap_anywhere()
                        .selectable(true)
                        .selection_color(k.selection())
                        .grow(1.0)
                        .shrink(),
                ),
        );
    }
    list
}

fn origin(s: &State, origin: &Value) -> String {
    match str_of(&origin["kind"]) {
        "background" => s.tr("interaction.origin_background").to_owned(),
        "child" => crate::i18n::trf(
            &s.locale,
            "interaction.origin_child",
            &[("label", str_of(&origin["label"]))],
        ),
        _ => origin["label"]
            .as_str()
            .filter(|label| !label.trim().is_empty())
            .unwrap_or_else(|| s.tr("interaction.origin_root"))
            .to_owned(),
    }
}

fn section(k: &Kit, p: Paper, label: &str, child: El) -> El {
    col()
        .w_full()
        .gap(4.0)
        .child(caption(k, p, label.to_owned()))
        .child(child)
}

/// The typed version 1 presentation, or `None` when absent, from a future version, or
/// malformed; those fall back to the generic action, as the protocol requires.
fn presentation(it: &Value) -> Option<PermissionPresentationV1> {
    let raw = it.get("presentation").filter(|raw| !raw.is_null())?;
    match serde_json::from_value::<PermissionPresentation>(raw.clone()).ok()? {
        PermissionPresentation::V1(presentation) => Some(*presentation),
        PermissionPresentation::Unknown(_) => None,
    }
}

/// An optional presentation field that may also be an explicit `null`.
fn present<T>(value: &Option<Option<T>>) -> Option<&T> {
    value.as_ref().and_then(Option::as_ref)
}

/// Whether this pending interaction is a file approval whose complete review must be
/// fetched before it can be allowed. Root requests always carry a review; a child request
/// without `row_count` is preview-only by contract and is never fetched.
pub fn needs_file_review(it: &Value) -> bool {
    it["kind"] == "permission"
        && presentation(it)
            .and_then(|p| p.file.flatten())
            .is_some_and(|file| {
                file.row_count.flatten().is_some() || it["origin"]["kind"] != "child"
            })
}

/// What Always allow remembers, as one sentence under the request; `None` keeps the host's
/// own label on the button.
fn always_scope(s: &State, p: &PermissionPresentationV1) -> Option<String> {
    if let Some(file) = present(&p.file) {
        return match (&file.scope.kind, present(&file.scope.tail)) {
            (PermissionFileScopeKind::WorkspaceFiles, _) => {
                Some(s.tr("interaction.always_workspace_files").to_owned())
            }
            (PermissionFileScopeKind::ExternalTree, Some(tail)) => Some(crate::i18n::trf(
                &s.locale,
                "interaction.always_external_tree",
                &[("tail", tail)],
            )),
            _ => None,
        };
    }
    if let Some(desktop) = present(&p.desktop) {
        // The exact machine-qualified grant, never the window title in the sentence.
        let key = match desktop.access {
            _ if desktop.grant_target.chars().any(char::is_control) => {
                return Some(s.tr("interaction.always_desktop_fallback").to_owned());
            }
            DesktopAccess::Input => "interaction.always_desktop_input",
            DesktopAccess::Observe => "interaction.always_desktop_observe",
            _ => return Some(s.tr("interaction.always_desktop_fallback").to_owned()),
        };
        return Some(crate::i18n::trf(
            &s.locale,
            key,
            &[("target", &desktop.grant_target)],
        ));
    }
    let key = if present(&p.tool_arguments_preview).is_some() {
        "interaction.always_mcp_tool"
    } else if present(&p.command).is_some() {
        "interaction.always_command"
    } else {
        "interaction.always_request"
    };
    Some(s.tr(key).to_owned())
}

fn code_block(k: &Kit, p: Paper, key: String, t: String) -> El {
    text(t)
        .key(key)
        .font(theme::code(12.0))
        .color(p.text)
        .wrap_anywhere()
        .selectable(true)
        .selection_color(k.selection())
}

fn permission(s: &State, k: &'static Kit, p: Paper, it: &Value, id: &str, first: bool) -> El {
    let action = &it["action"];
    let typed = presentation(it);
    let typed = typed.as_ref();
    let command = typed.and_then(|t| present(&t.command));
    let file = typed.and_then(|t| present(&t.file));
    let desktop = typed.and_then(|t| present(&t.desktop));
    let arguments = typed.and_then(|t| present(&t.tool_arguments_preview));
    let mut body = col().w_full().gap(7.0);
    if let Some(request) = typed.and_then(|t| present(&t.root_request))
        && it["turn_id"].is_string()
    {
        let label = s.tr("interaction.for_request");
        body = body.child(
            text(format!("{label}: {request}"))
                .key(format!("permission-root-{id}"))
                .font(k.ty.small)
                .color(p.muted)
                .truncate()
                .help_when_truncated(request)
                .selectable(true)
                .selection_color(k.selection()),
        );
    }
    let summary = typed.map_or_else(|| str_of(&action["summary"]), |t| t.label.as_str());
    let tool = str_of(&action["tool"]);
    let operation = if tool.is_empty() || summary.starts_with(tool) {
        summary.to_owned()
    } else if summary.is_empty() {
        tool.to_owned()
    } else {
        format!("{tool} · {summary}")
    };
    // A file change, command or desktop app names the operation itself; the tool's own
    // wording is technical detail then.
    let named = command.is_some() || file.is_some() || desktop.is_some();
    if !named && !operation.is_empty() {
        body = body.child(
            text(&operation)
                .font(k.ty.ui_medium)
                .color(p.text)
                .wrap()
                .selectable(true)
                .selection_color(k.selection()),
        );
    }
    if let Some(command) = command {
        body = body.child(code_surface(
            k,
            code_block(
                k,
                p,
                format!("permission-command-{id}"),
                format!("$ {command}"),
            ),
        ));
    }
    if let Some(desktop) = desktop {
        let reason = match desktop.access {
            DesktopAccess::Input => s.tr("interaction.desktop_input"),
            _ => s.tr("interaction.desktop_observe"),
        };
        body = body.child(section(
            k,
            p,
            s.tr("interaction.desktop_app"),
            col()
                .w_full()
                .gap(2.0)
                .child(code_block(
                    k,
                    p,
                    format!("permission-desktop-{id}"),
                    desktop.grant_target.clone(),
                ))
                .child(caption(k, p, reason.to_owned())),
        ));
    }
    let markers = it["risk_markers"]
        .as_array()
        .filter(|markers| !markers.is_empty());
    if let Some(markers) = markers {
        let reasons = markers
            .iter()
            .map(|marker| risk_text(s, marker))
            .collect::<Vec<_>>()
            .join(" · ");
        let label = s.tr("interaction.risk");
        body = body.child(
            row()
                .key(format!("permission-risk-{id}"))
                .w_full()
                .gap(8.0)
                .center_y()
                .child(paper::pill(k, PillTone::Warning, label))
                .child(caption(k, p, reasons).grow(1.0).shrink()),
        );
    }
    let review = s.file_reviews.get(id);
    let review_required = needs_file_review(it);
    if let Some(file) = file {
        body = body.child(file_change(
            s,
            k,
            p,
            id,
            file,
            review_required.then_some(review).flatten(),
        ));
    }
    // The request's technical record: the tool's own wording, raw arguments and targets.
    body = body.child(details(s, k, p, id, || {
        let mut record = col().w_full().gap(8.0);
        if !app_scoped(it)
            && let Some(description) = it["description"].as_str().filter(|d| !d.trim().is_empty())
        {
            record = record.child(
                caption(k, p, description.to_owned())
                    .key(format!("interaction-description-{id}"))
                    .selectable(true)
                    .selection_color(k.selection()),
            );
        }
        if let Some(explanation) = typed.and_then(|t| present(&t.explanation)) {
            record = record.child(
                caption(k, p, explanation.clone()).key(format!("permission-explanation-{id}")),
            );
        }
        if !operation.is_empty() {
            record = record.child(section(
                k,
                p,
                s.tr("interaction.action"),
                code_block(
                    k,
                    p,
                    format!("permission-operation-{id}"),
                    operation.clone(),
                ),
            ));
        }
        if let Some(detail) = action["detail"]
            .as_str()
            .filter(|detail| !detail.is_empty() && *detail != operation && *detail != summary)
        {
            record = record.child(code_block(
                k,
                p,
                format!("permission-detail-{id}"),
                detail.to_owned(),
            ));
        }
        if let Some(arguments) = arguments {
            record = record.child(section(
                k,
                p,
                s.tr("interaction.arguments"),
                code_block(
                    k,
                    p,
                    format!("permission-arguments-{id}"),
                    arguments.clone(),
                ),
            ));
        }
        if let Some(targets) = action["targets"].as_array().filter(|t| !t.is_empty()) {
            let rows = targets.iter().map(|t| {
                text(display(t))
                    .font(theme::code(12.0))
                    .color(p.text)
                    .wrap_anywhere()
                    .selectable(true)
                    .selection_color(k.selection())
            });
            record = record.child(section(
                k,
                p,
                s.tr("interaction.targets"),
                col().w_full().gap(2.0).children(rows),
            ));
        }
        record
    }));
    // The host refuses amendment text when the request does not allow it.
    let amendable = typed.is_none_or(|t| t.amendment_allowed);
    let feedback = format!("{id}:feedback");
    if amendable {
        let label = s.tr("interaction.feedback");
        body = body.child(input(s, k, &feedback, label, label, false));
    }
    // Allowing a file change waits for its complete review, as the TUI's file approval does.
    let affirmative_blocked = review_required && !matches!(review, Some(FileReviewState::Ready(_)));
    if affirmative_blocked {
        body = body.child(
            paper::callout(
                k,
                PillTone::Warning,
                None,
                caption(k, p, s.tr("interaction.file_review_first").to_owned()),
            )
            .key(format!("file-review-blocked-{id}")),
        );
    }
    let always = typed.and_then(|t| always_scope(s, t));
    // A confirmation-only request offers Confirm and the host's own Deny choice. Deny answers
    // the request and the owner continues; only the card's Cancel and Escape cancel it.
    let confirmation_only = typed.is_some_and(|t| t.confirmation_only);
    let all = it["choices"].as_array().map(Vec::as_slice).unwrap_or(&[]);
    let scoped = |scopes: &[&str]| {
        all.iter()
            .filter(move |choice| scopes.contains(&str_of(&choice["scope"])))
            .cloned()
            .collect::<Vec<_>>()
    };
    // Refusals on the left, then the remembered grant, then Allow once as the one primary.
    let (refuse, remember, once) = (
        scoped(&["deny", "deny_always"]),
        scoped(&["always"]),
        scoped(&["once"]),
    );
    if let Some(scope) = always.as_ref().filter(|_| !remember.is_empty()) {
        body = body.child(
            caption(k, p, scope.clone())
                .key(format!("permission-scope-{id}"))
                .role("note")
                .label(scope.clone()),
        );
    }
    let choice_button = |choice: &Value| {
        let choice_id = str_of(&choice["id"]).to_owned();
        let scope = str_of(&choice["scope"]).to_owned();
        let host = choice["label"].as_str().filter(|l| !l.trim().is_empty());
        let label = match scope.as_str() {
            "once" if confirmation_only => s.tr("interaction.confirm").to_owned(),
            "once" => s.tr("interaction.scope_once").to_owned(),
            // An unnamed scope keeps the host's own words, the only description it has.
            "always" if always.is_some() => s.tr("interaction.scope_always").to_owned(),
            "always" => host.unwrap_or(s.tr("interaction.scope_always")).to_owned(),
            "deny" if confirmation_only => {
                host.unwrap_or(s.tr("interaction.scope_deny")).to_owned()
            }
            "deny_always" => s.tr("interaction.scope_deny_always").to_owned(),
            _ => s.tr("interaction.scope_deny").to_owned(),
        };
        let variant = match scope.as_str() {
            "once" => Variant::Primary,
            "always" => Variant::Secondary,
            _ => Variant::Destructive,
        };
        let key = if first {
            format!("pending-choice-{choice_id}")
        } else {
            format!("choice-{id}-{choice_id}")
        };
        let blocked = affirmative_blocked && matches!(scope.as_str(), "once" | "always");
        // Amendment text accompanies only Allow once and Deny, never a remembered grant or a
        // confirmation. Without text the key is omitted, never null.
        let carries_feedback =
            amendable && (scope == "once" || (scope == "deny" && !confirmation_only));
        let (interaction, feedback) = (id.to_owned(), feedback.clone());
        let mut button = Button::new(&label)
            .variant(variant)
            .size(Size::Small)
            .disabled(blocked);
        if scope == "always"
            && let Some(scope) = &always
        {
            button = button.help(scope.clone());
        }
        button
            .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                let text = if carries_feedback {
                    field_text(s, &feedback)
                } else {
                    String::new()
                };
                let mut value = json!({ "choice_id": choice_id });
                if !text.trim().is_empty() {
                    value["feedback"] = json!(text);
                }
                s.dispatch(respond(&interaction, value), tx)
            })
            .build(k)
            .key(key)
    };
    let choices = row()
        .w_full()
        .center_y()
        .flex_wrap()
        .gap(8.0)
        .children(refuse.iter().map(choice_button))
        .child(el().grow(1.0))
        .children(remember.iter().map(choice_button))
        .children(once.iter().map(choice_button));
    body.child(choices)
}

/// A host risk marker in words. Markers this client knows read as a reason; others show as
/// the host sent them.
fn risk_text(s: &State, marker: &Value) -> String {
    let raw = marker
        .as_str()
        .or_else(|| marker["label"].as_str())
        .map_or_else(|| display(marker), str::to_owned);
    match raw.as_str() {
        "workspace_write" => s.tr("interaction.risk_workspace_write").to_owned(),
        "network" => s.tr("interaction.risk_network").to_owned(),
        "outside" | "path_outside_workspace" => s.tr("interaction.risk_outside").to_owned(),
        _ => raw.replace('_', " "),
    }
}

/// The tinted surface code sits on inside a card.
fn code_surface(k: &Kit, content: El) -> El {
    paper::card(k, CardTone::Subtle, content)
        .w_full()
        .px(10.0)
        .py(6.0)
}

/// The same Oklab line washes as `theme::markdown`, computed once for each review.
fn diff_wash(p: Paper, dark: bool) -> [Color; 2] {
    let base = p.raised.to_oklab();
    let tint = |hue: Color, amount| {
        let hue = hue.to_oklab();
        Color::from_oklab(std::array::from_fn(|i| {
            base[i] + (hue[i] - base[i]) * amount
        }))
    };
    [
        tint(p.success, if dark { 0.14 } else { 0.12 }),
        tint(p.error, if dark { 0.14 } else { 0.10 }),
    ]
}

/// One diff row: line number, change sign, and text in the code face.
fn diff_row(
    k: &Kit,
    p: Paper,
    wash: [Color; 2],
    op: &FileLineOp,
    number: Option<u32>,
    body: String,
) -> El {
    let (sign, marker, fill, ink) = match op {
        FileLineOp::Addition => ("+", p.success, wash[0], p.text),
        FileLineOp::Deletion => ("−", p.error, wash[1], p.text),
        FileLineOp::Context => (" ", Color::TRANSPARENT, p.raised, p.text),
        _ => ("", Color::TRANSPARENT, k.c.layer_02, p.muted),
    };
    row()
        .w_full()
        .fill(fill)
        .gap(6.0)
        .child(el().w(3.0).fill(marker).a11y_hidden())
        .child(
            text(number.map(|n| n.to_string()).unwrap_or_default())
                .font(theme::code(12.0))
                .color(p.muted)
                .w(38.0)
                .a11y_hidden(),
        )
        .child(text(sign).font(theme::code(12.0)).color(marker).w(10.0))
        .child(
            text(body)
                .font(theme::code(12.0))
                .color(ink)
                .wrap_anywhere()
                .selectable(true)
                .selection_color(k.selection())
                .grow(1.0)
                .shrink(),
        )
}

/// Preview elision text: the host's English text, else this locale's omitted counts.
fn preview_elision(s: &State, preview: &FileChangePreview, text: &str) -> String {
    if crate::i18n::Locale::from_tag(&s.locale).unwrap_or_default() == crate::i18n::Locale::En {
        return text.to_owned();
    }
    let retained =
        |op: FileLineOp| preview.lines.iter().filter(|line| line.op == op).count() as u64;
    let added = preview
        .additions
        .saturating_sub(retained(FileLineOp::Addition))
        .to_string();
    let removed = preview
        .deletions
        .saturating_sub(retained(FileLineOp::Deletion))
        .to_string();
    let args = [("added", added.as_str()), ("removed", removed.as_str())];
    let key = match (added != "0", removed != "0") {
        (true, true) => "interaction.file_omitted_both",
        (true, false) => "interaction.file_omitted_added",
        _ => "interaction.file_omitted_removed",
    };
    crate::i18n::trf(&s.locale, key, &args)
}

/// The host's notice text in English, else this locale's equivalent.
fn notice_text(s: &State, text: &str, key: &str) -> String {
    if crate::i18n::Locale::from_tag(&s.locale).unwrap_or_default() == crate::i18n::Locale::En {
        text.to_owned()
    } else {
        s.tr(key).to_owned()
    }
}

/// The file change: action, path, totals, then the complete review once it arrives, else
/// the bounded preview. `review` is `None` for a preview-only child request.
fn file_change(
    s: &State,
    k: &'static Kit,
    p: Paper,
    id: &str,
    file: &PermissionFile,
    review: Option<&FileReviewState>,
) -> El {
    let level = motion::of(k);
    let wash = diff_wash(p, k.dark);
    let ready = match review {
        Some(FileReviewState::Ready(review)) => Some(review),
        _ => None,
    };
    let action = if file.intent == PermissionFileIntent::EqualityDisclosure {
        s.tr("interaction.file_check")
    } else if file.kind == PermissionFileKind::Write {
        s.tr("interaction.file_write")
    } else {
        s.tr("interaction.file_edit")
    };
    let (additions, deletions) = ready
        .map_or((file.preview.additions, file.preview.deletions), |r| {
            (r.additions, r.deletions)
        });
    let mut header = row()
        .w_full()
        .gap(8.0)
        .center_y()
        .child(
            text(action.to_owned())
                .font(k.ty.small_medium)
                .color(p.accent),
        )
        .child(
            // Keep the basename visible when the path is too wide.
            text(file.preview.path.clone())
                .key(format!("file-path-{id}"))
                .font(theme::code(12.0))
                .color(p.text)
                .truncate_head()
                .help_when_truncated(&file.preview.path)
                .grow(1.0)
                .shrink(),
        );
    if additions > 0 || deletions > 0 {
        header = header
            .child(
                text(format!("+{additions}"))
                    .font(theme::code(12.0))
                    .color(p.success),
            )
            .child(
                text(format!("−{deletions}"))
                    .font(theme::code(12.0))
                    .color(p.error),
            );
    }
    let (key, rows): (String, Vec<El>) = match ready {
        Some(review) => (
            format!("file-review-{id}"),
            review
                .lines
                .iter()
                .enumerate()
                .map(|(index, line)| {
                    let body = match line.op {
                        FileLineOp::Elision => crate::i18n::trf(
                            &s.locale,
                            "interaction.file_unchanged",
                            &[("count", &line.elision_count.to_string())],
                        ),
                        FileLineOp::Notice => {
                            notice_text(s, &line.text, "interaction.file_no_content_changes")
                        }
                        _ => line.text.clone(),
                    };
                    let number = present(&line.new_line).or(present(&line.old_line)).copied();
                    diff_row(k, p, wash, &line.op, number, body)
                        .key(format!("file-review-{id}-{index}"))
                })
                .collect(),
        ),
        None => (
            format!("file-preview-{id}"),
            file.preview
                .lines
                .iter()
                .enumerate()
                .map(|(index, line)| {
                    let body = match line.op {
                        FileLineOp::Elision => preview_elision(s, &file.preview, &line.text),
                        FileLineOp::Notice => {
                            notice_text(s, &line.text, "interaction.file_no_changes")
                        }
                        _ => line.text.clone(),
                    };
                    let number = present(&line.new_line).or(present(&line.old_line)).copied();
                    diff_row(k, p, wash, &line.op, number, body)
                        .key(format!("file-preview-{id}-{index}"))
                })
                .collect(),
        ),
    };
    // A short change shows whole; a long one starts at a glance-sized height and expands in
    // place to the full review.
    const ROW: f32 = 18.0;
    const GLANCE_ROWS: usize = 6;
    let expand_key = format!("interaction-diff/{id}");
    let expanded = s.expanded.contains(&expand_key);
    let total = rows.len();
    let shown = if expanded {
        total.min(40)
    } else {
        total.min(GLANCE_ROWS)
    };
    let height = shown as f32 * ROW + 4.0;
    let lines = col()
        .w_full()
        .h(height)
        .scroll(ScrollSpec {
            stick_bottom: false,
        })
        .child(
            col()
                .key(key)
                .w_full()
                .growth(motion::growth(level))
                .virtualize(ROW)
                .role("list")
                .label(file.preview.path.clone())
                .children(rows),
        );
    let more = (total > GLANCE_ROWS).then(|| {
        let label = if expanded {
            s.tr("interaction.diff_less").to_owned()
        } else {
            crate::i18n::trf(
                &s.locale,
                "interaction.diff_more",
                &[("count", &total.to_string())],
            )
        };
        let toggle = expand_key.clone();
        Button::new(label)
            .variant(Variant::Quiet)
            .size(Size::Mini)
            .expanded(expanded)
            .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                s.dispatch(Action::ToggleBlock(toggle.clone()), tx)
            })
            .build(k)
            .key(format!("file-expand-{id}"))
            .self_start()
    });
    let preview = paper::card(
        k,
        CardTone::Raised,
        col()
            .w_full()
            .child(header.px(8.0).py(4.0))
            .child(paper::hairline_h(k))
            .child(lines),
    )
    .w_full()
    .clip_rounded(layout::CARD_RADIUS);
    let mut panel = col().w_full().gap(4.0).child(preview).children(more);
    match review {
        Some(FileReviewState::Loading) => {
            panel = panel.child(
                caption(k, p, s.tr("interaction.file_loading").to_owned())
                    .key(format!("file-review-loading-{id}")),
            );
        }
        Some(FileReviewState::Failed(detail)) => {
            let retry = id.to_owned();
            panel = panel.child(
                row()
                    .w_full()
                    .gap(8.0)
                    .center_y()
                    .child(
                        text(crate::i18n::trf(
                            &s.locale,
                            "interaction.file_unavailable",
                            &[("detail", detail)],
                        ))
                        .key(format!("file-review-failed-{id}"))
                        .font(k.ty.small)
                        .color(p.error)
                        .wrap()
                        .grow(1.0)
                        .shrink(),
                    )
                    .child(
                        Button::new(s.tr("common.retry"))
                            .variant(Variant::Secondary)
                            .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                                s.dispatch(Action::FileReview(retry.clone()), tx)
                            })
                            .build(k)
                            .key(format!("file-review-retry-{id}")),
                    ),
            );
        }
        _ => {}
    }
    panel
}

/// One single- or multi-select option list, keyed `option-{prefix}-{option_id}`, with picks in
/// `State::selected[pick_key]`.
fn options(
    s: &State,
    k: &'static Kit,
    options: &Value,
    multi: bool,
    pick_key: &str,
    key_prefix: &str,
) -> El {
    let chosen = picked(s, pick_key);
    let mut list = col()
        .w_full()
        .gap(6.0)
        .role(if multi { "group" } else { "radiogroup" });
    for option in options.as_array().into_iter().flatten() {
        let option_id = str_of(&option["id"]).to_owned();
        let label = str_of(&option["label"]).to_owned();
        let checked = chosen.contains(&option_id);
        let key = format!("option-{key_prefix}-{option_id}");
        let pick_key = pick_key.to_owned();
        let item = if multi {
            let mut c = Checkbox::new(checked).label(label).on_toggle_tx(
                move |s: &mut State, _: &mut Tx| toggle_picked(s, &pick_key, &option_id),
            );
            if let Some(d) = option["description"].as_str() {
                c = c.description(d);
            }
            c.build(k)
        } else {
            let mut r =
                RadioItem::new(label, checked).on_select_tx(move |s: &mut State, _: &mut Tx| {
                    set_picked(s, &pick_key, vec![option_id.clone()])
                });
            if let Some(d) = option["description"].as_str() {
                r = r.description(d);
            }
            r.build(k)
        };
        list = list.child(item.key(key));
    }
    list
}

fn question_answers(s: &State, it: &Value, id: &str) -> Option<Value> {
    let mut answers = Vec::new();
    for q in it["questions"].as_array()? {
        let qid = str_of(&q["id"]);
        let multi = q["multi"].as_bool().unwrap_or(false);
        let other = if q["allow_other"].as_bool().unwrap_or(false) {
            field_text(s, &format!("{id}:{qid}:other"))
        } else {
            String::new()
        };
        let other = other.trim();
        let mut selected: Vec<String> = picked(s, &format!("{id}:{qid}")).to_vec();
        if !other.is_empty() && !multi {
            selected.clear();
        }
        if selected.is_empty() && other.is_empty() {
            return None;
        }
        let mut answer = json!({ "id": qid, "selected": selected });
        if !other.is_empty() {
            answer["other"] = json!(other);
        }
        answers.push(answer);
    }
    Some(json!({ "answers": answers }))
}

fn question(s: &State, k: &'static Kit, p: Paper, it: &Value, id: &str) -> El {
    let mut body = col().w_full().gap(8.0);
    for q in it["questions"].as_array().into_iter().flatten() {
        let qid = str_of(&q["id"]);
        let multi = q["multi"].as_bool().unwrap_or(false);
        let mut block = col().w_full().gap(8.0).child(
            text(str_of(&q["prompt"]).to_owned())
                .font(k.ty.ui_medium)
                .color(p.text)
                .wrap(),
        );
        if multi {
            block = block.child(caption(k, p, s.tr("interaction.select_any").to_owned()));
        }
        block = block.child(options(
            s,
            k,
            &q["options"],
            multi,
            &format!("{id}:{qid}"),
            &format!("{id}-{qid}"),
        ));
        if q["allow_other"].as_bool().unwrap_or(false) {
            block = block.child(input(
                s,
                k,
                &format!("{id}:{qid}:other"),
                s.tr("interaction.other_placeholder"),
                s.tr("interaction.other_placeholder"),
                false,
            ));
        }
        body = body.child(block);
    }
    let ready = question_answers(s, it, id).is_some();
    let (interaction, request) = (id.to_owned(), it.clone());
    body.child(paper::hairline_h(k)).child(
        action_row().child(
            Button::new(s.tr("interaction.submit"))
                .variant(Variant::Primary)
                .disabled(!ready)
                .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                    if let Some(value) = question_answers(s, &request, &interaction) {
                        s.dispatch(respond(&interaction, value), tx)
                    }
                })
                .build(k)
                .key(format!("submit-{id}")),
        ),
    )
}

fn secret(s: &State, k: &'static Kit, p: Paper, it: &Value, id: &str) -> El {
    let key = format!("{id}:secret");
    let label = it["field_label"]
        .as_str()
        .unwrap_or(s.tr("interaction.secret"));
    let ready = !field_text(s, &key).is_empty();
    let interaction = id.to_owned();
    let submit_key = key.clone();
    col()
        .w_full()
        .gap(8.0)
        .children(prompt(it).map(|prompt| text(prompt).font(k.ty.ui).color(p.text).wrap()))
        .child(section(k, p, label, input(s, k, &key, label, "", true)))
        .child(paper::hairline_h(k))
        .child(
            action_row().child(
                Button::new(s.tr("interaction.submit"))
                    .variant(Variant::Primary)
                    .disabled(!ready)
                    .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                        let secret = field_text(s, &submit_key);
                        if let Some(edit) = s.fields.get_mut(&submit_key) {
                            edit.clear();
                        }
                        s.dispatch(respond(&interaction, json!({ "secret": secret })), tx)
                    })
                    .build(k)
                    .key(format!("submit-{id}")),
            ),
        )
}

fn confirm(s: &State, k: &'static Kit, p: Paper, it: &Value, id: &str) -> El {
    let mut body = col()
        .w_full()
        .gap(8.0)
        .children(prompt(it).map(|prompt| text(prompt).font(k.ty.ui).color(p.text).wrap()));
    let danger = it["danger"].as_bool().unwrap_or(false);
    if let Some(detail) = it["detail"].as_str().filter(|d| !d.trim().is_empty()) {
        body = body.child(paper::callout(
            k,
            if danger {
                PillTone::Danger
            } else {
                PillTone::Neutral
            },
            None,
            caption(k, p, detail.to_owned()),
        ));
    }
    let typed_key = format!("{id}:typed");
    let expected = it["typed_confirmation"].as_str().map(str::to_owned);
    if let Some(word) = &expected {
        body = body
            .child(caption(
                k,
                p,
                crate::i18n::trf(
                    &s.locale,
                    "interaction.typed_confirmation",
                    &[("word", word)],
                ),
            ))
            .child(input(s, k, &typed_key, word, word, false));
    }
    let ready = expected
        .as_deref()
        .is_none_or(|word| field_text(s, &typed_key) == word);
    let label = it["confirm_label"]
        .as_str()
        .unwrap_or(s.tr("interaction.confirm"));
    let (yes, no) = (id.to_owned(), id.to_owned());
    body.child(paper::hairline_h(k)).child(
        action_row()
            .child(
                Button::new(s.tr("interaction.cancel"))
                    .variant(Variant::Ghost)
                    .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                        s.dispatch(respond(&no, json!({ "confirmed": false })), tx)
                    })
                    .build(k)
                    .key(format!("cancel-{id}")),
            )
            .child(
                Button::new(label)
                    .variant(if danger {
                        Variant::Destructive
                    } else {
                        Variant::Primary
                    })
                    .disabled(!ready)
                    .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                        let mut value = json!({ "confirmed": true });
                        if expected.is_some() {
                            value["typed"] = json!(field_text(s, &typed_key));
                        }
                        s.dispatch(respond(&yes, value), tx)
                    })
                    .build(k)
                    .key(format!("submit-{id}")),
            ),
    )
}

/// A form field's current value: picks for select and bool fields, text otherwise, falling back
/// to the field's default.
fn form_value(s: &State, id: &str, field: &Value) -> Option<Value> {
    let fid = str_of(&field["id"]);
    let key = format!("{id}:{fid}");
    match str_of(&field["type"]) {
        "bool" => match picked(s, &key).first() {
            Some(v) => Some(json!(v == "true")),
            None => field["default"].as_bool().map(Value::Bool),
        },
        "select" => picked(s, &key)
            .first()
            .cloned()
            .or_else(|| field["default"].as_str().map(str::to_owned))
            .map(Value::String),
        "number" => {
            let t = field_text(s, &key);
            let t = t.trim();
            if t.is_empty() {
                None
            } else if let Ok(n) = t.parse::<i64>() {
                Some(json!(n))
            } else {
                t.parse::<f64>().ok().map(|n| json!(n))
            }
        }
        _ => {
            let t = field_text(s, &key);
            if t.is_empty() && field["required"].as_bool() != Some(true) {
                None
            } else {
                Some(Value::String(t))
            }
        }
    }
}

/// The collected field values. With `strict`, a missing or empty required field yields `None`;
/// otherwise every collected value is kept, as a back or other action sends them unchecked.
fn collect_form_values(
    s: &State,
    it: &Value,
    id: &str,
    strict: bool,
) -> Option<Map<String, Value>> {
    let mut values = Map::new();
    for field in it["fields"].as_array()? {
        let required = strict && field["required"].as_bool() == Some(true);
        match form_value(s, id, field) {
            Some(Value::String(t)) if t.is_empty() && required => return None,
            Some(v) => {
                values.insert(str_of(&field["id"]).to_owned(), v);
            }
            None if required => return None,
            None => {}
        }
    }
    Some(values)
}

fn form_values(s: &State, it: &Value, id: &str) -> Option<Value> {
    collect_form_values(s, it, id, true).map(|values| json!({ "values": values }))
}

/// The response for `action`: submit actions require the required fields; back and other
/// actions send what is collected so far.
fn form_action_response(s: &State, it: &Value, id: &str, action: &FormAction) -> Option<Value> {
    let strict = action.role == FormActionRole::Submit;
    collect_form_values(s, it, id, strict)
        .map(|values| json!({ "values": values, "action": action.id }))
}

/// The host-declared actions in order, or `None` when absent or malformed.
fn form_actions(it: &Value) -> Option<Vec<FormAction>> {
    serde_json::from_value(it.get("actions")?.clone())
        .ok()
        .filter(|actions: &Vec<FormAction>| !actions.is_empty())
}

fn bool_switch(k: &'static Kit, label: &str, on: bool, pick_key: String, key: String) -> El {
    Switch::new(on)
        .label(label)
        .on_toggle_tx(move |s: &mut State, _: &mut Tx| {
            set_picked(s, &pick_key, vec![(!on).to_string()])
        })
        .build(k)
        .key(key)
}

fn form(s: &State, k: &'static Kit, p: Paper, it: &Value, id: &str) -> El {
    let mut body = col().w_full().gap(12.0);
    for field in it["fields"].as_array().into_iter().flatten() {
        let fid = str_of(&field["id"]);
        let key = format!("{id}:{fid}");
        let mut label = str_of(&field["label"]).to_owned();
        if field["required"].as_bool() == Some(true) {
            label = format!("{label} · {}", s.tr("interaction.required"));
        }
        let control = match str_of(&field["type"]) {
            "bool" => {
                let on = form_value(s, id, field)
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                bool_switch(k, &label, on, key.clone(), format!("option-{id}-{fid}"))
            }
            "select" => {
                let current = form_value(s, id, field);
                let mut opts = Vec::new();
                for o in field["options"].as_array().into_iter().flatten() {
                    opts.push(if o.is_object() {
                        o.clone()
                    } else {
                        json!({ "id": display(o), "label": display(o) })
                    });
                }
                let chosen = current.as_ref().map(display);
                let mut list = col().w_full().gap(6.0).role("radiogroup");
                for o in &opts {
                    let oid = str_of(&o["id"]).to_owned();
                    let pick_key = key.clone();
                    let checked = chosen.as_deref() == Some(oid.as_str());
                    list = list.child(
                        RadioItem::new(str_of(&o["label"]).to_owned(), checked)
                            .on_select_tx(move |s: &mut State, _: &mut Tx| {
                                set_picked(s, &pick_key, vec![oid.clone()])
                            })
                            .build(k)
                            .key(format!("option-{id}-{fid}-{}", str_of(&o["id"]))),
                    );
                }
                section(k, p, &label, list)
            }
            kind => {
                let secure = kind == "password";
                let field_label = str_of(&field["label"]);
                let placeholder = if secure { "" } else { field_label };
                section(
                    k,
                    p,
                    &label,
                    input(s, k, &key, field_label, placeholder, secure),
                )
            }
        };
        body = body.child(control);
        if let Some(error) = field["error"].as_str().filter(|error| !error.is_empty()) {
            body = body.child(
                text(error.to_owned())
                    .key(format!("field-error-{id}-{fid}"))
                    .font(k.ty.small)
                    .color(p.error)
                    .wrap()
                    .role("alert"),
            );
        }
    }
    let ready = form_values(s, it, id).is_some();
    if !ready {
        body = body.child(caption(
            k,
            p,
            s.tr("interaction.form_incomplete").to_owned(),
        ));
    }
    let mut buttons = action_row();
    if let Some(actions) = form_actions(it) {
        // The first submit action is the default and the only primary button.
        let default = actions
            .iter()
            .position(|action| action.role == FormActionRole::Submit);
        for (index, action) in actions.into_iter().enumerate() {
            let variant = match action.role {
                FormActionRole::Submit if Some(index) == default => Variant::Primary,
                FormActionRole::Back => Variant::Ghost,
                _ => Variant::Secondary,
            };
            let blocked = action.role == FormActionRole::Submit && !ready;
            let key = format!("form-action-{id}-{}", action.id);
            let (interaction, request, label) = (id.to_owned(), it.clone(), action.label.clone());
            buttons = buttons.child(
                Button::new(&label)
                    .variant(variant)
                    .disabled(blocked)
                    .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                        if let Some(value) =
                            form_action_response(s, &request, &interaction, &action)
                        {
                            s.dispatch(respond(&interaction, value), tx)
                        }
                    })
                    .build(k)
                    .key(key),
            );
        }
        return body.child(buttons);
    }
    let submit = it["submit_label"]
        .as_str()
        .unwrap_or(s.tr("interaction.submit"));
    let (interaction, request) = (id.to_owned(), it.clone());
    body.child(
        buttons.child(
            Button::new(submit)
                .variant(Variant::Primary)
                .disabled(!ready)
                .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                    if let Some(value) = form_values(s, &request, &interaction) {
                        s.dispatch(respond(&interaction, value), tx)
                    }
                })
                .build(k)
                .key(format!("submit-{id}")),
        ),
    )
}

fn choice(s: &State, k: &'static Kit, p: Paper, it: &Value, id: &str) -> El {
    let multi = it["multi"].as_bool().unwrap_or(false);
    let ready = !picked(s, id).is_empty();
    let interaction = id.to_owned();
    col()
        .w_full()
        .gap(10.0)
        .children(prompt(it).map(|prompt| text(prompt).font(k.ty.ui).color(p.text).wrap()))
        .child(options(s, k, &it["options"], multi, id, id))
        .child(
            action_row().child(
                Button::new(s.tr("interaction.submit"))
                    .variant(Variant::Primary)
                    .disabled(!ready)
                    .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                        let selected = picked(s, &interaction).to_vec();
                        if !selected.is_empty() {
                            s.dispatch(respond(&interaction, json!({ "selected": selected })), tx)
                        }
                    })
                    .build(k)
                    .key(format!("submit-{id}")),
            ),
        )
}

fn elicitation_content(s: &State, it: &Value, id: &str) -> Option<Value> {
    let schema = &it["requestedSchema"];
    let required: Vec<&str> = schema["required"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect();
    let mut content = Map::new();
    for (name, prop) in schema["properties"].as_object().into_iter().flatten() {
        let key = format!("{id}:{name}");
        let value = match str_of(&prop["type"]) {
            "boolean" => picked(s, &key)
                .first()
                .map(|v| json!(v == "true"))
                .or_else(|| prop["default"].as_bool().map(Value::Bool)),
            "number" | "integer" => {
                let t = field_text(s, &key);
                let t = t.trim();
                if t.is_empty() {
                    prop["default"].as_f64().map(|n| json!(n))
                } else if let Ok(n) = t.parse::<i64>() {
                    Some(json!(n))
                } else {
                    t.parse::<f64>().ok().map(|n| json!(n))
                }
            }
            _ if prop["enum"].is_array() => picked(s, &key)
                .first()
                .cloned()
                .or_else(|| prop["default"].as_str().map(str::to_owned))
                .map(Value::String),
            _ => Some(field_text(s, &key))
                .filter(|t| !t.is_empty())
                .map(Value::String)
                .or_else(|| prop["default"].as_str().map(|d| json!(d))),
        };
        match value {
            Some(v) => {
                content.insert(name.clone(), v);
            }
            None if required.contains(&name.as_str()) => return None,
            None => {}
        }
    }
    Some(Value::Object(content))
}

fn elicitation(s: &State, k: &'static Kit, p: Paper, it: &Value, id: &str) -> El {
    let schema = &it["requestedSchema"];
    let mut body = col().w_full().gap(12.0);
    if let Some(message) = it["message"].as_str() {
        body = body.child(text(message.to_owned()).font(k.ty.ui).color(p.text).wrap());
    }
    let required: Vec<&str> = schema["required"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect();
    for (name, prop) in schema["properties"].as_object().into_iter().flatten() {
        let key = format!("{id}:{name}");
        let mut label = prop["title"].as_str().unwrap_or(name).to_owned();
        if required.contains(&name.as_str()) {
            label = format!("{label} · {}", s.tr("interaction.required"));
        }
        let control = if prop["type"] == "boolean" {
            let on = picked(s, &key)
                .first()
                .map(|v| v == "true")
                .or_else(|| prop["default"].as_bool())
                .unwrap_or(false);
            bool_switch(k, &label, on, key.clone(), format!("option-{id}-{name}"))
        } else if let Some(values) = prop["enum"].as_array() {
            let opts: Vec<Value> = values
                .iter()
                .map(|v| json!({ "id": display(v), "label": display(v) }))
                .collect();
            section(
                k,
                p,
                &label,
                options(
                    s,
                    k,
                    &Value::Array(opts),
                    false,
                    &key,
                    &format!("{id}-{name}"),
                ),
            )
        } else {
            section(
                k,
                p,
                &label,
                input(
                    s,
                    k,
                    &key,
                    &label,
                    prop["description"].as_str().unwrap_or(""),
                    false,
                ),
            )
        };
        body = body.child(control);
    }
    let ready = elicitation_content(s, it, id).is_some();
    let (accept, decline, cancel, request) =
        (id.to_owned(), id.to_owned(), id.to_owned(), it.clone());
    body.child(
        action_row()
            .child(
                Button::new(s.tr("interaction.cancel"))
                    .variant(Variant::Ghost)
                    .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                        s.dispatch(respond(&cancel, json!({ "action": "cancel" })), tx)
                    })
                    .build(k)
                    .key(format!("cancel-{id}")),
            )
            .child(
                Button::new(s.tr("interaction.decline"))
                    .variant(Variant::Secondary)
                    .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                        s.dispatch(respond(&decline, json!({ "action": "decline" })), tx)
                    })
                    .build(k)
                    .key(format!("decline-{id}")),
            )
            .child(
                Button::new(s.tr("interaction.accept"))
                    .variant(Variant::Primary)
                    .disabled(!ready)
                    .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                        if let Some(content) = elicitation_content(s, &request, &accept) {
                            s.dispatch(
                                respond(&accept, json!({ "action": "accept", "content": content })),
                                tx,
                            )
                        }
                    })
                    .build(k)
                    .key(format!("submit-{id}")),
            ),
    )
}

fn str_of(v: &Value) -> &str {
    v.as_str().unwrap_or("")
}

/// The request's prompt, unless it only repeats the card's title above it.
fn prompt(it: &Value) -> Option<String> {
    let prompt = str_of(&it["prompt"]).trim();
    (!prompt.is_empty() && prompt != str_of(&it["title"]).trim()).then(|| prompt.to_owned())
}

/// A JSON scalar as text: strings without quotes, anything else as JSON.
fn display(v: &Value) -> String {
    match v {
        Value::String(t) => t.clone(),
        Value::Null => String::new(),
        other => other.to_string(),
    }
}

fn field_text(s: &State, key: &str) -> String {
    s.fields
        .get(key)
        .map(|edit| edit.text.clone())
        .unwrap_or_default()
}

fn picked<'a>(s: &'a State, key: &str) -> &'a [String] {
    s.selected.get(key).map(Vec::as_slice).unwrap_or(&[])
}

fn set_picked(s: &mut State, key: &str, values: Vec<String>) {
    s.selected.insert(key.to_owned(), values);
}

fn toggle_picked(s: &mut State, key: &str, value: &str) {
    let list = s.selected.entry(key.to_owned()).or_default();
    match list.iter().position(|v| v == value) {
        Some(at) => {
            list.remove(at);
        }
        None => list.push(value.to_owned()),
    }
}

fn caption(k: &Kit, p: Paper, t: String) -> El {
    text(t).font(k.ty.small).color(p.muted).wrap()
}

/// A text field bound to `State::fields[key]`, masked when `secure`.
fn input(s: &State, k: &Kit, key: &str, label: &str, placeholder: &str, secure: bool) -> El {
    let blank = TextEdit::new("");
    let edit = s.fields.get(key).unwrap_or(&blank);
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
    if secure {
        field = field.secure();
    }
    paper::text_field(k, edit.focused, field)
        .pl(8.0)
        .key(format!("field-{key}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn typed(fields: Value) -> PermissionPresentationV1 {
        let mut raw =
            json!({"version":1,"label":"label","amendment_allowed":true,"confirmation_only":false});
        raw.as_object_mut()
            .unwrap()
            .extend(fields.as_object().unwrap().clone());
        serde_json::from_value(raw).unwrap()
    }

    fn file(scope: Value) -> Value {
        json!({"file":{"kind":"write","intent":"mutation","row_count":1,"scope":scope,
            "preview":{"path":"a.txt","path_basename_start":0,"path_source_truncated":false,
                "lines":[{"op":"addition","new_line":1,"text":"x"}],"additions":1,"deletions":0,"truncated":false}}})
    }

    #[test]
    fn always_scope_names_the_exact_grant_like_the_tui() {
        let s = State::default();
        let label = |fields| always_scope(&s, &typed(fields));
        assert_eq!(
            label(json!({"command":"touch a"})).as_deref(),
            Some("Always allow stops asking for this exact command.")
        );
        assert_eq!(
            label(json!({"command":"touch a","tool_arguments_preview":"{}"})).as_deref(),
            Some("Always allow stops asking for this MCP tool.")
        );
        assert_eq!(
            label(json!({"command":null})).as_deref(),
            Some("Always allow stops asking for this kind of request.")
        );
        assert_eq!(
            label(
                json!({"desktop":{"access":"input","grant_target":"buildbox/org.example.Editor"}})
            )
            .as_deref(),
            Some(
                "Always allow lets Reirin send input to buildbox/org.example.Editor without asking."
            )
        );
        assert_eq!(
            label(json!({"desktop":{"access":"observe","grant_target":"box/\u{1b}[31mapp"}}))
                .as_deref(),
            Some("Always allow stops asking for this desktop app.")
        );
        assert_eq!(
            label(file(json!({"kind":"workspace_files","tail":null}))).as_deref(),
            Some("Always allow stops asking for changes to files in this workspace.")
        );
        assert_eq!(
            label(file(json!({"kind":"external_tree","tail":"/shared/tree"}))).as_deref(),
            Some("Always allow stops asking for files under /shared/tree.")
        );
    }

    fn permission_interaction(presentation: Value) -> Value {
        json!({"interaction_id":"p","kind":"permission","title":"Permission needed",
            "origin":{"kind":"root"},"created_at_ms":1,
            "action":{"tool":"shell","summary":"shell.run touch a","detail":"{}","targets":[]},
            "risk_markers":[],"presentation":presentation,
            "choices":[{"id":"once","label":"Allow once","scope":"once"},
                {"id":"always","label":"Allow for session","scope":"always"},
                {"id":"deny","label":"Reject","scope":"deny"}]})
    }

    fn render(state: State) -> rune::Runtime<State> {
        let mut rt = rune::Runtime::new(
            state,
            |s: &State, _: &mut rune::Cx<State>| {
                let k = theme::kit(false, theme::Motion::Off);
                view(s, k, theme::paper(false)).unwrap_or_else(col)
            },
            (1100.0, 1400.0),
            rune::Env::new(false, 1.0),
        );
        rt.frame(0.0);
        rt
    }

    fn state_with(interaction: Value) -> State {
        let mut state = State::default();
        state.active = Some("s".into());
        state.sessions.entry("s".into()).or_default().snapshot =
            Some(json!({"interactions":[interaction]}));
        state
    }

    fn label(rt: &rune::Runtime<State>, key: &str) -> Option<String> {
        rt.elements()
            .into_iter()
            .find(|element| element.key.as_deref() == Some(key))
            .and_then(|element| element.label)
    }

    #[test]
    fn command_and_root_request_stay_visible_while_secondary_details_fold() {
        let mut interaction =
            permission_interaction(json!({"version":1,"label":"shell.run touch a",
            "amendment_allowed":true,"confirmation_only":false,"command":"touch a",
            "root_request":"Create the marker","request_id":3,
            "explanation":"The command creates an empty marker."}));
        interaction["turn_id"] = json!("42");
        let mut rt = render(state_with(interaction));
        assert!(rt.find("permission-command-p").is_some());
        assert!(rt.find("permission-root-p").is_some());
        assert!(rt.find("field-p:feedback").is_some());
        assert_eq!(
            label(&rt, "pending-choice-always").as_deref(),
            Some("Always allow")
        );
        assert_eq!(
            label(&rt, "permission-scope-p").as_deref(),
            Some("Always allow stops asking for this exact command.")
        );
        assert!(rt.find("permission-operation-p").is_none());
        assert!(rt.find("permission-explanation-p").is_none());
        let (x, y) = rt.find("interaction-details/p").unwrap();
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        rt.frame(1.0 / 60.0);
        assert!(rt.find("permission-operation-p").is_some());
        assert!(rt.find("permission-explanation-p").is_some());
        assert!(rt.find("permission-command-p").is_some());
        assert!(rt.find("pending-choice-once").is_some());
    }

    #[test]
    fn confirmation_only_offers_confirm_and_a_deny_that_responds_rather_than_cancels() {
        let mut interaction = permission_interaction(json!({"version":1,"label":"Remember rule",
            "amendment_allowed":false,"confirmation_only":true}));
        interaction["choices"] = json!([{"id":"once","label":"Allow once","scope":"once"},
            {"id":"deny","label":"Reject","scope":"deny"}]);
        let mut state = state_with(interaction);
        let worker = crate::app::TestWorker::attach(&mut state);
        let mut rt = render(state);
        assert!(rt.find("field-p:feedback").is_none());
        assert_eq!(
            label(&rt, "pending-choice-once").as_deref(),
            Some("Confirm")
        );
        assert_eq!(label(&rt, "pending-choice-deny").as_deref(), Some("Reject"));
        for (key, method, value) in [
            (
                "pending-choice-deny",
                "_reirin/interaction/respond",
                Some(json!({"choice_id":"deny"})),
            ),
            ("cancel-p", "_reirin/interaction/cancel", None),
        ] {
            let (x, y) = rt.find(key).unwrap_or_else(|| panic!("missing {key}"));
            rt.pointer_down(x, y);
            rt.pointer_up(x, y);
            rt.frame(1.0 / 60.0);
            let (sent, params) = worker.take_request();
            assert_eq!(sent, method, "{key}");
            assert_eq!(params["interaction_id"], "p");
            // An unamended answer omits `feedback` entirely; the host rejects a null.
            assert_eq!(params.get("value").cloned(), value, "{key}");
        }
    }

    #[test]
    fn absent_and_future_presentations_render_the_generic_action() {
        for presentation in [Value::Null, json!({"version":2,"label":"future"})] {
            let interaction = permission_interaction(presentation);
            let rt = render(state_with(interaction));
            assert!(rt.find("permission-command-p").is_none());
            assert_eq!(
                label(&rt, "pending-choice-always").as_deref(),
                Some("Allow for session")
            );
            assert!(rt.find("field-p:feedback").is_some());
        }
    }

    #[test]
    fn the_queue_shows_one_card_and_brings_another_forward_on_click() {
        let mut second = permission_interaction(Value::Null);
        second["interaction_id"] = json!("q");
        second["title"] = json!("Second");
        let mut state = State::default();
        state.active = Some("s".into());
        state.sessions.entry("s".into()).or_default().snapshot =
            Some(json!({"interactions":[permission_interaction(Value::Null), second]}));
        let mut rt = render(state);
        assert!(rt.find("interaction-p").is_some());
        assert!(rt.find("interaction-q").is_none());
        let (x, y) = rt.find("interaction-waiting-q").unwrap();
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        rt.frame(1.0 / 60.0);
        assert!(rt.find("interaction-q").is_some());
        assert!(rt.find("interaction-waiting-p").is_some());
    }

    #[test]
    fn an_unknown_kind_reads_as_words_with_its_record_behind_details() {
        let rt = render(state_with(
            json!({"interaction_id":"u","kind":"future_kind",
            "title":"Something new","origin":{"kind":"root"},"prompt":"Pick a path"}),
        ));
        assert!(rt.find("interaction-raw-u").is_none());
        assert!(rt.find("cancel-u").is_some());
        assert_eq!(
            label(&rt, "interaction-details/u").as_deref(),
            Some("Details")
        );
    }

    #[test]
    fn a_prompt_that_repeats_the_title_is_said_once() {
        let title = "reirin update available  736d3401dcd3 → 7fc6b35948eb";
        // Before the fix the choice card drew the title twice: heading, then prompt.
        for prompt in [title, "Pick one to continue."] {
            let rt = render(state_with(json!({"interaction_id":"c","kind":"choice",
                "title":title,"prompt":prompt,"origin":{"kind":"root"},"multi":false,
                "options":[{"id":"later","label":"Later"}]})));
            let drawn: Vec<String> = rt.elements().into_iter().filter_map(|e| e.text).collect();
            for said in [title, prompt] {
                let count = drawn.iter().filter(|t| t.as_str() == said).count();
                assert_eq!(count, 1, "{said}: {drawn:?}");
            }
        }
    }
}

#[cfg(test)]
mod form_tests {
    use super::*;

    fn form_state(actions: Option<Value>) -> State {
        let mut interaction = json!({"interaction_id":"f","kind":"form","title":"Provider",
            "origin":{"kind":"root"},"created_at_ms":1,"submit_label":"Continue",
            "fields":[{"id":"name","label":"Name","type":"text","required":true}]});
        if let Some(actions) = actions {
            interaction["actions"] = actions;
        }
        let mut state = State::default();
        state.active = Some("s".into());
        state.sessions.entry("s".into()).or_default().snapshot =
            Some(json!({"interactions":[interaction]}));
        state
    }

    fn render(state: State) -> rune::Runtime<State> {
        let mut rt = rune::Runtime::new(
            state,
            |s: &State, _: &mut rune::Cx<State>| {
                let k = theme::kit(false, theme::Motion::Off);
                view(s, k, theme::paper(false)).unwrap_or_else(col)
            },
            (1100.0, 1400.0),
            rune::Env::new(false, 1.0),
        );
        rt.frame(0.0);
        rt
    }

    fn press(rt: &mut rune::Runtime<State>, key: &str) {
        let (x, y) = rt.find(key).unwrap_or_else(|| panic!("missing {key}"));
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        rt.frame(1.0 / 60.0);
    }

    #[test]
    fn form_actions_render_in_order_and_answer_with_their_id() {
        let mut state = form_state(Some(json!([
            {"id":"back","label":"Back","role":"back"},
            {"id":"next","label":"Continue","role":"submit"}])));
        let worker = crate::app::TestWorker::attach(&mut state);
        let mut rt = render(state);
        assert!(
            rt.find("submit-f").is_none(),
            "actions replace the single submit"
        );
        let (back_x, _) = rt.find("form-action-f-back").unwrap();
        let (next_x, _) = rt.find("form-action-f-next").unwrap();
        assert!(back_x < next_x, "host order");
        // Submit needs the required field; Back sends what is collected without it.
        press(&mut rt, "form-action-f-next");
        assert!(rt.state.error.is_none());
        press(&mut rt, "form-action-f-back");
        let (method, params) = worker.take_request();
        assert_eq!(method, "_reirin/interaction/respond");
        // Back carries the current partial values unchecked, here the empty required name.
        assert_eq!(
            params["value"],
            json!({"values":{"name":""},"action":"back"})
        );
    }

    #[test]
    fn submit_action_sends_values_once_required_fields_are_filled() {
        let mut state = form_state(Some(
            json!([{"id":"next","label":"Continue","role":"submit"}]),
        ));
        let worker = crate::app::TestWorker::attach(&mut state);
        state.fields.insert("f:name".into(), TextEdit::new("work"));
        let mut rt = render(state);
        press(&mut rt, "form-action-f-next");
        let (_, params) = worker.take_request();
        assert_eq!(
            params["value"],
            json!({"values":{"name":"work"},"action":"next"})
        );
    }

    #[test]
    fn forms_without_actions_keep_one_submit_and_send_no_action() {
        let mut state = form_state(None);
        let worker = crate::app::TestWorker::attach(&mut state);
        state.fields.insert("f:name".into(), TextEdit::new("work"));
        let mut rt = render(state);
        press(&mut rt, "submit-f");
        let (_, params) = worker.take_request();
        assert_eq!(params["value"], json!({"values":{"name":"work"}}));
    }
}

#[cfg(test)]
mod retry_tests {
    use super::*;

    fn form(id: &str, retry_of: Option<&str>) -> Value {
        let mut form = json!({"interaction_id":id,"kind":"form","title":"Add provider",
            "origin":{"kind":"root"},"created_at_ms":1,"submit_label":"Continue",
            "fields":[{"id":"url","label":"Base URL","type":"text","required":true},
                {"id":"key","label":"API key","type":"password","required":true}]});
        if let Some(previous) = retry_of {
            form["retry_of"] = json!(previous);
            form["fields"][0]["error"] = json!("Enter a valid URL");
        }
        form
    }

    fn show(state: &mut State, interactions: Value) {
        state.sessions.entry("s".into()).or_default().snapshot =
            Some(json!({"interactions":interactions}));
        state.prepare_fields();
    }

    fn answered(state: &mut State) {
        state
            .fields
            .get_mut("first:url")
            .unwrap()
            .replace_text("htp://bad");
        state
            .fields
            .get_mut("first:key")
            .unwrap()
            .replace_text("sk-secret");
        let worker = crate::app::TestWorker::attach(state);
        state.dispatch(
            Action::Respond {
                interaction_id: "first".into(),
                value: json!({"values":{"url":"htp://bad","key":"sk-secret"}}),
            },
            &mut Tx::default(),
        );
        let _ = worker.take_request();
    }

    fn setup() -> State {
        let mut state = State::default();
        state.active = Some("s".into());
        show(&mut state, json!([form("first", None)]));
        answered(&mut state);
        state
    }

    #[test]
    fn a_retried_form_takes_over_local_edits_with_secrets_still_masked() {
        let mut state = setup();
        show(&mut state, json!([form("first", None)]));
        show(&mut state, json!([]));
        show(&mut state, json!([form("second", Some("first"))]));
        assert_eq!(state.fields["second:url"].text, "htp://bad");
        assert_eq!(state.fields["second:key"].text, "sk-secret");
        assert!(
            state.fields["second:key"].is_secure(),
            "masked buffers stay masked"
        );
        assert!(!state.fields.contains_key("first:key"));
    }

    #[test]
    fn an_unrelated_opening_or_cancel_drops_retained_edits() {
        let mut state = setup();
        show(&mut state, json!([form("other", None)]));
        show(&mut state, json!([form("second", Some("first"))]));
        assert_eq!(
            state.fields["second:key"].text, "",
            "falls back to defaults"
        );

        let mut state = setup();
        let worker = crate::app::TestWorker::attach(&mut state);
        state.dispatch(
            Action::CancelInteraction("first".into()),
            &mut Tx::default(),
        );
        let _ = worker.take_request();
        show(&mut state, json!([form("second", Some("first"))]));
        assert_eq!(state.fields["second:key"].text, "");
    }

    #[test]
    fn retried_fields_show_the_host_error() {
        let mut state = State::default();
        state.active = Some("s".into());
        show(&mut state, json!([form("second", Some("first"))]));
        let mut rt = rune::Runtime::new(
            state,
            |s: &State, _: &mut rune::Cx<State>| {
                let k = theme::kit(false, theme::Motion::Off);
                view(s, k, theme::paper(false)).unwrap_or_else(col)
            },
            (1100.0, 1400.0),
            rune::Env::new(false, 1.0),
        );
        rt.frame(0.0);
        assert!(rt.find("field-error-second-url").is_some());
        assert!(rt.find("field-error-second-key").is_none());
    }
}
