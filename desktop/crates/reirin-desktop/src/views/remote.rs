//! Remote machines: every daemon signed in to the same gateway account, as the local daemon
//! lists them (`_reirin/remote/machines`, kept current by `remote_changed`), online first.
//! An online machine connects with one click; a row menu forgets one. Signed out, the page is
//! one Sign in; with remote access off or this machine forgotten, one note turns it back on.
//! Every product call goes to the local daemon (architecture D4); the view keeps only the
//! pending Forget confirmation in `fields` and open row menus in `expanded`.
use std::time::{SystemTime, UNIX_EPOCH};

use rune::{El, LiveRegion, ScrollSpec, Tx, col, el, icon, row, text};
use rune_kit::{Kit, Menu, MenuItem, Placement, Switch};
use serde_json::{Value, json};

use super::paper::{self, Button, CardTone, IconButton, PillTone, Size, Variant};
use super::shell::MACHINE;
use crate::app::{Action, State};
use crate::{i18n::trf, theme};

const FORGET: &str = "ui:remote_forget";
const MACHINES: &str = "_reirin/remote/machines";
const SETTINGS_SET: &str = "_reirin/settings/set";
fn menu_key(id: &str) -> String {
    format!("remote-menu:{id}")
}

fn field<'a>(s: &'a State, key: &str) -> &'a str {
    s.fields.get(key).map_or("", |edit| edit.text.as_str())
}
fn set(s: &mut State, tx: &mut Tx, key: &str, value: impl Into<String>) {
    s.dispatch(
        Action::SetField {
            key: key.into(),
            text: value.into(),
        },
        tx,
    );
}
fn request(method: &str, params: Value) -> Action {
    Action::Request {
        method: method.into(),
        params,
    }
}
fn busy(s: &State, method: &str) -> bool {
    s.in_flight.contains(method)
}
fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as i64)
}

/// The daemon's account state from the last machines result or `remote_changed`; `None`
/// before either arrived.
fn access_state(s: &State) -> Option<&str> {
    s.remote["access_state"].as_str()
}
fn signed_out(s: &State) -> bool {
    s.remote["signed_in"] == false || access_state(s) == Some("signed_out")
}
/// Connecting out needs this machine's own key in the account list: a forgotten or never
/// enrolled machine is refused by the daemon, so its rows offer no Connect.
fn enrolled(s: &State) -> bool {
    s.daemon.machines.iter().any(|m| m["this_machine"] == true)
}
/// `_reirin/settings/set` turning `remote_access` on, which also re-enrolls a forgotten
/// machine.
fn enable_access() -> Action {
    request(
        SETTINGS_SET,
        json!({"scope": "profile", "id": "remote_access", "value": true}),
    )
}
/// Opens the Sign-in sheet; disabled while a login is already in flight.
fn sign_in(s: &State) -> Option<Action> {
    (!busy(s, super::account::LOGIN)).then_some(Action::SignIn)
}

fn machine_icon(color: rune::Color) -> El {
    icon(&MACHINE, 17.0).color(color).a11y_hidden()
}
fn body(k: &Kit, value: &str) -> El {
    text(value)
        .font(k.ty.ui)
        .color(k.c.text_base)
        .wrap()
        .shrink()
}
fn muted(k: &Kit, value: &str) -> El {
    text(value)
        .font(k.ty.ui)
        .color(k.c.text_muted)
        .wrap()
        .shrink()
}
fn small(k: &Kit, value: &str) -> El {
    muted(k, value).font(k.ty.text_small)
}

fn ago(s: &State, at_ms: i64) -> String {
    let minutes = (now_ms() - at_ms).max(0) / 60_000;
    if minutes < 1 {
        s.tr("time.just_now").to_owned()
    } else if minutes < 60 {
        trf(
            &s.locale,
            "time.minutes_ago",
            &[("n", &minutes.to_string())],
        )
    } else if minutes < 24 * 60 {
        trf(
            &s.locale,
            "time.hours_ago",
            &[("n", &(minutes / 60).to_string())],
        )
    } else {
        trf(
            &s.locale,
            "time.days_ago",
            &[("n", &(minutes / (24 * 60)).to_string())],
        )
    }
}
/// The operating system by its product name; an unknown tag shows nothing rather than a wire
/// value.
fn platform(s: &State, tag: &str) -> Option<&'static str> {
    match tag {
        "linux" => Some(s.tr("remote.platform_linux")),
        "macos" => Some(s.tr("remote.platform_macos")),
        "windows" => Some(s.tr("remote.platform_windows")),
        _ => None,
    }
}
fn presence(s: &State, k: &Kit, online: bool) -> El {
    // Online is a filled dot, offline a hollow ring: they differ by shape, not only by hue.
    let (label, dot) = if online {
        (
            s.tr("remote.online"),
            paper::status_dot(k, PillTone::Success),
        )
    } else {
        (
            s.tr("remote.offline"),
            el().size(6.0, 6.0)
                .radius(3.0)
                .border(theme::layout::HAIRLINE, k.c.text_muted),
        )
    };
    row()
        .center_y()
        .gap(6.0)
        .child(dot.a11y_hidden())
        .child(small(k, label))
        .role("status")
        .label(label)
}

/// Whether this page already explains the current error inline, so the shell's banner leaves
/// it out.
pub(super) fn claims_error(s: &State) -> bool {
    matches!(
        s.error_code.as_deref(),
        Some(
            "remote_offline"
                | "gateway_unreachable"
                | "remote_auth"
                | "remote_signed_out"
                | "remote_forbidden"
        )
    )
}

/// Remote-specific errors with what to do next. Other errors belong to the shell's error line.
fn guidance(s: &State, k: &Kit) -> Option<El> {
    let code = s.error_code.as_deref()?;
    let (title, guide, action) = match code {
        "remote_offline" => (
            s.tr("error.remote_offline"),
            s.tr("remote.guide_offline"),
            Some((s.tr("common.retry"), Some(request(MACHINES, json!({}))))),
        ),
        "gateway_unreachable" => (
            s.tr("remote.gateway_unreachable"),
            s.tr("account.gateway_unreachable"),
            Some((s.tr("common.retry"), Some(request(MACHINES, json!({}))))),
        ),
        "remote_auth" => (
            s.tr("error.remote_auth"),
            s.tr("remote.guide_auth"),
            Some((s.tr("remote.sign_in"), sign_in(s))),
        ),
        // The signed-out page already is the explanation.
        "remote_signed_out" if signed_out(s) => return None,
        "remote_signed_out" => (
            s.tr("error.remote_signed_out"),
            s.tr("remote.guide_signed_out"),
            Some((s.tr("remote.sign_in"), sign_in(s))),
        ),
        "remote_forbidden" => (
            s.tr("error.remote_forbidden"),
            s.tr("remote.guide_forbidden"),
            None,
        ),
        _ => return None,
    };
    Some(
        paper::callout(
            k,
            PillTone::Danger,
            Some(title.to_owned()),
            col()
                .w_full()
                .gap(8.0)
                .child(body(k, guide).w_full())
                .children(action.map(|(label, action)| {
                    row().child(
                        Button::new(label)
                            .dispatch(action)
                            .build(k)
                            .key("remote-error-action"),
                    )
                })),
        )
        .key("remote-error")
        .role("alert")
        .label(title)
        .live_region(LiveRegion::Assertive),
    )
}

/// Signed out: the whole page is one invitation to sign in.
fn signed_out_page(s: &State, k: &Kit) -> El {
    col()
        .key("remote-signed-out")
        .role("group")
        .label(s.tr("remote.signed_out_title"))
        .w_full()
        .gap(12.0)
        .pt(12.0)
        .child(machine_icon(k.c.text_muted))
        .child(paper::section_label(k, s.tr("remote.signed_out_title")))
        .child(muted(k, s.tr("remote.signed_out_body")).w_full())
        .child(
            row().pt(4.0).child(
                Button::new(s.tr("remote.sign_in"))
                    .variant(Variant::Primary)
                    .dispatch(sign_in(s))
                    .build(k)
                    .key("remote-sign-in"),
            ),
        )
}

/// Remote access off, or this machine forgotten: one note with the control that turns it
/// back on, above the list.
fn access_note(s: &State, k: &Kit) -> Option<El> {
    let pending = busy(s, SETTINGS_SET);
    let (key, title, detail, control) = match access_state(s)? {
        "disabled" => (
            "remote-access-off",
            s.tr("remote.access_off_title").to_owned(),
            s.tr("remote.access_off_body"),
            Switch::new(false)
                .label(s.tr("remote.access_switch"))
                .hide_label()
                .disabled(pending)
                .on_toggle_tx(|s: &mut State, tx| s.dispatch(enable_access(), tx))
                .build(k)
                .key("remote-access-switch"),
        ),
        "forgotten" => {
            let name = s.local_machine["name"]
                .as_str()
                .filter(|name| !name.is_empty())
                .unwrap_or_else(|| s.tr("remote.this_machine"));
            (
                "remote-forgotten",
                trf(&s.locale, "remote.forgotten_title", &[("name", name)]),
                s.tr("remote.forgotten_body"),
                Button::new(s.tr("remote.add_back"))
                    .dispatch((!pending).then(enable_access))
                    .build(k)
                    .key("remote-add-back"),
            )
        }
        _ => return None,
    };
    Some(
        paper::card(
            k,
            CardTone::Subtle,
            row()
                .w_full()
                .gap(16.0)
                .center_y()
                .child(
                    col()
                        .grow(1.0)
                        .min_w(0.0)
                        .gap(3.0)
                        .child(body(k, &title).font(k.ty.ui_medium).w_full())
                        .child(small(k, detail).w_full()),
                )
                .child(control),
        )
        .key(key)
        .role("group")
        .label(title.as_str())
        .w_full()
        .padding(14.0),
    )
}

fn machine_row(s: &State, k: &Kit, machine: &Value, layer: &mut Vec<El>) -> El {
    let id = machine["machine_id"].as_str().unwrap_or("");
    let name = machine["name"]
        .as_str()
        .filter(|name| !name.is_empty())
        .unwrap_or(id);
    let online = machine["online"].as_bool().unwrap_or(false);
    let this = machine["this_machine"] == true;
    let connectable = online && !this && enrolled(s);
    let mut facts = row()
        .center_y()
        .gap(8.0)
        .flex_wrap()
        .child(presence(s, k, online));
    if let Some(os) = machine["platform"]
        .as_str()
        .and_then(|tag| platform(s, tag))
    {
        facts = facts.child(small(k, os));
    }
    if this {
        facts = facts.child(small(k, s.tr("remote.this_machine")));
    } else if !online {
        let seen = match machine["last_seen_ms"].as_i64() {
            Some(at) => trf(&s.locale, "remote.last_seen", &[("time", &ago(s, at))]),
            None => s.tr("remote.last_seen_unknown").to_owned(),
        };
        facts = facts.child(small(k, &seen));
    }
    let connect = request("_reirin/remote/connect", json!({"machine_id": id}));
    let menu_open = s.expanded.contains(&menu_key(id));
    let forgetting = busy(s, "_reirin/remote/forget");
    let close_key = menu_key(id);
    let actions = trf(&s.locale, "remote.more_actions", &[("name", name)]);
    let mut menu = Menu::new(format!("remote-menu-{id}"))
        .open(menu_open)
        .placement(Placement::BottomEnd)
        .on_close(move |s: &mut State| {
            s.expanded.remove(&close_key);
        })
        .trigger(
            IconButton::new(&super::shell::MORE)
                .size(Size::Small)
                .label(actions.as_str())
                .help(actions.as_str())
                .expanded(menu_open)
                .dispatch(Action::ToggleBlock(menu_key(id)))
                .build(k)
                .key(format!("remote-more-{id}")),
        );
    if connectable {
        let action = connect.clone();
        menu = menu.item(
            MenuItem::new(s.tr("remote.connect"))
                .on_select_tx(move |s: &mut State, tx| s.dispatch(action.clone(), tx)),
        );
    }
    let owned = id.to_owned();
    menu = menu.item(
        MenuItem::new(s.tr("remote.forget"))
            .danger(true)
            .disabled(forgetting)
            .on_select_tx(move |s: &mut State, tx| set(s, tx, FORGET, owned.clone())),
    );
    let menu = super::motion::menu(k, menu, layer);
    let mut line = row()
        .w_full()
        .gap(12.0)
        .center_y()
        .child(machine_icon(if online {
            k.c.text_base
        } else {
            k.c.text_muted
        }))
        .child(
            col()
                .grow(1.0)
                .min_w(0.0)
                .gap(3.0)
                .child(
                    body(k, name)
                        .font(k.ty.ui_medium)
                        .color(if online {
                            k.c.text_base
                        } else {
                            k.c.text_muted
                        })
                        .w_full(),
                )
                .child(facts),
        );
    if connectable {
        line = line.child(
            Button::new(s.tr("remote.connect"))
                .variant(Variant::Secondary)
                .size(Size::Small)
                .help(s.tr("remote.connect_hint"))
                .on_press_tx({
                    let action = connect.clone();
                    move |s: &mut State, tx| s.dispatch(action.clone(), tx)
                })
                .build(k)
                .key(format!("remote-connect-{id}")),
        );
    }
    let open_key = menu_key(id);
    let line = line.child(menu);
    let line = if connectable {
        paper::list_row(k, false, line)
            .description(s.tr("remote.connect_hint"))
            .on_press_tx(move |s: &mut State, tx| s.dispatch(connect.clone(), tx))
    } else {
        line.px(8.0).py(4.0)
    };
    let mut item = col()
        .key(format!("remote-machine-{id}"))
        .role("listitem")
        .label(name)
        .w_full()
        .gap(8.0)
        .py(4.0)
        .on_secondary_press(move |s: &mut State, _, _tx: &mut Tx| {
            s.expanded.insert(open_key.clone());
        })
        .child(line);
    if !online {
        item = item.disabled(true);
    }
    if field(s, FORGET) == id {
        let title = trf(&s.locale, "remote.forget_title", &[("name", name)]);
        let owned = id.to_owned();
        let mut confirm = Button::new(s.tr("remote.forget"))
            .variant(Variant::Destructive)
            .disabled(forgetting);
        if !forgetting {
            confirm = confirm.on_press_tx(move |s: &mut State, tx| {
                s.dispatch(
                    request("_reirin/remote/forget", json!({"machine_id": owned})),
                    tx,
                );
                set(s, tx, FORGET, "");
            });
        }
        item = item.child(
            paper::inline_confirm(
                k,
                PillTone::Danger,
                col()
                    .w_full()
                    .gap(4.0)
                    .child(
                        text(title.as_str())
                            .font(k.ty.ui_medium)
                            .color(k.c.danger.fg)
                            .wrap()
                            .w_full(),
                    )
                    .child(body(k, s.tr("remote.forget_detail")).w_full()),
                confirm.key(format!("remote-forget-yes-{id}")),
                Button::new(s.tr("common.cancel"))
                    .variant(Variant::Ghost)
                    .key(format!("remote-forget-no-{id}"))
                    .on_press_tx(|s: &mut State, tx| set(s, tx, FORGET, "")),
            )
            .key(format!("remote-forget-confirm-{id}"))
            .role("alertdialog")
            .label(title.as_str())
            .description(s.tr("remote.forget_detail")),
        );
    }
    item
}

/// The account's machines in the daemon's order: online first, then by name.
fn machines(s: &State, k: &Kit, layer: &mut Vec<El>) -> El {
    // Rows keep their hover inset; the list bleeds by it so names line up with the heading.
    let mut list = col()
        .key("remote-machines")
        .role("list")
        .label(s.tr("remote.title"))
        .w_full()
        .mx(-8.0)
        .gap(2.0);
    for machine in &s.daemon.machines {
        list = list.child(machine_row(s, k, machine, layer));
    }
    let only_this = s.daemon.machines.iter().all(|m| m["this_machine"] == true);
    if only_this {
        let key = if s.remote.is_null() || busy(s, MACHINES) {
            "common.loading"
        } else {
            "remote.none"
        };
        list = list.child(
            muted(k, s.tr(key))
                .w_full()
                .px(10.0)
                .py(10.0)
                .key("remote-machines-empty"),
        );
    }
    list
}

pub fn render(s: &State, k: &Kit) -> El {
    let title = s.tr("remote.title");
    let mut layer = Vec::new();
    let mut content = col()
        .w_full()
        .gap(24.0)
        .max_w(theme::layout::READING_WIDTH)
        .self_center()
        .child(paper::page_header(
            k,
            title,
            Some(s.tr("remote.subtitle").to_owned()),
            Some(
                row()
                    .gap(8.0)
                    .center_y()
                    .child(
                        Button::new(s.tr("common.refresh"))
                            .variant(Variant::Quiet)
                            .dispatch((!busy(s, MACHINES)).then(|| request(MACHINES, json!({}))))
                            .build(k)
                            .key("remote-refresh"),
                    )
                    .child(
                        Button::new(s.tr("common.close"))
                            .variant(Variant::Quiet)
                            .dispatch(Action::Surface("transcript".into()))
                            .build(k)
                            .key("remote-close"),
                    ),
            ),
        ));
    if let Some(alert) = guidance(s, k) {
        content = content.child(alert);
    }
    if signed_out(s) {
        content = content.child(signed_out_page(s, k));
    } else {
        content = content
            .children(access_note(s, k))
            .child(machines(s, k, &mut layer));
    }
    col()
        .key("remote")
        .role("region")
        .label(title)
        .w_full()
        .h_full()
        .min_h(0.0)
        .child(
            col()
                .key("remote-scroll")
                .w_full()
                .grow(1.0)
                .min_h(0.0)
                .scroll(ScrollSpec {
                    stick_bottom: false,
                })
                .child(
                    col()
                        .w_full()
                        .px(theme::layout::GUTTER)
                        .py(28.0)
                        .child(content),
                ),
        )
        .children(layer)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn account() -> Vec<Value> {
        vec![
            json!({"machine_id":"self","name":"Laptop","platform":"macos","online":true,"this_machine":true}),
            json!({"machine_id":"build","name":"Build","platform":"linux","online":true,"this_machine":false}),
            json!({"machine_id":"old","name":"Old","platform":"windows","online":false,"this_machine":false,"last_seen_ms":1}),
        ]
    }

    fn runtime(state: State) -> rune::Runtime<State> {
        let mut runtime = rune::Runtime::new(
            state,
            |s, _| render(s, theme::kit(false, theme::Motion::Off)),
            (820.0, 900.0),
            rune::Env::new(false, 1.0),
        );
        runtime.frame(0.0);
        runtime
    }

    fn signed_in(machines: Vec<Value>, access: &str) -> State {
        let mut state = State::default();
        state.daemon.machines = machines;
        state.remote = json!({"signed_in": true, "remote_access": access == "enabled",
            "access_state": access});
        state
    }

    #[test]
    fn only_online_machines_other_than_this_one_connect() {
        let page = runtime(signed_in(account(), "enabled"));
        assert!(page.find("remote-connect-build").is_some());
        assert!(page.find("remote-connect-self").is_none());
        assert!(page.find("remote-connect-old").is_none());
        assert!(page.find("remote-sign-in").is_none());
        assert!(page.find("remote-access-off").is_none());
    }

    #[test]
    fn signed_out_is_one_sign_in_that_opens_the_sheet_without_a_session() {
        let mut state = State::default();
        state.remote =
            json!({"signed_in": false, "remote_access": true, "access_state": "signed_out"});
        let worker = crate::app::TestWorker::attach(&mut state);
        let mut page = runtime(state);
        assert!(page.find("remote-machines").is_none());
        let (x, y) = page.find("remote-sign-in").expect("Sign in");
        page.pointer_down(x, y);
        page.pointer_up(x, y);
        page.frame(1.0 / 60.0);
        assert_eq!(
            page.state.selected.get("ui:dialog"),
            Some(&vec!["sign_in".to_owned()])
        );
        assert!(
            worker.idle(),
            "the sheet asks for credentials before anything is sent"
        );
    }

    #[test]
    fn access_off_turns_back_on_from_its_switch() {
        let mut state = signed_in(account(), "disabled");
        let worker = crate::app::TestWorker::attach(&mut state);
        let mut page = runtime(state);
        assert!(page.find("remote-machines").is_some());
        let (x, y) = page.find("remote-access-switch").expect("switch");
        page.pointer_down(x, y);
        page.pointer_up(x, y);
        page.frame(1.0 / 60.0);
        assert_eq!(
            worker.take_request(),
            (
                SETTINGS_SET.to_owned(),
                json!({"scope": "profile", "id": "remote_access", "value": true})
            )
        );
    }

    #[test]
    fn a_forgotten_machine_cannot_connect_out_and_offers_add_back() {
        let others: Vec<Value> = account()
            .into_iter()
            .filter(|m| m["this_machine"] != true)
            .collect();
        let page = runtime(signed_in(others, "forgotten"));
        assert!(page.find("remote-add-back").is_some());
        assert!(page.find("remote-connect-build").is_none());
    }

    #[test]
    fn forget_confirms_before_it_revokes() {
        let mut state = signed_in(account(), "enabled");
        state
            .fields
            .insert(FORGET.into(), rune::TextEdit::new("build"));
        let worker = crate::app::TestWorker::attach(&mut state);
        let mut page = runtime(state);
        let (x, y) = page.find("remote-forget-yes-build").expect("confirm");
        page.pointer_down(x, y);
        page.pointer_up(x, y);
        page.frame(1.0 / 60.0);
        assert_eq!(
            worker.take_request(),
            (
                "_reirin/remote/forget".to_owned(),
                json!({"machine_id": "build"})
            )
        );
        assert!(page.find("remote-forget-confirm-build").is_none());
    }
}
