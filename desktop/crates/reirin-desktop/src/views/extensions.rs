//! MCP servers and skills: desktop-native surfaces over the typed `_reirin/mcp/*` and
//! `_reirin/skills/list` methods. No slash text appears; the host's `/mcp` command runs behind
//! `_reirin/mcp/action` with its own gates.
//!
//! The MCP page keeps the servers catalog and the selected server's tools, resources and
//! prompts in `view_data`; form text, the selected server, the pending action, a pending
//! confirmation and inline errors live in `fields`; open row menus in `expanded`.
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use rune::{El, LiveRegion, ScrollSpec, TextEdit, Tx, col, row, text};
use rune_kit::{Kit, Menu, MenuItem, Placement, TextInput, glyphs};
use serde_json::{Value, json};

use super::paper::{self, Button, IconButton, PillTone, Segmented, Size, Variant};
use crate::app::{Action, State};
use crate::{i18n::trf, theme};

const CATALOG: &str = "_reirin/mcp/catalog";
const ACTION: &str = "_reirin/mcp/action";
const CONFIRM: &str = "_reirin/mcp/confirm";
const SKILLS: &str = "_reirin/skills/list";

/// The server whose tools, resources and prompts are shown.
const SELECTED: &str = "mcp:selected";
/// The add form's transport while it is open: `local` or `http`.
const FORM: &str = "mcp:form";
const NAME: &str = "mcp:name";
const COMMAND: &str = "mcp:command";
const ARGS: &str = "mcp:args";
const URL: &str = "mcp:url";
/// A local server's environment rows: their ids, space-separated; each row's name and value
/// live under `env_key`.
const ENV_ROWS: &str = "mcp:env_rows";
fn env_key(row: &str, part: &str) -> String {
    format!("mcp:env:{row}:{part}")
}
/// Set once Add was pressed, so empty required fields say so.
const TRIED: &str = "mcp:tried";
/// `action server` of the action in flight (server empty for page actions).
const PENDING: &str = "mcp:pending";
/// `interaction_id\naction\nserver` of a host confirmation awaiting the user's answer.
const CONFIRMING: &str = "mcp:confirm";
/// The last action's feedback from the host.
const NOTICE: &str = "mcp:notice";
/// An inline error, and where it belongs: `add`, a server name, or empty for the page.
const ERROR: &str = "mcp:error";
const ERROR_AT: &str = "mcp:error_at";
const SKILLS_ERROR: &str = "skills:error";
/// The detail sections `view_data` holds for the selected server.
const DETAIL_KEYS: [&str; 4] = ["tools", "resources", "templates", "prompts"];
/// Readable form width: wide enough for a URL, narrow enough to scan.
const FORM_WIDTH: f32 = 520.0;

fn field<'a>(s: &'a State, key: &str) -> &'a str {
    s.fields.get(key).map_or("", |edit| edit.text.as_str())
}
fn set(s: &mut State, key: &str, value: impl Into<String>) {
    s.fields
        .entry(key.to_owned())
        .or_insert_with(|| TextEdit::new(""))
        .replace_text(value.into());
}
/// Removes a field and returns its text.
fn take(s: &mut State, key: &str) -> String {
    let text = field(s, key).to_owned();
    s.fields.remove(key);
    text
}
fn request(s: &mut State, tx: &mut Tx, method: &str, params: Value) {
    s.dispatch(
        Action::Request {
            method: method.into(),
            params,
        },
        tx,
    );
}

/// A fresh 128-bit hex intent token, so the host's confirmation names this window's action.
fn intent_id() -> String {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos() as u64);
    format!(
        "{nanos:016x}{:016x}",
        NEXT.fetch_add(1, Ordering::Relaxed) ^ u64::from(std::process::id()) << 32
    )
}

/// Sends one `_reirin/mcp/action`; the row or form shows it pending until the host replies.
fn run(s: &mut State, tx: &mut Tx, action: &str, server: &str, extra: Value) {
    let mut params = s.session_params();
    params["action"] = json!(action);
    params["intent_id"] = json!(intent_id());
    if !server.is_empty() {
        params["server"] = json!(server);
    }
    for (key, value) in extra.as_object().into_iter().flatten() {
        params[key] = value.clone();
    }
    set(s, PENDING, format!("{action} {server}"));
    for key in [ERROR, ERROR_AT, NOTICE] {
        s.fields.remove(key);
    }
    request(s, tx, ACTION, params);
}

fn answer(s: &mut State, tx: &mut Tx, confirmed: bool) {
    let pending = field(s, CONFIRMING).to_owned();
    let mut parts = pending.splitn(3, '\n');
    let (Some(id), Some(action), server) = (parts.next(), parts.next(), parts.next()) else {
        return;
    };
    let mut params = s.session_params();
    params["interaction_id"] = json!(id);
    params["confirmed"] = json!(confirmed);
    set(
        s,
        PENDING,
        format!(
            "{} {}",
            if confirmed { action } else { "" },
            server.unwrap_or("")
        ),
    );
    s.fields.remove(CONFIRMING);
    request(s, tx, CONFIRM, params);
}

fn select(s: &mut State, tx: &mut Tx, server: &str) {
    set(s, SELECTED, server);
    if let Some(data) = s.view_data.as_object_mut() {
        for key in DETAIL_KEYS {
            data.remove(key);
        }
    }
    for section in ["tools", "resources", "prompts"] {
        let mut params = s.session_params();
        params["section"] = json!(section);
        params["server"] = json!(server);
        request(s, tx, CATALOG, params);
    }
}

fn load_servers(s: &mut State, tx: &mut Tx) {
    let mut params = s.session_params();
    params["section"] = json!("servers");
    request(s, tx, CATALOG, params);
}

/// Opens the MCP page's data: the servers catalog.
pub(crate) fn open_mcp(s: &mut State) -> (&'static str, Value) {
    s.fields.remove(SELECTED);
    s.fields.remove(CONFIRMING);
    let mut params = s.session_params();
    params["section"] = json!("servers");
    (CATALOG, params)
}

/// Applies a successful reply of one of this module's methods.
pub(crate) fn apply(s: &mut State, method: &str, value: Value) {
    match method {
        CATALOG if s.surface == "mcp" => {
            if !s.view_data.is_object() {
                s.view_data = json!({});
            }
            if value.get("servers").is_some() {
                merge_servers(s, &value);
            } else {
                for key in DETAIL_KEYS {
                    if let Some(section) = value.get(key) {
                        s.view_data[key] = section.clone();
                    }
                }
            }
            if field(s, ERROR_AT).is_empty() {
                s.fields.remove(ERROR);
            }
        }
        ACTION | CONFIRM => {
            let pending = take(s, PENDING);
            let (action, server) = pending.split_once(' ').unwrap_or((&pending, ""));
            if value["kind"] == "interaction" {
                if let Some(id) = value["interaction_id"].as_str() {
                    set(s, CONFIRMING, format!("{id}\n{action}\n{server}"));
                }
                return;
            }
            if s.surface == "mcp" {
                if !s.view_data.is_object() {
                    s.view_data = json!({});
                }
                merge_servers(s, &value);
            }
            let feedback = value["feedback"].as_str().unwrap_or("").trim().to_owned();
            if action == "add" {
                let added = field(s, NAME).trim().to_owned();
                let listed = value["servers"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .any(|server| server["name"].as_str() == Some(&added));
                if value["failed"] == true || !listed {
                    // The form keeps what was typed; the host's reason sits beside it.
                    set(
                        s,
                        ERROR,
                        if feedback.is_empty() {
                            s.tr("mcp.add_failed").to_owned()
                        } else {
                            feedback
                        },
                    );
                    set(s, ERROR_AT, "add");
                    return;
                }
                for key in [FORM, NAME, COMMAND, ARGS, URL, TRIED] {
                    s.fields.remove(key);
                }
                clear_env(s);
            }
            if value["failed"] == true {
                set(s, ERROR, feedback);
                set(s, ERROR_AT, server);
            } else if !feedback.is_empty() {
                set(s, NOTICE, feedback);
            }
        }
        SKILLS if s.surface == "skills" => {
            s.fields.remove(SKILLS_ERROR);
            s.view_data = value;
        }
        _ => {}
    }
}

fn merge_servers(s: &mut State, value: &Value) {
    for key in ["revision", "servers", "configuration_issues"] {
        if let Some(entry) = value.get(key) {
            s.view_data[key] = entry.clone();
        }
    }
}

/// Keeps a failed reply of this module's methods beside its cause instead of the window
/// banner. Returns whether the failure was claimed.
pub(crate) fn fail(s: &mut State, method: &str, message: &str) -> bool {
    match method {
        CATALOG | ACTION | CONFIRM => {
            let pending = take(s, PENDING);
            let (action, server) = pending.split_once(' ').unwrap_or((&pending, ""));
            let at = if method == CATALOG {
                ""
            } else if action == "add" {
                "add"
            } else {
                server
            };
            let at = at.to_owned();
            set(s, ERROR, message);
            set(s, ERROR_AT, at);
            true
        }
        SKILLS => {
            set(s, SKILLS_ERROR, message);
            true
        }
        _ => false,
    }
}

// ---------------------------------------------------------------------------
// Validation, as the host checks the same values (`command_provider.parseAddIntent`,
// `streamable_http.validateEndpoint`, `mcp_menu.checkToken`).

/// A server name: letters, digits, `_` and `-`.
fn name_problem(name: &str) -> Option<&'static str> {
    if name.is_empty() {
        Some("mcp.error_required")
    } else if !name
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    {
        Some("mcp.error_name")
    } else {
        None
    }
}
/// The program to start: one token; its arguments go in their own field.
fn command_problem(command: &str) -> Option<&'static str> {
    if command.is_empty() {
        Some("mcp.error_required")
    } else if command.contains(char::is_whitespace) {
        Some("mcp.error_command")
    } else {
        None
    }
}
/// An environment variable name, as the host's config loader accepts it.
fn env_name_problem(name: &str) -> Option<&'static str> {
    let mut bytes = name.bytes();
    match bytes.next() {
        None => Some("mcp.error_required"),
        Some(first)
            if (first.is_ascii_alphabetic() || first == b'_')
                && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_') =>
        {
            None
        }
        Some(_) => Some("mcp.error_env_name"),
    }
}

fn env_rows(s: &State) -> Vec<String> {
    field(s, ENV_ROWS)
        .split_whitespace()
        .map(str::to_owned)
        .collect()
}

/// Each row with its trimmed name, value and problem. A row left entirely empty is skipped,
/// as the host would never see it; a name used twice is a problem on its later row.
fn env_entries(s: &State) -> Vec<(String, String, String, Option<&'static str>)> {
    let mut seen: Vec<String> = Vec::new();
    env_rows(s)
        .into_iter()
        .map(|id| {
            let name = field(s, &env_key(&id, "name")).trim().to_owned();
            let value = field(s, &env_key(&id, "value")).to_owned();
            let issue = if name.is_empty() && value.is_empty() {
                None
            } else if seen.contains(&name) {
                Some("mcp.error_env_duplicate")
            } else {
                env_name_problem(&name)
            };
            if !name.is_empty() {
                seen.push(name.clone());
            }
            (id, name, value, issue)
        })
        .collect()
}

fn clear_env(s: &mut State) {
    s.fields
        .retain(|key, _| key != ENV_ROWS && !key.starts_with("mcp:env:"));
}
/// HTTPS anywhere, or plain HTTP to this machine with an explicit port.
fn url_problem(url: &str) -> Option<&'static str> {
    if url.is_empty() {
        return Some("mcp.error_required");
    }
    let (secure, rest) = if let Some(rest) = strip_scheme(url, "https://") {
        (true, rest)
    } else if let Some(rest) = strip_scheme(url, "http://") {
        (false, rest)
    } else {
        return Some("mcp.error_url");
    };
    let authority = rest.split(['/', '?']).next().unwrap_or("");
    if url.contains(char::is_whitespace)
        || url.contains('#')
        || authority.is_empty()
        || authority.contains('@')
    {
        return Some("mcp.error_url");
    }
    if secure {
        return None;
    }
    let (host, port) = match authority.strip_prefix('[') {
        Some(v6) => match v6.split_once(']') {
            Some((host, port)) => (&authority[..host.len() + 2], port.strip_prefix(':')),
            None => return Some("mcp.error_url"),
        },
        None => match authority.rsplit_once(':') {
            Some((host, port)) => (host, Some(port)),
            None => (authority, None),
        },
    };
    let local = host.eq_ignore_ascii_case("localhost") || host == "127.0.0.1" || host == "[::1]";
    if local && port.is_some_and(|port| !port.is_empty() && port.parse::<u16>().is_ok()) {
        None
    } else {
        Some("mcp.error_insecure")
    }
}
fn strip_scheme<'a>(url: &'a str, scheme: &str) -> Option<&'a str> {
    url.get(..scheme.len())
        .filter(|head| head.eq_ignore_ascii_case(scheme))
        .map(|_| &url[scheme.len()..])
}

// ---------------------------------------------------------------------------
// Shared pieces.

fn subheading(k: &Kit, value: &str) -> El {
    paper::section_label(k, value).w_full()
}
fn muted(k: &Kit, value: impl Into<String>) -> El {
    text(value)
        .font(k.ty.text_small)
        .color(k.c.text_muted)
        .wrap()
        .shrink()
}
fn body(k: &Kit, value: impl Into<String>) -> El {
    text(value)
        .font(k.ty.ui)
        .color(k.c.text_base)
        .wrap()
        .shrink()
}
fn problem(k: &Kit, value: impl Into<String>) -> El {
    text(value)
        .font(k.ty.text_small)
        .color(k.c.danger.fg)
        .role("alert")
        .wrap()
        .w_full()
}
/// The page frame both surfaces share: a heading row, then content in the reading column.
fn page(key: &'static str, title: &str, content: El, layer: Vec<El>) -> El {
    col()
        .key(key)
        .role("region")
        .label(title)
        .w_full()
        .h_full()
        .min_h(0.0)
        .child(
            col()
                .key(format!("{key}-scroll"))
                .w_full()
                .grow(1.0)
                .min_h(0.0)
                .scroll(ScrollSpec {
                    stick_bottom: false,
                })
                .child(
                    col().w_full().px(theme::layout::GUTTER).py(28.0).child(
                        content
                            .w_full()
                            .max_w(theme::layout::READING_WIDTH)
                            .self_center(),
                    ),
                ),
        )
        .children(layer)
}
fn header(k: &Kit, title: &str, actions: Vec<El>) -> El {
    paper::page_header(
        k,
        title,
        None,
        Some(row().gap(8.0).center_y().children(actions)),
    )
}
fn close(s: &State, k: &Kit, key: &'static str) -> El {
    Button::new(s.tr("common.close"))
        .variant(Variant::Ghost)
        .on_press_tx(|s: &mut State, tx| s.dispatch(Action::Surface("transcript".into()), tx))
        .build(k)
        .key(key)
}
/// An inline error with what to do about it.
fn error_line(k: &Kit, key: &'static str, message: &str, recovery: Option<El>) -> El {
    paper::callout(
        k,
        PillTone::Danger,
        None,
        row()
            .w_full()
            .gap(8.0)
            .center_y()
            .child(
                text(message)
                    .font(k.ty.text_small)
                    .color(k.c.danger.fg)
                    .wrap()
                    .grow(1.0)
                    .shrink(),
            )
            .children(recovery),
    )
    .key(key)
    .role("alert")
    .live_region(LiveRegion::Assertive)
}
fn no_session(s: &State, k: &Kit) -> El {
    col()
        .w_full()
        .gap(10.0)
        .child(body(k, s.tr("mcp.no_session")).w_full())
        .child(
            row().child(
                Button::new(s.tr("session.new"))
                    .variant(Variant::Secondary)
                    .on_press_tx(|s: &mut State, tx| s.dispatch(Action::Create, tx))
                    .build(k)
                    .key("extensions-new-session"),
            ),
        )
}

// ---------------------------------------------------------------------------
// MCP servers.

#[derive(Clone, Copy, PartialEq, Debug)]
enum Status {
    Connected,
    Starting,
    Failed,
    NeedsAuth,
    Approval,
    Rejected,
    Off,
    Disconnected,
}

fn status(server: &Value) -> Status {
    match (
        server["workspace_admission"].as_str(),
        server["authentication"].as_str(),
        server["connection"].as_str(),
    ) {
        (Some("pending"), _, _) => Status::Approval,
        (Some("rejected"), _, _) => Status::Rejected,
        (_, Some("required"), _) => Status::NeedsAuth,
        _ if server["reloading"] == true => Status::Starting,
        (_, _, Some("connecting")) => Status::Starting,
        (_, _, Some("failed")) => Status::Failed,
        (_, _, Some("ready")) => Status::Connected,
        (_, _, Some("disabled")) => Status::Off,
        _ => Status::Disconnected,
    }
}
fn status_look(status: Status) -> (&'static str, PillTone) {
    match status {
        Status::Connected => ("mcp.connected", PillTone::Success),
        Status::Starting => ("mcp.starting", PillTone::Accent),
        Status::Failed => ("mcp.failed", PillTone::Danger),
        Status::NeedsAuth => ("mcp.needs_auth", PillTone::Warning),
        Status::Approval => ("mcp.needs_approval", PillTone::Warning),
        Status::Rejected => ("mcp.rejected", PillTone::Neutral),
        Status::Off => ("mcp.off", PillTone::Neutral),
        Status::Disconnected => ("mcp.disconnected", PillTone::Neutral),
    }
}
fn transport_label(s: &State, server: &Value) -> &'static str {
    match server["transport"].as_str() {
        Some("stdio") => s.tr("mcp.local"),
        _ => s.tr("mcp.remote"),
    }
}
fn source_label(s: &State, server: &Value) -> &'static str {
    match server["source"].as_str() {
        Some("workspace") => s.tr("mcp.source_workspace"),
        Some("acp") => s.tr("mcp.source_editor"),
        _ => s.tr("mcp.source_profile"),
    }
}
fn count(s: &State, n: u64, one: &str, many: &str) -> String {
    if n == 1 {
        s.tr(one).to_owned()
    } else {
        trf(&s.locale, many, &[("count", &n.to_string())])
    }
}
/// Known counts as words: `3 tools · 1 prompt`. Unknown counts are left out.
fn counts(s: &State, server: &Value) -> Option<String> {
    let counts = &server["counts"];
    let resources = counts["resources"]
        .as_u64()
        .map(|n| n + counts["resource_templates"].as_u64().unwrap_or(0));
    let parts: Vec<String> = [
        counts["tools"]
            .as_u64()
            .map(|n| count(s, n, "mcp.one_tool", "surface.mcp_tools")),
        resources.map(|n| count(s, n, "mcp.one_resource", "mcp.resources_count")),
        counts["prompts"]
            .as_u64()
            .map(|n| count(s, n, "mcp.one_prompt", "mcp.prompts_count")),
    ]
    .into_iter()
    .flatten()
    .collect();
    (!parts.is_empty()).then(|| parts.join(" · "))
}
fn pending_on(s: &State, server: &str) -> bool {
    (s.in_flight.contains(ACTION) || s.in_flight.contains(CONFIRM))
        && field(s, PENDING)
            .split_once(' ')
            .is_some_and(|(_, at)| at == server)
}

fn servers(s: &State) -> Vec<&Value> {
    let mut list: Vec<&Value> = s.view_data["servers"]
        .as_array()
        .into_iter()
        .flatten()
        .collect();
    list.sort_by_key(|server| server["name"].as_str().unwrap_or("").to_lowercase());
    list
}

fn menu_key(name: &str) -> String {
    format!("mcp-menu:{name}")
}

fn status_line(s: &State, k: &Kit, server: &Value) -> El {
    let (key, tone) = status_look(status(server));
    let line = row()
        .center_y()
        .gap(6.0)
        .child(paper::pill(k, tone, s.tr(key)).role("status"));
    let mut facts = vec![
        transport_label(s, server).to_owned(),
        source_label(s, server).to_owned(),
    ];
    facts.extend(counts(s, server));
    line.child(muted(k, facts.join(" · "))).flex_wrap()
}

fn row_menu(s: &State, k: &Kit, server: &Value, layer: &mut Vec<El>) -> El {
    let name = server["name"].as_str().unwrap_or("").to_owned();
    let open = s.expanded.contains(&menu_key(&name));
    let close_key = menu_key(&name);
    let more = trf(&s.locale, "mcp.more_actions", &[("name", &name)]);
    let busy = s.in_flight.contains(ACTION);
    let mut menu = Menu::new(format!("mcp-menu-{name}"))
        .open(open)
        .placement(Placement::BottomEnd)
        .on_close(move |s: &mut State| {
            s.expanded.remove(&close_key);
        })
        .trigger(
            IconButton::new(&super::shell::MORE)
                .size(Size::Small)
                .label(more.clone())
                .help(more)
                .expanded(open)
                .dispatch(Action::ToggleBlock(menu_key(&name)))
                .build(k)
                .key(format!("mcp-more-{name}")),
        );
    let owned = name.clone();
    menu = menu.item(
        MenuItem::new(s.tr("mcp.show_details"))
            .on_select_tx(move |s: &mut State, tx: &mut Tx| select(s, tx, &owned)),
    );
    for (label, action, danger) in server_actions(server) {
        let owned = name.clone();
        menu = menu.item(
            MenuItem::new(s.tr(label))
                .danger(danger)
                .disabled(busy)
                .on_select_tx(move |s: &mut State, tx: &mut Tx| {
                    run(s, tx, action, &owned, json!({}))
                }),
        );
    }
    super::motion::menu(k, menu, layer)
}

/// The host's confirmation of a destructive action, answered in place.
fn confirmation(s: &State, k: &Kit, server: &str) -> Option<El> {
    let pending = field(s, CONFIRMING);
    let mut parts = pending.splitn(3, '\n');
    let (_, action, at) = (parts.next()?, parts.next()?, parts.next().unwrap_or(""));
    if at != server {
        return None;
    }
    let (title, detail, confirm) = match action {
        "remove" => ("mcp.remove_title", "mcp.remove_detail", "mcp.remove"),
        "logout" => ("mcp.sign_out_title", "mcp.sign_out_detail", "mcp.sign_out"),
        "trust_reject" => ("mcp.reject_title", "mcp.reject_detail", "mcp.reject"),
        "trust_approve_all" => (
            "mcp.approve_all_title",
            "mcp.approve_all_detail",
            "mcp.approve_all",
        ),
        "trust_reset" => ("mcp.reset_title", "mcp.reset_detail", "mcp.reset"),
        _ => ("mcp.confirm_title", "mcp.confirm_detail", "common.ok"),
    };
    let title = trf(&s.locale, title, &[("name", server)]);
    let danger = action != "trust_approve_all";
    Some(
        paper::inline_confirm(
            k,
            if danger {
                PillTone::Danger
            } else {
                PillTone::Accent
            },
            col()
                .w_full()
                .gap(4.0)
                .child(
                    text(title.as_str())
                        .font(k.ty.ui_medium)
                        .color(if danger { k.c.danger.fg } else { k.c.text_base })
                        .wrap()
                        .w_full(),
                )
                .child(body(k, s.tr(detail)).w_full()),
            Button::new(s.tr(confirm))
                .variant(if danger {
                    Variant::Destructive
                } else {
                    Variant::Primary
                })
                .key(format!("mcp-confirm-yes-{server}"))
                .on_press_tx(|s: &mut State, tx| answer(s, tx, true)),
            Button::new(s.tr("common.cancel"))
                .variant(Variant::Ghost)
                .key(format!("mcp-confirm-no-{server}"))
                .on_press_tx(|s: &mut State, tx| answer(s, tx, false)),
        )
        .key(format!("mcp-confirm-{server}"))
        .role("alertdialog")
        .label(title.as_str())
        .description(s.tr(detail)),
    )
}

fn server_row(s: &State, k: &Kit, server: &Value, layer: &mut Vec<El>) -> El {
    let name = server["name"].as_str().unwrap_or("");
    let owned = name.to_owned();
    let open_key = menu_key(name);
    let mut info = col()
        .grow(1.0)
        .min_w(0.0)
        .gap(3.0)
        .child(body(k, name).font(k.ty.ui_medium))
        .child(status_line(s, k, server));
    if status(server) == Status::Failed
        && let Some(failure) = server["failure"].as_str()
    {
        info = info.child(
            text(failure)
                .font(k.ty.text_small)
                .color(k.c.danger.fg)
                .wrap()
                .w_full()
                .key(format!("mcp-failure-{name}")),
        );
    }
    let info = paper::list_row(k, false, info)
        .grow(1.0)
        .min_w(0.0)
        .key(format!("mcp-open-{name}"))
        .role("button")
        .label(name)
        .focusable(true)
        .on_press_tx(move |s: &mut State, tx: &mut Tx| select(s, tx, &owned));
    let mut line = row().w_full().gap(10.0).items_start().child(info);
    if pending_on(s, name) {
        line = line.child(paper::status_dot(k, PillTone::Accent).mt(7.0));
    }
    line = line.child(row_menu(s, k, server, layer));
    let mut item = col()
        .key(format!("mcp-server-{name}"))
        .role("listitem")
        .label(name)
        .w_full()
        .gap(10.0)
        .on_secondary_press(move |s: &mut State, _, _tx: &mut Tx| {
            s.expanded.insert(open_key.clone());
        })
        .child(line);
    if field(s, ERROR_AT) == name && !field(s, ERROR).is_empty() {
        item = item.child(problem(k, field(s, ERROR)).key(format!("mcp-error-{name}")));
    }
    item.children(confirmation(s, k, name))
}

fn input(
    s: &State,
    k: &Kit,
    key: &'static str,
    label: &str,
    placeholder: &str,
    invalid: bool,
) -> El {
    let blank = TextEdit::new("");
    let edit = s.fields.get(key).unwrap_or(&blank);
    let input = TextInput::new(edit)
        .label(label)
        .placeholder(placeholder)
        .width(None)
        .invalid(invalid)
        .on_edit(move |s: &mut State| {
            s.fields
                .entry(key.to_owned())
                .or_insert_with(|| TextEdit::new(""))
        })
        .on_submit(submit_add);
    paper::text_field(k, edit.focused, input).key(key)
}

/// One labelled form field with its hint, or its problem once there is one to report.
fn form_field(
    s: &State,
    k: &Kit,
    key: &'static str,
    label: &str,
    placeholder: &str,
    hint: Option<&str>,
    check: Option<fn(&str) -> Option<&'static str>>,
) -> El {
    let value = field(s, key).trim();
    let issue = check.and_then(|check| check(value)).filter(|issue| {
        !value.is_empty() || (*issue == "mcp.error_required" && !field(s, TRIED).is_empty())
    });
    col()
        .w_full()
        .gap(4.0)
        .child(
            text(label)
                .font(k.ty.text_small_medium)
                .color(k.c.text_base),
        )
        .child(input(s, k, key, label, placeholder, issue.is_some()))
        .children(match (issue, hint) {
            (Some(issue), _) => Some(problem(k, s.tr(issue)).key(format!("{key}-problem"))),
            (None, Some(hint)) => Some(muted(k, hint).w_full()),
            _ => None,
        })
}

fn add_problems(s: &State) -> bool {
    let name = field(s, NAME).trim();
    name_problem(name).is_some()
        || if field(s, FORM) == "http" {
            url_problem(field(s, URL).trim()).is_some()
        } else {
            command_problem(field(s, COMMAND).trim()).is_some()
                || env_entries(s).iter().any(|entry| entry.3.is_some())
        }
}

fn submit_add(s: &mut State, tx: &mut Tx) {
    if field(s, FORM).is_empty() || s.in_flight.contains(ACTION) {
        return;
    }
    if add_problems(s) {
        set(s, TRIED, "1");
        return;
    }
    let http = field(s, FORM) == "http";
    let mut extra = json!({
        "transport": if http { "http" } else { "local" },
        "name": field(s, NAME).trim(),
        "target": field(s, if http { URL } else { COMMAND }).trim(),
    });
    let args = field(s, ARGS).trim();
    if !http && !args.is_empty() {
        extra["arguments"] = json!(args);
    }
    let env: serde_json::Map<String, Value> = env_entries(s)
        .into_iter()
        .filter(|(_, name, _, _)| !name.is_empty())
        .map(|(_, name, value, _)| (name, json!(value)))
        .collect();
    if !http && !env.is_empty() {
        extra["env"] = Value::Object(env);
    }
    run(s, tx, "add", "", extra);
}

/// One environment field; `key` is the row's own field.
fn env_input(s: &State, k: &Kit, key: String, label: &str, placeholder: &str, invalid: bool) -> El {
    let blank = TextEdit::new("");
    let edit = s.fields.get(&key).unwrap_or(&blank);
    let owned = key.clone();
    let input = TextInput::new(edit)
        .label(label)
        .placeholder(placeholder)
        .width(None)
        .invalid(invalid)
        .on_edit(move |s: &mut State| {
            s.fields
                .entry(owned.clone())
                .or_insert_with(|| TextEdit::new(""))
        })
        .on_submit(submit_add);
    paper::text_field(k, edit.focused, input).key(key)
}

/// Environment variables for a local server: name and value rows, each removable, and Add.
fn env_editor(s: &State, k: &Kit) -> El {
    let label = s.tr("mcp.env");
    let mut editor = col()
        .w_full()
        .gap(6.0)
        .key("mcp-env")
        .role("group")
        .label(label)
        .child(
            text(label)
                .font(k.ty.text_small_medium)
                .color(k.c.text_base),
        );
    for (id, name, value, issue) in env_entries(s) {
        // A problem shows once there is text, or after a submit tried the form.
        let issue =
            issue.filter(|_| !name.is_empty() || !value.is_empty() || !field(s, TRIED).is_empty());
        let remove_id = id.clone();
        editor = editor.child(
            row()
                .w_full()
                .gap(6.0)
                .center_y()
                .key(format!("mcp-env-{id}"))
                .child(col().grow(2.0).min_w(0.0).child(env_input(
                    s,
                    k,
                    env_key(&id, "name"),
                    s.tr("mcp.env_name"),
                    "API_TOKEN",
                    issue.is_some(),
                )))
                .child(col().grow(3.0).min_w(0.0).child(env_input(
                    s,
                    k,
                    env_key(&id, "value"),
                    s.tr("mcp.env_value"),
                    s.tr("mcp.env_value"),
                    false,
                )))
                .child(
                    IconButton::new(&glyphs::CLOSE)
                        .variant(Variant::Quiet)
                        .size(Size::Small)
                        .help(s.tr("mcp.env_remove"))
                        .on_press(move |s: &mut State| {
                            let rows: Vec<String> = env_rows(s)
                                .into_iter()
                                .filter(|row| *row != remove_id)
                                .collect();
                            set(s, ENV_ROWS, rows.join(" "));
                            s.fields.remove(&env_key(&remove_id, "name"));
                            s.fields.remove(&env_key(&remove_id, "value"));
                        })
                        .build(k)
                        .key(format!("mcp-env-remove-{id}")),
                ),
        );
        if let Some(issue) = issue {
            editor = editor.child(problem(k, s.tr(issue)).key(format!("mcp-env-problem-{id}")));
        }
    }
    if env_rows(s).is_empty() {
        editor = editor.child(muted(k, s.tr("mcp.env_hint")).w_full());
    }
    editor.child(
        row().child(
            Button::new(s.tr("mcp.env_add"))
                .variant(Variant::Ghost)
                .on_press(|s: &mut State| {
                    let mut rows = env_rows(s);
                    let next = rows
                        .iter()
                        .filter_map(|row| row.parse::<u32>().ok())
                        .max()
                        .map_or(0, |max| max + 1);
                    rows.push(next.to_string());
                    set(s, ENV_ROWS, rows.join(" "));
                })
                .build(k)
                .key("mcp-env-add"),
        ),
    )
}

fn add_form(s: &State, k: &Kit) -> El {
    let http = field(s, FORM) == "http";
    let adding = s.in_flight.contains(ACTION) && field(s, PENDING).starts_with("add ");
    let labels = [s.tr("mcp.local"), s.tr("mcp.remote")];
    let name = field(s, NAME).trim();
    let replaces = !name.is_empty()
        && servers(s)
            .iter()
            .any(|server| server["name"].as_str() == Some(name) && server["source"] == "profile");
    let mut form = col()
        .key("mcp-add")
        .role("form")
        .label(s.tr("surface.mcp_add"))
        .w_full()
        .max_w(FORM_WIDTH)
        .gap(14.0)
        .child(subheading(k, s.tr("surface.mcp_add")))
        .child(
            Segmented::new(&labels, Some(usize::from(http)))
                .label(s.tr("mcp.kind"))
                .on_pick(|s: &mut State, index, _tx| {
                    set(s, FORM, if index == 1 { "http" } else { "local" });
                })
                .build(k)
                .key("mcp-add-kind"),
        )
        .child(form_field(
            s,
            k,
            NAME,
            s.tr("mcp.name"),
            s.tr("mcp.name_placeholder"),
            Some(s.tr(if replaces {
                "mcp.name_replaces"
            } else {
                "mcp.name_hint"
            })),
            Some(name_problem),
        ));
    form = if http {
        form.child(form_field(
            s,
            k,
            URL,
            s.tr("mcp.url"),
            "https://mcp.example.com/mcp",
            Some(s.tr("mcp.url_hint")),
            Some(url_problem),
        ))
    } else {
        form.child(form_field(
            s,
            k,
            COMMAND,
            s.tr("mcp.command"),
            "npx",
            Some(s.tr("mcp.command_hint")),
            Some(command_problem),
        ))
        .child(form_field(
            s,
            k,
            ARGS,
            s.tr("mcp.arguments"),
            "-y @modelcontextprotocol/server-everything",
            Some(s.tr("mcp.arguments_hint")),
            None,
        ))
        .child(env_editor(s, k))
    };
    if field(s, ERROR_AT) == "add" && !field(s, ERROR).is_empty() {
        form = form.child(problem(k, field(s, ERROR)).key("mcp-add-error"));
    }
    let mut submit = Button::new(s.tr(if adding { "mcp.adding" } else { "mcp.add" }))
        .variant(Variant::Primary)
        .disabled(adding);
    if !adding {
        submit = submit.on_press_tx(submit_add);
    }
    form.child(
        row()
            .gap(8.0)
            .center_y()
            .child(submit.build(k).key("mcp-add-submit"))
            .child(
                Button::new(s.tr("common.cancel"))
                    .variant(Variant::Ghost)
                    .on_press(|s: &mut State| {
                        for key in [FORM, TRIED] {
                            s.fields.remove(key);
                        }
                        if field(s, ERROR_AT) == "add" {
                            s.fields.remove(ERROR);
                            s.fields.remove(ERROR_AT);
                        }
                    })
                    .build(k)
                    .key("mcp-add-cancel"),
            ),
    )
}

fn page_messages(s: &State, k: &Kit, content: El) -> El {
    let mut content = content;
    if field(s, ERROR_AT).is_empty() && !field(s, ERROR).is_empty() {
        content = content.child(error_line(
            k,
            "mcp-error",
            field(s, ERROR),
            Some(
                Button::new(s.tr("common.retry"))
                    .variant(Variant::Ghost)
                    .on_press_tx(|s: &mut State, tx| {
                        if field(s, SELECTED).is_empty() {
                            load_servers(s, tx);
                        } else {
                            let server = field(s, SELECTED).to_owned();
                            select(s, tx, &server);
                        }
                    })
                    .build(k)
                    .key("mcp-error-retry"),
            ),
        ));
    }
    if !field(s, NOTICE).is_empty() {
        content = content.child(
            muted(k, field(s, NOTICE))
                .w_full()
                .key("mcp-notice")
                .role("status")
                .live_region(LiveRegion::Polite),
        );
    }
    content
}

/// The MCP servers surface: the list, or the selected server's detail.
pub(crate) fn mcp(s: &State, k: &Kit) -> El {
    let title = s.tr("surface.mcp");
    let mut layer = Vec::new();
    if s.active.is_none() {
        let content = col()
            .gap(24.0)
            .child(header(k, title, vec![close(s, k, "mcp-close")]))
            .child(no_session(s, k));
        return page("mcp", title, content, layer);
    }
    let selected = field(s, SELECTED);
    if !selected.is_empty()
        && let Some(server) = servers(s)
            .into_iter()
            .find(|server| server["name"].as_str() == Some(selected))
    {
        return page("mcp", title, detail(s, k, server), layer);
    }
    let restarting = s.in_flight.contains(ACTION) && field(s, PENDING).starts_with("reload ");
    let mut actions = vec![
        Button::new(s.tr(if restarting {
            "mcp.restarting"
        } else {
            "mcp.restart_all"
        }))
        .variant(Variant::Ghost)
        .disabled(restarting)
        .on_press_tx(|s: &mut State, tx| run(s, tx, "reload", "", json!({})))
        .build(k)
        .key("mcp-restart"),
    ];
    if field(s, FORM).is_empty() {
        actions.push(
            Button::new(s.tr("surface.mcp_add"))
                .variant(Variant::Secondary)
                .on_press(|s: &mut State| set(s, FORM, "local"))
                .build(k)
                .key("mcp-add-open"),
        );
    }
    actions.push(close(s, k, "mcp-close"));
    let mut content = page_messages(s, k, col().gap(20.0).child(header(k, title, actions)));
    content = content.children(confirmation(s, k, ""));
    for issue in s.view_data["configuration_issues"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
    {
        content = content.child(
            text(issue)
                .font(k.ty.text_small)
                .color(k.c.warning.fg)
                .wrap()
                .w_full()
                .role("note"),
        );
    }
    if !field(s, FORM).is_empty() {
        content = content.child(add_form(s, k));
    }
    let list = servers(s);
    let awaiting = list
        .iter()
        .filter(|server| server["workspace_admission"] == "pending")
        .count();
    // Rows keep their hover inset; the list bleeds by it so names line up with the headings
    // and form fields of the page.
    let mut rows = col()
        .key("mcp-servers")
        .role("list")
        .label(title)
        .mx(-10.0)
        .gap(2.0);
    if list.is_empty() {
        let loading = s.view_data["servers"].is_null() && field(s, ERROR).is_empty();
        rows = rows.child(
            col()
                .key("mcp-empty")
                .w_full()
                .gap(4.0)
                .px(10.0)
                .py(10.0)
                .child(body(
                    k,
                    s.tr(if loading {
                        "common.loading"
                    } else {
                        "mcp.empty"
                    }),
                ))
                .children((!loading).then(|| muted(k, s.tr("mcp.empty_hint")).w_full())),
        );
    }
    for server in list {
        rows = rows.child(server_row(s, k, server, &mut layer));
    }
    let mut servers_section = col().w_full().gap(6.0).child(
        row()
            .w_full()
            .center_y()
            .gap(8.0)
            .child(subheading(k, s.tr("mcp.servers")).grow(1.0))
            .children((awaiting > 1).then(|| {
                Button::new(s.tr("mcp.approve_all"))
                    .variant(Variant::Quiet)
                    .on_press_tx(|s: &mut State, tx| run(s, tx, "trust_approve_all", "", json!({})))
                    .build(k)
                    .key("mcp-approve-all")
            })),
    );
    servers_section = servers_section.child(rows);
    page("mcp", title, content.child(servers_section), layer)
}

fn detail_item(
    k: &Kit,
    key: String,
    title: &str,
    code: Option<&str>,
    description: Option<&str>,
) -> El {
    let mut item = col()
        .key(key)
        .role("listitem")
        .label(title)
        .w_full()
        .gap(2.0)
        .px(10.0)
        .py(8.0)
        .child(body(k, title).font(k.ty.ui_medium));
    if let Some(code) = code.filter(|code| *code != title) {
        item = item.child(
            text(code)
                .font(theme::code(12.0))
                .color(k.c.text_muted)
                .truncate_head()
                .w_full(),
        );
    }
    if let Some(description) = description.filter(|d| !d.is_empty()) {
        item = item.child(muted(k, description).w_full());
    }
    item
}

fn detail_section(
    s: &State,
    k: &Kit,
    key: &'static str,
    title: &str,
    items: Option<Vec<El>>,
) -> El {
    let mut section = col().key(key).w_full().gap(4.0).child(subheading(k, title));
    section = match items {
        None => section.child(muted(k, s.tr("common.loading")).px(10.0)),
        Some(items) if items.is_empty() => section.child(muted(k, s.tr("mcp.none")).px(10.0)),
        Some(items) => section.child(col().role("list").label(title).w_full().children(items)),
    };
    section
}

/// What can be done to `server` now, as `(label, action, destructive)`. The host confirms
/// the destructive ones itself.
fn server_actions(server: &Value) -> Vec<(&'static str, &'static str, bool)> {
    let mut items = Vec::new();
    if server["workspace_admission"] == "pending" {
        items.push(("mcp.approve", "trust_approve", false));
        items.push(("mcp.reject", "trust_reject", true));
    }
    match server["authentication"].as_str() {
        Some("required") => items.push(("mcp.sign_in", "authenticate", false)),
        Some("authenticated") => items.push(("mcp.sign_out", "logout", true)),
        _ => {}
    }
    if server["source"] == "profile" {
        items.push(("mcp.remove", "remove", true));
    }
    items
}

fn detail(s: &State, k: &Kit, server: &Value) -> El {
    let name = server["name"].as_str().unwrap_or("");
    let data = &s.view_data;
    let prefix = format!("mcp__{name}__");
    let tools = data["tools"].as_array().map(|tools| {
        tools
            .iter()
            .filter_map(Value::as_str)
            .filter_map(|tool| tool.strip_prefix(&prefix))
            .map(|tool| detail_item(k, format!("mcp-tool-{tool}"), tool, None, None))
            .collect::<Vec<_>>()
    });
    let resource = |entry: &Value| {
        let label = entry["title"]
            .as_str()
            .or(entry["name"].as_str())
            .unwrap_or("");
        let uri = entry["uri"].as_str().unwrap_or("");
        detail_item(
            k,
            format!("mcp-resource-{uri}"),
            label,
            Some(uri),
            entry["description"].as_str(),
        )
    };
    let resources = data["resources"].as_array().map(|resources| {
        resources
            .iter()
            .chain(data["templates"].as_array().into_iter().flatten())
            .map(resource)
            .collect::<Vec<_>>()
    });
    let prompts = data["prompts"].as_array().map(|prompts| {
        prompts
            .iter()
            .map(|prompt| {
                let label = prompt["title"]
                    .as_str()
                    .or(prompt["name"].as_str())
                    .unwrap_or("");
                let arguments: Vec<&str> = prompt["arguments"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|argument| argument["name"].as_str())
                    .collect();
                let mut item = detail_item(
                    k,
                    format!("mcp-prompt-{label}"),
                    label,
                    None,
                    prompt["description"].as_str(),
                );
                if !arguments.is_empty() {
                    item = item.child(muted(
                        k,
                        trf(
                            &s.locale,
                            "mcp.prompt_arguments",
                            &[("names", &arguments.join(", "))],
                        ),
                    ));
                }
                item
            })
            .collect::<Vec<_>>()
    });
    let mut facts = col().w_full().gap(6.0).child(status_line(s, k, server));
    if let Some(failure) = server["failure"]
        .as_str()
        .filter(|_| status(server) == Status::Failed)
    {
        facts = facts.child(problem(k, failure).key("mcp-detail-failure"));
    }
    if let Some(version) = server["protocol_version"].as_str() {
        facts = facts.child(muted(
            k,
            trf(&s.locale, "mcp.protocol_version", &[("version", version)]),
        ));
    }
    let back = Button::new(s.tr("mcp.all_servers"))
        .variant(Variant::Quiet)
        .on_press(|s: &mut State| {
            s.fields.remove(SELECTED);
        })
        .build(k)
        .key("mcp-back");
    let busy = s.in_flight.contains(ACTION) || s.in_flight.contains(CONFIRM);
    let mut actions: Vec<El> = server_actions(server)
        .into_iter()
        .map(|(label, action, danger)| {
            let owned = name.to_owned();
            Button::new(s.tr(label))
                .variant(if danger {
                    Variant::Quiet
                } else {
                    Variant::Secondary
                })
                .disabled(busy)
                .on_press_tx(move |s: &mut State, tx| run(s, tx, action, &owned, json!({})))
                .build(k)
                .key(format!("mcp-detail-{action}"))
        })
        .collect();
    if pending_on(s, name) {
        actions.insert(0, paper::ink_pulse(k, Some(s.tr("common.loading"))));
    }
    actions.push(close(s, k, "mcp-close"));
    let content = col()
        .gap(20.0)
        .child(row().child(back).ml(-10.0))
        .child(header(k, name, actions))
        .child(facts);
    page_messages(s, k, content)
        .children(confirmation(s, k, name))
        .child(detail_section(s, k, "mcp-tools", s.tr("mcp.tools"), tools))
        .child(detail_section(
            s,
            k,
            "mcp-resources",
            s.tr("mcp.resources"),
            resources,
        ))
        .child(detail_section(
            s,
            k,
            "mcp-prompts",
            s.tr("mcp.prompts"),
            prompts,
        ))
}

// ---------------------------------------------------------------------------
// Skills.

/// Where a skill was found, as `Scope · Family` (`SkillSource` spellings).
fn skill_source(s: &State, source: &str) -> (bool, String) {
    let (workspace, family) = match source.split_once('_') {
        Some((scope, family)) => (scope == "workspace", family),
        None => (false, source),
    };
    let family = match family {
        "reirin" => "Reirin",
        "shared" => s.tr("skills.shared"),
        "opencode" => "OpenCode",
        "codex" => "Codex",
        "claude" => "Claude",
        "agents" => "Agents",
        "claw" => "Claw",
        other => other,
    };
    (workspace, family.to_owned())
}

fn matches(query: &str, values: &[&str]) -> bool {
    query.to_lowercase().split_whitespace().all(|word| {
        values
            .iter()
            .any(|value| value.to_lowercase().contains(word))
    })
}

fn use_skill(s: &mut State, tx: &mut Tx, name: &str) {
    let mut draft = s.composer.text.clone();
    if !draft.is_empty() && !draft.ends_with(char::is_whitespace) {
        draft.push(' ');
    }
    draft.push('$');
    draft.push_str(name);
    draft.push(' ');
    s.composer.replace_text(draft);
    s.dispatch(Action::Surface("transcript".into()), tx);
    s.composer.focused = true;
    s.dispatch(Action::DraftChanged, tx);
}

fn skill_row(s: &State, k: &Kit, skill: &Value) -> El {
    let name = skill["name"].as_str().unwrap_or("");
    let (_, family) = skill_source(s, skill["source"].as_str().unwrap_or(""));
    let path = skill["path"].as_str().unwrap_or("");
    let mut info = col()
        .grow(1.0)
        .min_w(0.0)
        .gap(3.0)
        .child(body(k, name).font(k.ty.ui_medium));
    if let Some(description) = skill["description"].as_str().filter(|d| !d.is_empty()) {
        info = info.child(
            text(description)
                .font(k.ty.ui)
                .color(theme::paper(k.dark).secondary)
                .wrap()
                .w_full(),
        );
    }
    info = info.child(
        row()
            .w_full()
            .gap(6.0)
            .center_y()
            .child(muted(k, family))
            .child(
                text(path)
                    .font(theme::code(11.0))
                    .color(k.c.text_muted)
                    .truncate_head()
                    .shrink()
                    .min_w(0.0)
                    .selectable(true)
                    .selection_color(k.selection()),
            ),
    );
    let owned = name.to_owned();
    let line =
        row()
            .w_full()
            .gap(10.0)
            .items_start()
            .child(info)
            .children(s.active.is_some().then(|| {
                Button::new(s.tr("skills.use"))
                    .variant(Variant::Ghost)
                    .help(trf(&s.locale, "skills.use_help", &[("name", name)]))
                    .on_press_tx(move |s: &mut State, tx| use_skill(s, tx, &owned))
                    .build(k)
                    .key(format!("skill-use-{name}"))
                    .group_opacity(0.55, 1.0)
            }));
    paper::list_row(k, false, line)
        .key(format!("skill-{name}"))
        .role("listitem")
        .label(name)
        .hover_group()
}

/// The skills surface: what the session can use, searchable.
pub(crate) fn skills(s: &State, k: &Kit) -> El {
    let title = s.tr("surface.skills");
    let loading = s.in_flight.contains(SKILLS);
    let actions = vec![
        Button::new(s.tr("common.refresh"))
            .variant(Variant::Ghost)
            .disabled(loading)
            .on_press_tx(|s: &mut State, tx| {
                let params = s.session_params();
                request(s, tx, SKILLS, params);
            })
            .build(k)
            .key("skills-refresh"),
        close(s, k, "skills-close"),
    ];
    let mut content = col().gap(20.0).child(header(k, title, actions));
    if s.active.is_none() {
        return page("skills", title, content.child(no_session(s, k)), Vec::new());
    }
    if !field(s, SKILLS_ERROR).is_empty() {
        content = content.child(error_line(
            k,
            "skills-error",
            field(s, SKILLS_ERROR),
            Some(
                Button::new(s.tr("common.retry"))
                    .variant(Variant::Ghost)
                    .on_press_tx(|s: &mut State, tx| {
                        let params = s.session_params();
                        request(s, tx, SKILLS, params);
                    })
                    .build(k)
                    .key("skills-error-retry"),
            ),
        ));
    }
    let input = TextInput::new(&s.search)
        .label(s.tr("skills.search"))
        .placeholder(s.tr("skills.search"))
        .on_edit(|s: &mut State| &mut s.search);
    content = content.child(
        paper::search_field(k, s.search.focused, input.height(36.0).width(None))
            .key("skills-search"),
    );
    let query = s.search.text.trim();
    let all: Vec<&Value> = s.view_data["skills"]
        .as_array()
        .into_iter()
        .flatten()
        .collect();
    let shown: Vec<&Value> = all
        .iter()
        .copied()
        .filter(|skill| {
            matches(
                query,
                &[
                    skill["name"].as_str().unwrap_or(""),
                    skill["description"].as_str().unwrap_or(""),
                    skill["path"].as_str().unwrap_or(""),
                ],
            )
        })
        .collect();
    if shown.is_empty() {
        let (line, hint) = if s.view_data["skills"].is_null() {
            (s.tr("common.loading"), None)
        } else if all.is_empty() {
            (s.tr("skills.empty"), Some(s.tr("skills.empty_hint")))
        } else {
            (s.tr("skills.no_match"), None)
        };
        return page(
            "skills",
            title,
            content.child(
                col()
                    .key("skills-empty")
                    .w_full()
                    .gap(4.0)
                    .px(10.0)
                    .child(body(k, line))
                    .children(hint.map(|hint| muted(k, hint).w_full())),
            ),
            Vec::new(),
        );
    }
    for workspace in [true, false] {
        let mut group: Vec<&Value> = shown
            .iter()
            .copied()
            .filter(|skill| skill_source(s, skill["source"].as_str().unwrap_or("")).0 == workspace)
            .collect();
        if group.is_empty() {
            continue;
        }
        group.sort_by_key(|skill| skill["name"].as_str().unwrap_or("").to_lowercase());
        let label = s.tr(if workspace {
            "mcp.source_workspace"
        } else {
            "mcp.source_profile"
        });
        content = content.child(
            col().w_full().gap(6.0).child(subheading(k, label)).child(
                col()
                    .key(if workspace {
                        "skills-workspace"
                    } else {
                        "skills-profile"
                    })
                    .role("list")
                    .label(label)
                    .w_full()
                    .gap(2.0)
                    .children(group.into_iter().map(|skill| skill_row(s, k, skill))),
            ),
        );
    }
    page("skills", title, content, Vec::new())
}

/// Demo scenes (`fixtures.rs`): `mcp` adds servers in every state beside the fixture's one,
/// `add-error` opens the add form with a mistyped name and an insecure URL, and `detail`
/// selects the fixture server.
pub(crate) fn demo(s: &mut State, scene: &str, tx: &mut Tx) {
    if let Some(list) = s.view_data["servers"].as_array_mut() {
        let server = |name: &str, transport: &str, source: &str, connection: &str, auth: &str| {
            json!({"name":name,"source":source,"scope":source,"required":false,
                "transport":transport,"connection":connection,"reloading":false,
                "authentication":auth,"counts":{"tools":null,"resources":null,
                "resource_templates":null,"prompts":null},"failure":null})
        };
        let mut files = server("files", "stdio", "profile", "ready", "none");
        files["counts"] = json!({"tools":6,"resources":2,"resource_templates":0,"prompts":1});
        files["protocol_version"] = json!("2025-06-18");
        let mut tracker = server("tracker", "http", "profile", "failed", "none");
        tracker["failure"] = json!("Connection refused (localhost:8931)");
        list.extend([
            files,
            server("browser", "stdio", "profile", "connecting", "none"),
            server("issues", "http", "profile", "disconnected", "required"),
            tracker,
        ]);
    }
    match scene {
        "add-error" => {
            set(s, FORM, "http");
            set(s, NAME, "issue tracker");
            set(s, URL, "http://tracker.example.com/mcp");
        }
        // A local server with two variables and a name the host would refuse.
        "add-env" => {
            set(s, FORM, "local");
            set(s, NAME, "docs");
            set(s, COMMAND, "npx");
            set(s, ARGS, "-y @modelcontextprotocol/server-everything");
            set(s, ENV_ROWS, "0 1 2");
            for (row, name, value) in [
                ("0", "DOCS_ROOT", "/home/alex/projects/reirin/docs"),
                ("1", "LOG_LEVEL", "warn"),
                ("2", "API-TOKEN", "sk-demo"),
            ] {
                set(s, &env_key(row, "name"), name);
                set(s, &env_key(row, "value"), value);
            }
        }
        "detail" => {
            let first = servers(s).iter().find_map(|server| {
                (server["source"] == "workspace").then(|| server["name"].clone())
            });
            if let Some(name) = first.as_ref().and_then(Value::as_str).map(str::to_owned) {
                select(s, tx, &name);
            }
        }
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_local_add_sends_its_environment_and_holds_back_invalid_names() {
        let mut s = State::default();
        s.active = Some("s".into());
        let worker = crate::app::TestWorker::attach(&mut s);
        let mut tx = Tx::default();
        set(&mut s, FORM, "local");
        set(&mut s, NAME, "docs");
        set(&mut s, COMMAND, "npx");
        set(&mut s, ENV_ROWS, "0 1 2");
        for (row, name, value) in [
            ("0", "API_TOKEN", "a b"),
            ("1", "", ""),
            ("2", "API_TOKEN", "again"),
        ] {
            set(&mut s, &env_key(row, "name"), name);
            set(&mut s, &env_key(row, "value"), value);
        }
        // A name used twice stays in the form beside its row; nothing is sent.
        submit_add(&mut s, &mut tx);
        assert_eq!(field(&s, TRIED), "1");
        assert_eq!(env_entries(&s)[2].3, Some("mcp.error_env_duplicate"));
        set(&mut s, &env_key("2", "name"), "LOG_LEVEL");
        submit_add(&mut s, &mut tx);
        let (method, params) = worker.take_request();
        assert_eq!(method, ACTION);
        // The empty row never reaches the host; values keep their spaces.
        assert_eq!(
            params["env"],
            json!({"API_TOKEN":"a b","LOG_LEVEL":"again"})
        );
        assert_eq!(params["transport"], "local");
        assert_eq!(env_name_problem("1TOKEN"), Some("mcp.error_env_name"));
        assert_eq!(env_name_problem("_DEBUG"), None);
    }

    #[test]
    fn names_and_commands_follow_the_host_rules() {
        assert_eq!(name_problem("docs-2_b"), None);
        assert_eq!(name_problem(""), Some("mcp.error_required"));
        assert_eq!(name_problem("my server"), Some("mcp.error_name"));
        assert_eq!(name_problem("dürer"), Some("mcp.error_name"));
        assert_eq!(command_problem("/usr/bin/node"), None);
        assert_eq!(command_problem("node server.js"), Some("mcp.error_command"));
    }

    #[test]
    fn urls_are_https_or_local_http_with_a_port() {
        for ok in [
            "https://mcp.example.com/mcp",
            "HTTPS://mcp.example.com",
            "http://127.0.0.1:8931/mcp",
            "http://localhost:3000",
            "http://[::1]:9000/rpc",
        ] {
            assert_eq!(url_problem(ok), None, "{ok}");
        }
        for (bad, problem) in [
            ("http://mcp.example.com/mcp", "mcp.error_insecure"),
            ("http://localhost/mcp", "mcp.error_insecure"),
            ("ftp://example.com", "mcp.error_url"),
            ("https://user@example.com", "mcp.error_url"),
            ("https://example.com/#frag", "mcp.error_url"),
            ("https://", "mcp.error_url"),
            ("example.com", "mcp.error_url"),
        ] {
            assert_eq!(url_problem(bad), Some(problem), "{bad}");
        }
    }

    #[test]
    fn status_puts_approval_and_sign_in_before_the_connection() {
        let server = |fields: Value| {
            let mut base = json!({"connection":"ready","authentication":"none","reloading":false});
            for (key, value) in fields.as_object().unwrap() {
                base[key] = value.clone();
            }
            status(&base)
        };
        assert_eq!(server(json!({})), Status::Connected);
        assert_eq!(
            server(json!({"workspace_admission":"pending","connection":"disabled"})),
            Status::Approval
        );
        assert_eq!(
            server(json!({"authentication":"required"})),
            Status::NeedsAuth
        );
        assert_eq!(server(json!({"reloading":true})), Status::Starting);
        assert_eq!(server(json!({"connection":"failed"})), Status::Failed);
    }

    #[test]
    fn a_confirmed_action_waits_for_the_answer_and_a_failed_add_keeps_the_form() {
        let mut s = State::default();
        s.surface = "mcp".into();
        set(&mut s, PENDING, "remove docs");
        apply(
            &mut s,
            ACTION,
            json!({"kind":"interaction","interaction_id":"i-1"}),
        );
        assert_eq!(field(&s, CONFIRMING), "i-1\nremove\ndocs");

        set(&mut s, FORM, "http");
        set(&mut s, NAME, "remote");
        set(&mut s, PENDING, "add ");
        apply(
            &mut s,
            ACTION,
            json!({"feedback":"Saving failed","failed":false,"servers":[],"configuration_issues":[]}),
        );
        assert_eq!(field(&s, ERROR), "Saving failed");
        assert_eq!(field(&s, ERROR_AT), "add");
        assert_eq!(field(&s, NAME), "remote");

        set(&mut s, PENDING, "add ");
        apply(
            &mut s,
            ACTION,
            json!({"feedback":null,"failed":false,"servers":[{"name":"remote"}],"configuration_issues":[]}),
        );
        assert!(field(&s, FORM).is_empty() && field(&s, NAME).is_empty());
    }
}
