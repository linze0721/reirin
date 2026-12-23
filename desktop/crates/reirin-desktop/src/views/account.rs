//! The gateway account: the Sign-in sheet (`_reirin/auth/login`) and Settings › Account
//! (`_reirin/auth/status`, `_reirin/auth/logout`). Signing in never needs a session and never
//! touches the conversation; `auth_changed` keeps `State::daemon.auth` current. The password
//! and invite live only in their masked fields and are dropped the moment they are sent.
use rune::{El, LiveRegion, TextEdit, Tx, col, row, text};
use rune_kit::{ControlSize, Kit, Switch, TextInput};
use serde_json::{Map, Value, json};

use super::paper::{self, Button, Variant};
use crate::app::{Action, State};
use crate::interactions::{Modal, close_dialog, modal, remote_window};
use crate::theme::Paper;

pub(crate) const LOGIN: &str = "_reirin/auth/login";
pub(crate) const STATUS: &str = "_reirin/auth/status";
pub(crate) const LOGOUT: &str = "_reirin/auth/logout";

const ACCOUNT: &str = "account:name";
const PASSWORD: &str = "account:password";
const DEVICE: &str = "account:device";
const INVITE: &str = "account:invite";
/// Present while the sheet registers a new account with an invite code.
const REGISTER: &str = "account:register";
/// The refused attempt's message, and the field it belongs to (`account`, `password`,
/// `invite`), or empty for the sheet as a whole.
const ERROR: &str = "account:error";
const ERROR_AT: &str = "account:error_at";
/// Settings › Account's rejected sign-out.
const LOGOUT_ERROR: &str = "account:logout_error";

fn field<'a>(s: &'a State, key: &str) -> &'a str {
    s.fields.get(key).map_or("", |edit| edit.text.as_str())
}

pub(crate) fn signed_in(s: &State) -> bool {
    s.daemon.auth["signed_in"] == true
}

/// Opens the Sign-in sheet over the window with a fresh form: the device name starts as this
/// machine's name, the secrets start empty and masked.
pub(crate) fn open(s: &mut State) {
    let device = s.local_machine["name"].as_str().unwrap_or("").to_owned();
    for key in [ACCOUNT, ERROR, ERROR_AT] {
        s.fields.insert(key.into(), TextEdit::new(""));
    }
    s.fields.insert(DEVICE.into(), TextEdit::new(device));
    for key in [PASSWORD, INVITE] {
        s.fields.insert(key.into(), TextEdit::new("").secure());
    }
    s.selected.remove(REGISTER);
    s.selected
        .insert("ui:dialog".into(), vec!["sign_in".into()]);
}

/// Closes the sheet and drops everything typed into it.
fn close(s: &mut State) {
    close_dialog(s);
    for key in [ACCOUNT, PASSWORD, DEVICE, INVITE, ERROR, ERROR_AT] {
        s.fields.remove(key);
    }
    s.selected.remove(REGISTER);
}

/// Demo scenes over the fixture session: `` (empty), `error` (the fixture's refused
/// credentials, through the real submit and reply path), `pending` (sent, the daemon not yet
/// answered) and `register` (creating an account with an invite code).
pub(crate) fn demo(s: &mut State, scene: &str, tx: &mut Tx) {
    open(s);
    match scene {
        "error" => {
            // The device name keeps its prefilled machine name, as a user would leave it.
            fill(s, ACCOUNT, "demo");
            fill(s, PASSWORD, "fixture-only");
            submit(s, tx);
        }
        "pending" => {
            fill(s, ACCOUNT, "demo");
            s.in_flight.insert(LOGIN.into());
        }
        "register" => {
            s.selected.insert(REGISTER.into(), Vec::new());
            fill(s, ACCOUNT, "alex");
        }
        _ => {}
    }
}

fn fill(s: &mut State, key: &str, value: &str) {
    if let Some(edit) = s.fields.get_mut(key) {
        edit.replace_text(value);
    }
}

fn registering(s: &State) -> bool {
    s.selected.contains_key(REGISTER)
}

fn ready(s: &State) -> bool {
    !field(s, ACCOUNT).trim().is_empty()
        && !field(s, PASSWORD).is_empty()
        && (!registering(s) || !field(s, INVITE).trim().is_empty())
}

/// Sends the login with the typed credentials, then clears the secret fields: a refused
/// attempt asks for the password again rather than keeping it.
fn submit(s: &mut State, tx: &mut Tx) {
    if !ready(s) || s.in_flight.contains(LOGIN) {
        return;
    }
    let mut params = Map::new();
    params.insert("account".into(), json!(field(s, ACCOUNT).trim()));
    params.insert("password".into(), json!(field(s, PASSWORD)));
    let device = field(s, DEVICE).trim();
    if !device.is_empty() {
        params.insert("device_label".into(), json!(device));
    }
    if registering(s) {
        params.insert("invite_code".into(), json!(field(s, INVITE).trim()));
    }
    for key in [PASSWORD, INVITE] {
        if let Some(edit) = s.fields.get_mut(key) {
            edit.clear();
        }
    }
    s.fields.insert(ERROR.into(), TextEdit::new(""));
    s.fields.insert(ERROR_AT.into(), TextEdit::new(""));
    s.dispatch(
        Action::Request {
            method: LOGIN.into(),
            params: Value::Object(params),
        },
        tx,
    );
}

/// A successful login, status or logout reply.
pub(crate) fn apply(s: &mut State, method: &str, mut value: Value) {
    match method {
        LOGIN => {
            close(s);
            s.daemon.auth = json!({"signed_in": true, "account": value["account"]});
        }
        STATUS => {
            if let Some(object) = value.as_object_mut() {
                object.retain(|key, _| !key.starts_with("__client_"));
            }
            s.daemon.auth = value;
        }
        LOGOUT => {
            s.fields.remove(LOGOUT_ERROR);
            s.daemon.auth = json!({"signed_in": false});
        }
        _ => {}
    }
}

/// `auth_changed`: a completed sign-in elsewhere closes the open sheet.
pub(crate) fn changed(s: &mut State) {
    if signed_in(s)
        && s.selected
            .get("ui:dialog")
            .and_then(|d| d.first())
            .map(String::as_str)
            == Some("sign_in")
    {
        close(s);
    }
}

/// Settings › Account: who this daemon is signed in as, with Sign out; signed out, one
/// Sign in that opens the sheet. An environment-managed token may carry no account name.
pub(crate) fn settings_section(s: &State, k: &Kit) -> Vec<El> {
    let p = crate::theme::paper(k.dark);
    let mut out = vec![super::settings::heading(
        k,
        "settings-heading-account",
        s.tr("account.title"),
    )];
    let row_el = if signed_in(s) {
        let account = s.daemon.auth["account"]
            .as_str()
            .filter(|a| !a.is_empty())
            .unwrap_or(s.tr("account.managed"));
        let gateway = s.daemon.auth["gateway_url"].as_str().unwrap_or("");
        let busy = s.in_flight.contains(LOGOUT);
        super::settings::frame(
            k,
            "account",
            account,
            gateway,
            Button::new(s.tr("account.sign_out"))
                .variant(Variant::Secondary)
                .disabled(busy || remote_window())
                .on_press_tx(|s: &mut State, tx| {
                    s.dispatch(
                        Action::Request {
                            method: LOGOUT.into(),
                            params: json!({}),
                        },
                        tx,
                    )
                })
                .build(k)
                .key("account-sign-out"),
        )
    } else {
        super::settings::frame(
            k,
            "account",
            s.tr("account.signed_out"),
            s.tr("account.signed_out_body"),
            Button::new(s.tr("account.sign_in"))
                .variant(Variant::Primary)
                .on_press_tx(|s: &mut State, tx| s.dispatch(Action::SignIn, tx))
                .build(k)
                .key("account-sign-in"),
        )
    };
    out.push(row_el);
    let error = field(s, LOGOUT_ERROR);
    if !error.is_empty() {
        out.push(
            text(error)
                .key("account-error")
                .role("alert")
                .font(k.ty.small)
                .color(p.error)
                .w_full()
                .wrap(),
        );
    }
    out
}

/// A refused login or logout, shown beside its cause. The daemon's typed code picks the field;
/// an unknown code shows the daemon's own message on the sheet.
pub(crate) fn fail(s: &mut State, method: &str, message: &str) -> bool {
    if !matches!(method, LOGIN | LOGOUT) {
        return false;
    }
    // Claimed here, so no page reads it as its own error.
    let code = s.error_code.take().unwrap_or_else(|| message.to_owned());
    let (at, key) = match code.as_str() {
        "auth_invalid_credentials" => ("password", Some("account.invalid_credentials")),
        "auth_invite_invalid" => ("invite", Some("account.invite_invalid")),
        "gateway_unreachable" => ("", Some("account.gateway_unreachable")),
        "gateway_not_configured" => ("", Some("account.gateway_not_configured")),
        "remote_forbidden" => ("", Some("account.remote_forbidden")),
        _ => ("", None),
    };
    let text = key.map_or_else(|| message.to_owned(), |key| s.tr(key).to_owned());
    if method == LOGOUT {
        s.fields.insert(LOGOUT_ERROR.into(), TextEdit::new(text));
    } else {
        s.fields.insert(ERROR.into(), TextEdit::new(text));
        s.fields.insert(ERROR_AT.into(), TextEdit::new(at));
    }
    true
}

fn input(s: &State, k: &Kit, p: Paper, name: &str, key: &'static str, label: &str) -> El {
    let blank = TextEdit::new("");
    let edit = s.fields.get(key).unwrap_or(&blank);
    let error = (field(s, ERROR_AT) == name).then(|| field(s, ERROR));
    let mut input = TextInput::new(edit)
        .label(label)
        .width(None)
        .invalid(error.is_some())
        .disabled(s.in_flight.contains(LOGIN))
        .on_edit(move |s: &mut State| {
            s.fields
                .entry(key.into())
                .or_insert_with(|| TextEdit::new(""))
        })
        .on_submit(submit);
    if edit.is_secure() {
        input = input.secure();
    }
    col()
        .w_full()
        .gap(4.0)
        .child(text(label).font(k.ty.small_medium).color(p.secondary))
        .child(
            paper::text_field(k, edit.focused, input)
                .key(format!("sign-in-{name}"))
                .w_full(),
        )
        .children(error.map(|error| {
            text(error)
                .key(format!("sign-in-error-{name}"))
                .role("alert")
                .font(k.ty.small)
                .color(p.error)
                .w_full()
                .wrap()
        }))
}

/// The Sign-in sheet: account, password and device name, and an invite code when creating an
/// account. While the daemon answers, the fields lock and the primary button waits.
pub(crate) fn sign_in_sheet(s: &State, k: &'static Kit, p: Paper, layer: &mut Vec<El>) {
    let close_sheet: Box<dyn Fn(&mut State)> = Box::new(close);
    if remote_window() {
        // Login is local to each daemon; a relayed window cannot sign its target in.
        let actions = row().w_full().justify_end().child(
            Button::new(s.tr("common.close"))
                .variant(Variant::Primary)
                .on_press(close)
                .build(k)
                .key("sign-in-close"),
        );
        let body = text(s.tr("account.remote_forbidden"))
            .font(k.ty.ui.lh(20.0))
            .color(p.secondary)
            .wrap();
        return modal(
            k,
            p,
            layer,
            Modal {
                id: "sign-in-sheet",
                title: s.tr("account.sign_in_title"),
                description: s.tr("account.remote_forbidden"),
                width: 420.0,
                close: Some(close_sheet),
                header: None,
                actions: Some(actions),
            },
            body,
        );
    }
    let pending = s.in_flight.contains(LOGIN);
    let register = registering(s);
    let sheet_error = field(s, ERROR_AT).is_empty() && !field(s, ERROR).is_empty();
    let mut body = col().w_full().gap(14.0);
    if sheet_error {
        body = body.child(
            text(field(s, ERROR))
                .key("sign-in-error")
                .role("alert")
                .live_region(LiveRegion::Assertive)
                .font(k.ty.ui)
                .color(p.error)
                .w_full()
                .wrap(),
        );
    }
    body = body
        .child(input(s, k, p, "account", ACCOUNT, s.tr("account.account")))
        .child(input(
            s,
            k,
            p,
            "password",
            PASSWORD,
            s.tr("account.password"),
        ))
        .child(input(s, k, p, "device", DEVICE, s.tr("account.device")))
        .child(
            Switch::new(register)
                .label(s.tr("account.create"))
                .control_size(ControlSize::Small)
                .disabled(pending)
                .on_toggle(|s: &mut State| {
                    if s.selected.remove(REGISTER).is_none() {
                        s.selected.insert(REGISTER.into(), Vec::new());
                    }
                    if let Some(edit) = s.fields.get_mut(INVITE) {
                        edit.clear();
                    }
                    if field(s, ERROR_AT) == "invite" {
                        s.fields.insert(ERROR.into(), TextEdit::new(""));
                        s.fields.insert(ERROR_AT.into(), TextEdit::new(""));
                    }
                })
                .build(k)
                .key("sign-in-register"),
        );
    if register {
        body = body.child(input(s, k, p, "invite", INVITE, s.tr("account.invite")));
    }
    let primary = if pending {
        let label = s.tr(if register {
            "account.creating"
        } else {
            "account.signing_in"
        });
        Button::new(label).variant(Variant::Primary).disabled(true)
    } else {
        Button::new(s.tr(if register {
            "account.create"
        } else {
            "account.sign_in"
        }))
        .variant(Variant::Primary)
        .disabled(!ready(s))
        .on_press_tx(submit)
    };
    let actions = row()
        .w_full()
        .gap(8.0)
        .center_y()
        .justify_end()
        .child(
            Button::new(s.tr("common.cancel"))
                .variant(Variant::Ghost)
                .on_press(close)
                .build(k)
                .key("sign-in-cancel"),
        )
        .child(primary.build(k).key("sign-in-submit"));
    modal(
        k,
        p,
        layer,
        Modal {
            id: "sign-in-sheet",
            title: s.tr(if register {
                "account.register_title"
            } else {
                "account.sign_in_title"
            }),
            description: s.tr("account.sign_in_body"),
            width: 420.0,
            close: Some(close_sheet),
            header: None,
            actions: Some(actions),
        },
        col()
            .w_full()
            .gap(16.0)
            .child(
                text(s.tr("account.sign_in_body"))
                    .font(k.ty.ui.lh(20.0))
                    .color(p.secondary)
                    .wrap(),
            )
            .child(body),
    );
}
