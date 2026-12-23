//! Headless demo mode (`--demo`, which `main` restricts to headless runs). Every request is
//! answered from the golden protocol fixtures that `zig build protocol-fixtures` writes to
//! `desktop/fixtures/protocol/`; nothing here invents protocol data. The few mutating
//! requests a script drives (draft update, submit, interaction respond and cancel, command
//! execute) are reduced into the session and daemon events the daemon would send, built from
//! the fixture event of the same type, and delivered through the app's production `reply`
//! and `event` paths so the demo exercises the real reducers and views.

use std::collections::btree_map::Entry;
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

use base64::Engine;
use reirin_client::ClientEvent;
use rune::Tx;
use serde_json::{Value, json};

use crate::app::{Action, State};

/// Demo views that show a surface, with the query that feeds it (`None`: the attach snapshot).
const SURFACES: &[(&str, Option<&str>)] = &[
    ("transcript", None),
    ("transcript-split", None),
    ("transcript-long", None),
    ("progress", None),
    ("usage", None),
    ("status", None),
    ("detail", Some("_reirin/session/block_detail")),
    ("settings", Some("_reirin/settings/get")),
    ("model_picker", Some("_reirin/models/list")),
    ("folders", Some("_reirin/workspace/folders")),
    ("tree", Some("_reirin/session/tree")),
    ("crew", Some("_reirin/crew/get")),
    ("whiteboard", None),
    ("remote", Some("_reirin/remote/machines")),
];
/// Slash commands the client handles itself; they never reach `command/execute`.
const CLIENT_LOCAL: &[&str] = &["/quit", "/copy"];
const LOCALES: &[&str] = &["en", "zh", "ja"];
/// Inspector tabs (`views/inspector.rs`) that list a snapshot array of the same name.
const INSPECTOR_TABS: &[&str] = &["activity", "children", "background"];
/// At least this many blocks in `transcript-long`.
const LONG_TRANSCRIPT_BLOCKS: usize = 2000;
/// Crew pages (`views/crew.rs` `crew:page`, clamped to 1..=5).
const CREW_PAGES: usize = 5;

struct Exchange {
    method: String,
    params: Value,
    result: Result<Value, String>,
}

struct Fixtures {
    blocks: Vec<Value>,
    events: Vec<Value>,
    /// Turn interactions, as the `interaction_opened` events that open them.
    interactions: Vec<Value>,
    /// The session's app-scoped list from `_reirin/interaction/changed`.
    app_interactions: Vec<Value>,
    commands: Vec<Exchange>,
    queries: Vec<Exchange>,
    /// Requests the daemon refuses (`errors.jsonl`), answered when no query matches.
    errors: Vec<Exchange>,
    initialize: Value,
    daemon_events: Vec<Value>,
}

impl Fixtures {
    fn read(directory: &Path) -> Result<Fixtures, String> {
        let daemon = lines(directory, "daemon")?;
        let initialize = exchanges(&daemon)
            .into_iter()
            .find(|exchange| exchange.method == "initialize")
            .and_then(|exchange| exchange.result.ok())
            .ok_or_else(|| {
                format!(
                    "{}: no initialize response",
                    directory.join("daemon.jsonl").display()
                )
            })?;
        let daemon_events = notifications(daemon, "_reirin/daemon/event", directory, "daemon")?;
        // The app list arrives beside the session stream, as its own notification.
        let (changed, opened): (Vec<Value>, Vec<Value>) = lines(directory, "interactions")?
            .into_iter()
            .partition(|line| line["method"] == "_reirin/interaction/changed");
        let app_interactions = changed
            .into_iter()
            .last()
            .map(|mut line| line["params"]["interactions"].take())
            .and_then(|list| list.as_array().cloned())
            .unwrap_or_default();
        Ok(Fixtures {
            blocks: notifications(
                lines(directory, "blocks")?,
                "_reirin/session/event",
                directory,
                "blocks",
            )?,
            events: notifications(
                lines(directory, "events")?,
                "_reirin/session/event",
                directory,
                "events",
            )?,
            interactions: notifications(
                opened,
                "_reirin/session/event",
                directory,
                "interactions",
            )?,
            app_interactions,
            commands: exchanges(&lines(directory, "commands")?),
            queries: exchanges(&lines(directory, "queries")?),
            errors: exchanges(&lines(directory, "errors")?),
            initialize,
            daemon_events,
        })
    }

    /// The host's `config` event for a full-access session whose warning is unacknowledged.
    fn unacknowledged_full_access(&self) -> Option<&Value> {
        self.events.iter().find(|event| {
            event["type"] == "config" && event["config"]["full_access_acknowledged"] == false
        })
    }

    fn event(&self, kind: &str) -> Result<&Value, String> {
        self.events
            .iter()
            .find(|event| event["type"] == kind)
            .ok_or_else(|| format!("events.jsonl has no {kind} event"))
    }

    fn daemon_event(&self, kind: &str) -> Result<&Value, String> {
        self.daemon_events
            .iter()
            .find(|event| event["type"] == kind)
            .ok_or_else(|| format!("daemon.jsonl has no {kind} event"))
    }

    fn block(&self, kind: &str) -> Result<&Value, String> {
        self.blocks
            .iter()
            .map(|event| &event["block"])
            .find(|block| block["kind"] == kind)
            .ok_or_else(|| format!("blocks.jsonl has no {kind} block"))
    }

    /// A turn interaction from its opening event, else an app interaction from the app list.
    fn interaction(&self, predicate: impl Fn(&Value) -> bool) -> Option<&Value> {
        self.interactions
            .iter()
            .map(|event| &event["interaction"])
            .chain(&self.app_interactions)
            .find(|interaction| predicate(interaction))
    }

    fn query(&self, method: &str) -> Option<&Exchange> {
        self.queries
            .iter()
            .find(|exchange| exchange.method == method)
    }

    fn completion(&self, kind: &str) -> Option<&Exchange> {
        self.queries.iter().find(|exchange| {
            exchange.method == "_reirin/complete" && exchange.params["kind"] == kind
        })
    }

    fn command(&self, line: &str) -> Option<&Exchange> {
        self.commands
            .iter()
            .find(|exchange| exchange.params["line"] == line)
    }

    fn connection_id(&self) -> Value {
        self.initialize["_meta"]["reirin"]["connection_id"].clone()
    }

    /// A query's fixture response. Methods with several exchanges (completion kinds, plain and
    /// acknowledged attach, ack success and refusal) answer with the first one whose recorded
    /// params all match the request's, else the method's first. Methods that address one
    /// resource answer only for that resource: another blob's bytes or another block's detail
    /// would be wrong data, so a request no fixture records is `not_supported`.
    fn answer(&self, method: &str, params: &Value) -> Result<Value, String> {
        let recorded = |exchange: &&Exchange| exchange.method == method;
        let matches = |exchange: &&Exchange| {
            exchange
                .params
                .as_object()
                .is_some_and(|fields| fields.iter().all(|(key, value)| &params[key] == value))
        };
        let keys: &[&str] = match method {
            "_reirin/blob/get" => &["blob_id", "offset"],
            "_reirin/session/block_detail" => &["block_id"],
            crate::app::FILE_REVIEW_METHOD => &["interaction_id"],
            "_reirin/complete" => &["kind"],
            _ => &[],
        };
        let exchange = if keys.is_empty() {
            self.queries
                .iter()
                .filter(recorded)
                .find(matches)
                .or_else(|| self.errors.iter().filter(recorded).find(matches))
                .or_else(|| self.query(method))
        } else {
            let addressed =
                |exchange: &&Exchange| keys.iter().all(|key| exchange.params[*key] == params[*key]);
            self.queries
                .iter()
                .filter(recorded)
                .find(|exchange| addressed(exchange) && matches(exchange))
                .or_else(|| self.queries.iter().filter(recorded).find(addressed))
        };
        exchange
            .ok_or_else(|| format!("not_supported: no protocol fixture answers {method} {params}"))?
            .result
            .clone()
    }
}

fn lines(directory: &Path, name: &str) -> Result<Vec<Value>, String> {
    let path = directory.join(format!("{name}.jsonl"));
    let text = std::fs::read_to_string(&path).map_err(|error| {
        format!(
            "{}: {error}; run `zig build protocol-fixtures`",
            path.display()
        )
    })?;
    text.lines()
        .enumerate()
        .filter(|(_, line)| !line.trim().is_empty())
        .map(|(index, line)| {
            serde_json::from_str(line)
                .map_err(|error| format!("{}:{}: {error}", path.display(), index + 1))
        })
        .collect()
}

fn notifications(
    lines: Vec<Value>,
    method: &str,
    directory: &Path,
    name: &str,
) -> Result<Vec<Value>, String> {
    let mut out = Vec::new();
    for mut line in lines {
        if line["method"] == method {
            out.push(line["params"].take());
        } else if line.get("method").is_some() && line.get("id").is_none() {
            return Err(format!(
                "{}: unexpected notification {}",
                directory.join(format!("{name}.jsonl")).display(),
                line["method"]
            ));
        }
    }
    Ok(out)
}

/// Request lines paired with the next response that carries the same id.
fn exchanges(lines: &[Value]) -> Vec<Exchange> {
    let mut out = Vec::new();
    for (index, line) in lines.iter().enumerate() {
        let (Some(method), Some(id)) = (line["method"].as_str(), line.get("id")) else {
            continue;
        };
        let Some(response) = lines[index + 1..]
            .iter()
            .find(|reply| reply.get("method").is_none() && reply.get("id") == Some(id))
        else {
            continue;
        };
        let result = match (response.get("result"), response.get("error")) {
            (Some(result), _) => Ok(result.clone()),
            (None, Some(error)) => Err(error["data"]["code"]
                .as_str()
                .or(error["message"].as_str())
                .unwrap_or("error")
                .to_owned()),
            (None, None) => continue,
        };
        out.push(Exchange {
            method: method.to_owned(),
            params: line["params"].clone(),
            result,
        });
    }
    out
}

/// English fixtures live in the fixture root; each other locale's daemon encoding of the same
/// contract lives in a subdirectory named for it (`zh/`, `ja/`). Host strings are never
/// translated here, so a missing locale set is an error, not a fallback to English.
fn directory(locale: &str) -> PathBuf {
    let root = rune::extra_args()
        .windows(2)
        .find(|pair| pair[0] == "--fixtures")
        .map(|pair| PathBuf::from(&pair[1]))
        .unwrap_or_else(|| Path::new(env!("CARGO_MANIFEST_DIR")).join("../../fixtures/protocol"));
    if locale == "en" {
        root
    } else {
        root.join(locale)
    }
}

/// The fixtures a connection with `locale` receives, checked to be encoded for it.
fn fixtures(locale: &str) -> Result<&'static Fixtures, String> {
    fn read(locale: &str) -> Result<Fixtures, String> {
        let directory = directory(locale);
        let fixtures = Fixtures::read(&directory)?;
        match fixtures.initialize["_meta"]["reirin"]["locale"].as_str() {
            Some(encoded) if encoded == locale => Ok(fixtures),
            encoded => Err(format!(
                "{}: initialize reports locale {encoded:?}, not {locale}; regenerate with `zig build protocol-fixtures`",
                directory.join("daemon.jsonl").display()
            )),
        }
    }
    static CACHE: [LazyLock<Result<Fixtures, String>>; 3] = [
        LazyLock::new(|| read("en")),
        LazyLock::new(|| read("zh")),
        LazyLock::new(|| read("ja")),
    ];
    let index = LOCALES
        .iter()
        .position(|tag| *tag == locale)
        .ok_or_else(|| format!("--locale must be en, zh or ja, not {locale}"))?;
    (*CACHE[index]).as_ref().map_err(Clone::clone)
}

thread_local! {
    /// The demo connection's `initialize` locale. One demo connection runs per thread: the
    /// app's, or one unit test's.
    static CONNECTION_LOCALE: std::cell::Cell<&'static str> = const { std::cell::Cell::new("en") };
}

fn slug(line: &str) -> String {
    let mut out = String::new();
    for c in line.trim_start_matches('/').chars() {
        if c.is_ascii_alphanumeric() {
            out.push(c.to_ascii_lowercase());
        } else if !out.ends_with('-') {
            out.push('-');
        }
    }
    out.trim_matches('-').to_owned()
}

/// Every demo view the fixtures can feed: the surfaces, one per interaction kind, one per
/// completion kind, and one per slash command outcome. `--demo-list` prints these. Every
/// locale set carries the same contract ids, so the English root defines the list.
pub fn views() -> Result<Vec<String>, String> {
    let fixtures = fixtures("en")?;
    let mut views: Vec<String> = SURFACES
        .iter()
        .filter(|(_, method)| method.is_none_or(|method| fixtures.query(method).is_some()))
        .map(|(view, _)| (*view).to_owned())
        .collect();
    // The transcript viewport is virtualized, so each attached block kind also gets a view of
    // its own, and each populated inspector list a view on its tab.
    let attached = &fixtures
        .query("_reirin/session/attach")
        .ok_or("queries.jsonl has no session/attach")?
        .result
        .as_ref()
        .map_err(Clone::clone)?["snapshot"];
    views.extend(
        attached["blocks"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|block| block["kind"].as_str())
            .map(|kind| format!("block-{kind}")),
    );
    if views.iter().any(|view| view == "block-diff") {
        views.push("block-diff-split".into());
    }
    views.extend(
        INSPECTOR_TABS
            .iter()
            .filter(|tab| {
                attached[**tab]
                    .as_array()
                    .is_some_and(|items| !items.is_empty())
            })
            .map(|tab| format!("inspector-{tab}")),
    );
    // A visual pinned to the inspector and one over the whole window.
    if attached["blocks"]
        .as_array()
        .is_some_and(|blocks| blocks.iter().any(|block| block["kind"] == "visual"))
    {
        views.extend(["visual-pinned", "visual-fullscreen"].map(String::from));
    }
    // Two turn interactions of one kind are one view; it opens the kind's first interaction.
    for kind in fixtures
        .interactions
        .iter()
        .filter_map(|event| event["interaction"]["kind"].as_str())
    {
        let view = format!("interaction-{kind}");
        if !views.contains(&view) {
            views.push(view);
        }
    }
    // App-scoped interactions open as a dialog over the page that owns their purpose; one view
    // per purpose. `transcript-app-scope` delivers the whole app list during the fixture turn.
    for purpose in fixtures
        .app_interactions
        .iter()
        .filter_map(|interaction| interaction["purpose"].as_str())
    {
        let view = format!("app-{purpose}");
        if !views.contains(&view) {
            views.push(view);
        }
    }
    if !fixtures.app_interactions.is_empty() {
        views.push("transcript-app-scope".into());
    }
    views.extend(
        fixtures
            .queries
            .iter()
            .filter(|exchange| exchange.method == "_reirin/complete")
            .filter_map(|exchange| exchange.params["kind"].as_str())
            .map(|kind| format!("complete-{kind}")),
    );
    // A line recorded twice (e.g. `/permissions` before and after acknowledgement) is one
    // view; it answers with the line's first outcome.
    for line in fixtures
        .commands
        .iter()
        .filter_map(|exchange| exchange.params["line"].as_str())
    {
        let view = format!("command-{}", slug(line));
        if !CLIENT_LOCAL.contains(&line) && !views.contains(&view) {
            views.push(view);
        }
    }
    if fixtures.query("_reirin/crew/get").is_some() {
        views.extend((1..=CREW_PAGES).map(|page| format!("crew-{page}")));
    }
    // Remote account states (`views/remote.rs`): signed out, remote access off, this machine
    // forgotten, and the first other machine's row menu; the fixture account itself is the
    // `remote` view.
    if fixtures.query("_reirin/remote/machines").is_some() {
        views.extend(
            [
                "remote-signed-out",
                "remote-access-off",
                "remote-forgotten",
                "remote-menu",
            ]
            .map(String::from),
        );
        // Sign in on the expired-account guidance opens the Sign-in sheet.
        if fixtures.query("_reirin/auth/login").is_some() {
            views.push("remote-auth".into());
        }
    }
    // The Sign-in sheet (`views/account.rs`): empty, refused credentials, waiting on the
    // daemon, and creating an account; and the sidebar's update offer with its menu open.
    if fixtures.query(crate::views::account::LOGIN).is_some() {
        views.extend(
            [
                "sign-in",
                "sign-in-error",
                "sign-in-pending",
                "sign-in-register",
            ]
            .map(String::from),
        );
    }
    if fixtures.daemon_event("update_changed").is_ok() {
        views.push("update-menu".into());
    }
    // The progress page's services after a Run the host answered (`_reirin/services/run`).
    if fixtures.query("_reirin/services/run").is_some() {
        views.push("progress-services".into());
    }
    // Composer popovers, the provider form and Settings → Models & providers / Permissions
    // (`views/composer.rs`, `views/settings.rs`).
    if fixtures.query("_reirin/providers/list").is_some() {
        views.extend(
            [
                "popover-model",
                "popover-effort",
                "popover-effort-full",
                "popover-permissions",
                "settings-models",
                "settings-models-full",
                "settings-models-empty",
                "settings-models-failing",
                "settings-permissions",
                "settings-all",
                "settings-interface",
                "settings-agent",
                "settings-notifications",
                "settings-advanced",
                "settings-remote",
                "settings-desktop",
                "provider-form-error",
            ]
            .map(String::from),
        );
    }
    // Window dialogs (`interactions.rs` `dialogs`); removal names the attached fixture session.
    views.push("dialog-new-session".into());
    if fixtures.unacknowledged_full_access().is_some() {
        views.push("full-access-warning".into());
    }
    // MCP servers and skills (`views/extensions.rs`), first-run onboarding in the empty pane
    // (`views/onboarding.rs`) and an error that outlives unrelated actions.
    if fixtures.query("_reirin/mcp/catalog").is_some() {
        views.extend(["mcp", "mcp-add-error", "mcp-add-env", "mcp-detail"].map(String::from));
    }
    // The Cmd/Ctrl+K palette (`views/palette.rs`): a query, a command's arguments, and opened
    // from the composer's `/`.
    if fixtures.query("_reirin/command/list").is_some() {
        views.extend(["palette", "palette-args", "palette-slash"].map(String::from));
    }
    if fixtures.query("_reirin/skills/list").is_some() {
        views.push("skills".into());
    }
    views.extend(["onboarding-fresh", "onboarding-partial", "error-persistent"].map(String::from));
    if attached["session"]["session_id"].is_string() {
        views.push("dialog-remove-session".into());
        // Sidebar states (`views/sidebar.rs`): a row menu, a workspace menu, inline rename,
        // a search, and the empty sidebar.
        views.extend(
            [
                "sidebar-menu",
                "sidebar-workspace-menu",
                "sidebar-rename",
                "sidebar-search",
                "sidebar-empty",
                "sidebar-error",
                "sidebar-machines",
                "sidebar-conversations",
                "sidebar-files",
                "sidebar-files-filtered",
                "folders-busy",
                "tree-restore",
            ]
            .map(String::from),
        );
    }
    Ok(views)
}

/// Connects `state` to the fixture daemon, attaches the fixture session through the normal
/// `session/list` → `session/attach` flow, and opens `view`.
pub fn load(state: &mut State, view: &str, locale: &str, dark: bool) -> Result<(), String> {
    let locale = LOCALES
        .iter()
        .copied()
        .find(|tag| *tag == locale)
        .ok_or_else(|| format!("--locale must be en, zh or ja, not {locale}"))?;
    let known = views()?;
    if !known.iter().any(|known| known == view) {
        return Err(format!(
            "unknown --demo-view {view}; known: {}",
            known.join(", ")
        ));
    }
    // The connection locale picks the daemon's encoding before it connects, as `initialize`
    // does; a later `profile_changed` moves only the chrome language, never the encoding.
    let fixtures = fixtures(locale)?;
    CONNECTION_LOCALE.set(locale);
    state.locale = locale.to_owned();
    if matches!(view, "transcript-split" | "block-diff-split") {
        state.split_diff = true;
    }
    begin(state, fixtures, dark)?;
    let mut tx = Tx::default();
    if view == "transcript-long" {
        // A long session made only of the attached fixture blocks, repeated with unique ids so
        // the virtualized transcript is exercised at scale.
        let source = state.snapshot()["blocks"]
            .as_array()
            .cloned()
            .unwrap_or_default();
        if source.is_empty() {
            return Err("the attach snapshot has no blocks".into());
        }
        let rounds = LONG_TRANSCRIPT_BLOCKS.div_ceil(source.len());
        let blocks: Vec<Value> = (0..rounds)
            .flat_map(|round| {
                source.iter().map(move |block| {
                    let mut block = block.clone();
                    let id = format!("{}-{round}", block["block_id"].as_str().unwrap_or("block"));
                    block["block_id"] = json!(id);
                    block
                })
            })
            .collect();
        emit(
            state,
            fixtures.event("blocks_reset")?,
            json!({"blocks": blocks}),
        )?;
    } else if let Some(kind) = view.strip_prefix("block-") {
        // `block-diff-split` shows the same diff block, opened split.
        let kind = if kind == "diff-split" { "diff" } else { kind };
        let block = state.snapshot()["blocks"]
            .as_array()
            .into_iter()
            .flatten()
            .find(|block| block["kind"] == kind)
            .ok_or_else(|| format!("the attach snapshot has no {kind} block"))?
            .clone();
        emit(
            state,
            fixtures.event("blocks_reset")?,
            json!({"blocks": [block]}),
        )?;
        // A pending interaction card would cover the one block this view shows.
        let pending: Vec<String> = state.snapshot()["interactions"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|interaction| interaction["interaction_id"].as_str().map(str::to_owned))
            .collect();
        for id in pending {
            resolve(state, fixtures, &id, "cancelled")?;
        }
    } else if view == "whiteboard" {
        state
            .whiteboard
            .apply_board(crate::views::whiteboard::demo_board(), &mut state.fields);
        state.whiteboard.selected_box_id = Some("ai_box".into());
        state.whiteboard.laser_pos = Some([935.0, 335.0]);
        state.whiteboard.laser_at = Some(std::time::Instant::now());
        state.dispatch(Action::Surface("whiteboard".into()), &mut tx);
    } else if let Some(page) = view.strip_prefix("crew-") {
        state.dispatch(
            Action::SetField {
                key: "crew:page".into(),
                text: page.into(),
            },
            &mut tx,
        );
        state.dispatch(Action::Surface("crew".into()), &mut tx);
    } else if let Some(variant) = view.strip_prefix("remote-") {
        state.dispatch(Action::Surface("remote".into()), &mut tx);
        match variant {
            // The daemon's `remote_changed` after the account state moved, through the
            // production event path.
            "signed-out" => emit_daemon(
                state,
                fixtures.daemon_event("remote_changed")?,
                json!({"machines": [], "signed_in": false, "remote_access": true,
                    "access_state": "signed_out"}),
            ),
            "access-off" => {
                // A machine that turned remote access off stays listed, offline.
                let mut machines = state.daemon.machines.clone();
                for machine in machines.iter_mut().filter(|m| m["this_machine"] == true) {
                    machine["online"] = json!(false);
                }
                emit_daemon(
                    state,
                    fixtures.daemon_event("remote_changed")?,
                    json!({"machines": machines, "signed_in": true, "remote_access": false,
                        "access_state": "disabled"}),
                );
            }
            "forgotten" => {
                // Forgotten from another device: this machine left the account list.
                let machines: Vec<Value> = state
                    .daemon
                    .machines
                    .iter()
                    .filter(|m| m["this_machine"] != true)
                    .cloned()
                    .collect();
                emit_daemon(
                    state,
                    fixtures.daemon_event("remote_changed")?,
                    json!({"machines": machines, "signed_in": true, "remote_access": true,
                        "access_state": "forgotten"}),
                );
            }
            // The daemon's `remote_auth` refusal is applied once loading succeeded.
            "auth" => {}
            _ => {
                let id = state
                    .daemon
                    .machines
                    .iter()
                    .find(|m| m["this_machine"] != true)
                    .and_then(|m| m["machine_id"].as_str())
                    .map(str::to_owned)
                    .ok_or("the remote fixture has no other machine")?;
                state.expanded.insert(format!("remote-menu:{id}"));
            }
        }
    } else if let Some(name) = view.strip_prefix("popover-") {
        // Reads the session's model catalog and providers the way the composer's chips do.
        for method in ["_reirin/models/list", "_reirin/providers/list"] {
            state.dispatch(
                Action::Request {
                    method: method.into(),
                    params: state.session_params(),
                },
                &mut tx,
            );
        }
        let name = match name.strip_suffix("-full") {
            Some(name) => {
                declare_every_effort(state);
                name
            }
            None => name,
        };
        crate::views::toggle_popover(state, name);
    } else if let Some(variant) = view.strip_prefix("settings-") {
        state.dispatch(Action::Surface("settings".into()), &mut tx);
        let category = match variant {
            "permissions" | "all" | "interface" | "agent" | "notifications" | "advanced"
            | "remote" | "desktop" => variant,
            _ => "models",
        };
        // Profile categories list the profile catalog, as the category switch requests it.
        let params = json!({"scope": "profile", "workspace_root": state.snapshot()["session"]["workspace_root"]});
        state.dispatch(
            Action::Request {
                method: "_reirin/settings/get".into(),
                params,
            },
            &mut tx,
        );
        crate::views::settings_demo(state, category);
        match variant {
            "models-empty" => state.providers = json!({"providers": []}),
            "models-full" => {
                declare_every_effort(state);
                crate::views::toggle_popover(state, "settings-effort");
            }
            "models-failing" => {
                // The configured key stopped resolving for the provider in use.
                if let Some(providers) = state.providers["providers"].as_array_mut() {
                    for provider in providers.iter_mut().filter(|p| p["auth"] != "none") {
                        provider["credential"] = json!("missing");
                    }
                }
            }
            _ => {}
        }
    } else if view == "provider-form-error" {
        state.dispatch(Action::Surface("provider_add".into()), &mut tx);
        crate::views::settings_demo(state, "models");
        let exchange = fixtures
            .query("_reirin/providers/add")
            .ok_or("queries.jsonl has no providers/add")?;
        crate::views::fill_provider_form(state, &exchange.params);
        state.dispatch(
            Action::Request {
                method: "_reirin/providers/add".into(),
                params: exchange.params.clone(),
            },
            &mut tx,
        );
    } else if let Some(scene) = view
        .strip_prefix("mcp-")
        .or((view == "mcp").then_some("list"))
    {
        state.dispatch(Action::Surface("mcp".into()), &mut tx);
        crate::views::extensions::demo(state, scene, &mut tx);
    } else if let Some(scene) = view.strip_prefix("onboarding-") {
        state.dispatch(
            Action::Request {
                method: "_reirin/providers/list".into(),
                params: state.session_params(),
            },
            &mut tx,
        );
        crate::views::onboarding::demo(state, scene);
    } else if view == "error-persistent" {
        // A draft typed before the failure; the error itself is applied once loading succeeded.
        state
            .composer
            .replace_text("Summarize the open review comments");
    } else if view == "full-access-warning" {
        // The host's own config event for an unacknowledged full-access session; the shell
        // shows the warning from that state alone.
        let event = fixtures
            .unacknowledged_full_access()
            .ok_or("events.jsonl has no unacknowledged full-access config")?;
        emit(state, event, json!({}))?;
    } else if let Some(scene) = view
        .strip_prefix("palette-")
        .or((view == "palette").then_some("list"))
    {
        crate::views::palette::demo(state, scene, &mut tx)?;
    } else if view == "dialog-new-session" {
        state
            .selected
            .insert("ui:dialog".into(), vec!["new_session".into()]);
    } else if view == "dialog-remove-session" {
        let session = state.snapshot()["session"]["session_id"]
            .as_str()
            .ok_or("the attach snapshot has no session_id")?
            .to_owned();
        state
            .selected
            .insert("ui:dialog".into(), vec!["remove".into(), session]);
    } else if view == "folders-busy" {
        // The folders view after the daemon refused a removal while a turn ran.
        state.dispatch(Action::Surface("folders".into()), &mut tx);
        let message = state.tr("sidebar.demo_busy").to_owned();
        state.fields.insert(
            crate::views::pickers::FOLDER_ERROR.into(),
            rune::TextEdit::new(message),
        );
    } else if view == "tree-restore" {
        // Branch history with the first entry opened and its restore asking first.
        state.dispatch(Action::Surface("tree".into()), &mut tx);
        let first = state.view_data["entries"][0]["id"]
            .as_u64()
            .ok_or("the session tree fixture has no entries")?;
        state.dispatch(
            Action::SetField {
                key: crate::views::pickers::TREE_DETAILS.into(),
                text: first.to_string(),
            },
            &mut tx,
        );
        state
            .expanded
            .insert(format!("{}{first}", crate::views::pickers::TREE_RESTORE));
    } else if let Some(scene) = view.strip_prefix("sidebar-") {
        let session = state.snapshot()["session"]["session_id"]
            .as_str()
            .ok_or("the attach snapshot has no session_id")?
            .to_owned();
        crate::views::sidebar::demo(state, scene, &session, &mut tx)?;
    } else if let Some(tab) = view.strip_prefix("inspector-") {
        // The inspector starts closed; its demo scenes open it as a user would.
        state.inspector.set_open(true);
        state.dispatch(
            Action::SetField {
                key: "ui:inspector_tab".into(),
                text: tab.into(),
            },
            &mut tx,
        );
    } else if let Some(surface) = view.strip_prefix("visual-") {
        // The first visual of the transcript, pinned to the inspector or over the window.
        let id = state.snapshot()["blocks"]
            .as_array()
            .into_iter()
            .flatten()
            .find(|block| block["kind"] == "visual")
            .and_then(|block| block["visual_id"].as_str())
            .ok_or("the attach snapshot has no visual block")?
            .to_owned();
        if surface == "pinned" {
            state.inspector.set_open(true);
            state.dispatch(Action::PinVisual(id), &mut tx);
        } else {
            state.dispatch(Action::OpenFullscreenVisual(id), &mut tx);
        }
    } else if let Some(kind) = view.strip_prefix("interaction-") {
        let interaction = fixtures
            .interaction(|interaction| interaction["kind"] == kind)
            .ok_or_else(|| format!("interactions.jsonl has no {kind} interaction"))?
            .clone();
        // Bring it forward in the attention queue, as clicking its waiting row does.
        let id = interaction["interaction_id"]
            .as_str()
            .unwrap_or("")
            .to_owned();
        open_interaction(state, fixtures, interaction)?;
        state
            .selected
            .insert(crate::interactions::FOCUS.into(), vec![id]);
    } else if let Some(purpose) = view.strip_prefix("app-") {
        let interaction = fixtures
            .interaction(|interaction| interaction["purpose"] == purpose)
            .ok_or_else(|| format!("interactions.jsonl has no {purpose} app interaction"))?
            .clone();
        open_interaction(state, fixtures, interaction)?;
    } else if view == "transcript-app-scope" {
        // The daemon's app list arriving while the fixture turn runs and waits on its own
        // permission: the queue keeps only the turn's request.
        app_changed(state, fixtures.app_interactions.clone())?;
    } else if let Some(scene) = view.strip_prefix("sign-in") {
        crate::views::account::demo(state, scene.trim_start_matches('-'), &mut tx);
    } else if view == "update-menu" {
        state.expanded.insert(crate::views::update::MENU.into());
    } else if let Some(kind) = view.strip_prefix("complete-") {
        let exchange = fixtures
            .completion(kind)
            .ok_or_else(|| format!("queries.jsonl has no {kind} completion"))?;
        state
            .composer
            .replace_text(exchange.params["query"].as_str().unwrap_or(""));
        // The completion popup only shows for a focused composer, as in a real client.
        state.composer.focused = true;
        state.dispatch(Action::Complete, &mut tx);
    } else if let Some(name) = view.strip_prefix("command-") {
        let line = fixtures
            .commands
            .iter()
            .filter_map(|exchange| exchange.params["line"].as_str())
            .find(|line| slug(line) == name)
            .ok_or_else(|| format!("commands.jsonl has no command for {view}"))?;
        state.dispatch(Action::Command(line.to_owned()), &mut tx);
    } else if view == "detail" {
        let exchange = fixtures
            .query("_reirin/session/block_detail")
            .ok_or("queries.jsonl has no block_detail")?;
        let block_id = exchange.params["block_id"]
            .as_str()
            .ok_or("block_detail fixture has no block_id")?
            .to_owned();
        state
            .selected
            .insert("ui:detail".into(), vec![block_id.clone()]);
        state.dispatch(Action::Surface("detail".into()), &mut tx);
        state.dispatch(
            Action::Request {
                method: "_reirin/session/block_detail".into(),
                params: json!({"session_id": state.active, "block_id": block_id}),
            },
            &mut tx,
        );
    } else if view == "progress-services" {
        // Review's Run, answered by the fixture daemon as `/review` would.
        state.dispatch(Action::Surface("progress".into()), &mut tx);
        state.dispatch(
            Action::Request {
                method: "_reirin/services/run".into(),
                params: json!({"session_id": state.active, "service": "review"}),
            },
            &mut tx,
        );
    } else if !view.starts_with("transcript") {
        state.dispatch(Action::Surface(view.to_owned()), &mut tx);
    }
    // The fixture daemon's profile language is `auto`; the requested locale stays the chrome
    // locale so every view renders in each language.
    state.locale = locale.to_owned();
    crate::app::set_language(locale);
    if let Some(error) = state.error.take() {
        return Err(format!("{view}: {error}"));
    }
    if view == "remote-auth" {
        // An expired remote account: Sign in runs the host's `/login` flow.
        state.error = Some("remote sign-in expired".into());
        state.error_code = Some("remote_auth".into());
        state.error_method = Some("_reirin/remote/machines".into());
    }
    if view == "error-persistent" {
        // A refused submission keeps the draft; later unrelated actions leave the error shown.
        state.error = Some("The model provider rejected the request: rate limited".into());
        state.error_method = Some("_reirin/turn/submit".into());
        state.dispatch(Action::ToggleBlock("ui:unrelated".into()), &mut tx);
        state.dispatch(Action::DraftChanged, &mut tx);
    }
    Ok(())
}

/// Every reasoning effort a provider can declare, as claude-opus-5-5 does; the recorded
/// catalog's model declares only three.
fn declare_every_effort(state: &mut State) {
    let current = state.snapshot()["config"]["model"].clone();
    if let Some(models) = state.models["models"].as_array_mut() {
        for model in models.iter_mut().filter(|model| model["id"] == current) {
            model["reasoning_efforts"] =
                json!(["none", "minimal", "low", "medium", "high", "xhigh", "max"]);
        }
    }
}

fn begin(state: &mut State, fixtures: &Fixtures, dark: bool) -> Result<(), String> {
    state.demo = true;
    state.dark = Some(dark);
    let mut tx = Tx::default();
    state.event(ClientEvent::Connected(fixtures.initialize.clone()), &mut tx);
    for event in &fixtures.daemon_events {
        state.event(
            ClientEvent::Notification {
                method: "_reirin/daemon/event".into(),
                params: event.clone(),
            },
            &mut tx,
        );
    }
    if state.snapshot().is_null() {
        return Err(format!(
            "the fixture session did not attach: {}",
            state.error.take().unwrap_or_default()
        ));
    }
    preload_blobs(state, fixtures)
}

/// Decodes every image the transcript and draft reference from its `blob/get` fixture, as the
/// live worker's `download_blob` does, and waits for each so the first frame shows it.
fn preload_blobs(state: &mut State, fixtures: &Fixtures) -> Result<(), String> {
    let snapshot = state.snapshot();
    let mut ids: Vec<String> = snapshot["blocks"]
        .as_array()
        .into_iter()
        .flatten()
        .flat_map(|block| block["images"].as_array().into_iter().flatten())
        .chain(
            snapshot["draft"]["attachments"]
                .as_array()
                .into_iter()
                .flatten(),
        )
        .filter(|blob| {
            blob["mime_type"]
                .as_str()
                .is_some_and(|mime| mime.starts_with("image/"))
        })
        .filter_map(|blob| blob["blob_id"].as_str().map(str::to_owned))
        .collect();
    // Visual scenes stored as blobs, then the images their scenes draw.
    let scenes: Vec<String> = crate::views::visual::blocks(state)
        .filter(|block| !block["scene"].is_object())
        .filter_map(|block| block["scene_blob_id"].as_str().map(str::to_owned))
        .collect();
    for id in scenes {
        if let Entry::Vacant(entry) = state.visual_scenes.entry(id) {
            let id = entry.key();
            let bytes = fixtures.blob_bytes(id)?;
            let scene =
                serde_json::from_slice(&bytes).map_err(|error| format!("scene {id}: {error}"))?;
            entry.insert(scene);
        }
    }
    for block in crate::views::visual::blocks(state) {
        if let Some(scene) = crate::views::visual::scene(state, block) {
            ids.extend(crate::views::visual::image_blobs(scene));
        }
    }
    let cache = rune::ImageCache::new(std::sync::Arc::new(|| {}));
    for id in ids {
        if state.blob_images.contains_key(&id) {
            continue;
        }
        let bytes = fixtures.blob_bytes(&id)?;
        let image = cache.load(bytes);
        image
            .wait()
            .map_err(|error| format!("blob {id}: {error}"))?;
        state.blob_images.insert(id, image);
    }
    Ok(())
}

impl Fixtures {
    /// One blob's bytes from its recorded `blob/get` chunks, as `download_blob` assembles them.
    fn blob_bytes(&self, id: &str) -> Result<Vec<u8>, String> {
        let mut bytes = Vec::new();
        loop {
            let exchange = self
                .queries
                .iter()
                .find(|exchange| {
                    exchange.method == "_reirin/blob/get"
                        && exchange.params["blob_id"] == id
                        && exchange.params["offset"].as_u64() == Some(bytes.len() as u64)
                })
                .ok_or_else(|| {
                    format!(
                        "queries.jsonl has no blob/get for {id} at offset {}",
                        bytes.len()
                    )
                })?;
            let value = exchange.result.clone()?;
            let data = value["data_b64"]
                .as_str()
                .ok_or("blob/get: missing data_b64")?;
            let chunk = base64::engine::general_purpose::STANDARD
                .decode(data)
                .map_err(|error| format!("blob/get {id}: {error}"))?;
            let eof = value["eof"].as_bool().ok_or("blob/get: missing eof")?;
            if chunk.is_empty() && !eof {
                return Err(format!("blob/get {id}: empty non-final chunk"));
            }
            bytes.extend_from_slice(&chunk);
            if eof {
                return Ok(bytes);
            }
        }
    }
}

/// The recorded review of a pending interaction. A `review_blob` answer is materialized from
/// its recorded chunks, as the client does, and the reply names its interaction like the
/// live worker's reply context.
fn file_review(fixtures: &Fixtures, params: &Value) -> Result<Value, String> {
    let mut review = fixtures.answer(crate::app::FILE_REVIEW_METHOD, params)?;
    if let Some(id) = review["review_blob"]["blob_id"].as_str() {
        let bytes = fixtures.blob_bytes(id)?;
        review = serde_json::from_slice(&bytes).map_err(|error| format!("review blob: {error}"))?;
    }
    review["__client_interaction_id"] = params["interaction_id"].clone();
    Ok(review)
}

/// Demo-only replies for arbitrary explorer requests, shaped like native and indexed
/// `_reirin/complete` results. Other pickers continue reading the exported host fixtures.
pub(crate) fn explorer_completion(params: &Value) -> Option<Value> {
    let query = params["query"].as_str()?;
    let (indexed, rows): (bool, &[(&str, bool)]) = match query {
        "@\"./" => (
            false,
            &[("./docs", true), ("./src", true), ("./README.md", false)],
        ),
        "@\"./docs/" => (
            false,
            &[("./docs/desktop", true), ("./docs/設計 ノート.md", false)],
        ),
        "@\"./docs/desktop/" => (
            false,
            &[
                ("./docs/desktop/architecture.md", false),
                ("./docs/desktop/protocol.md", false),
            ],
        ),
        "@\"./src/" => (false, &[("./src/main.zig", false)]),
        "@\"protocol" | "@\"pro" => (
            true,
            &[
                ("docs/desktop/protocol.md", false),
                ("src/protocol_test.zig", false),
            ],
        ),
        _ => (true, &[]),
    };
    let items: Vec<_> = rows.iter().map(|(label, directory)| {
        let suffix = if *directory { "/" } else { "" };
        let insert = format!("@\"{label}{suffix}\"");
        json!({"label":label,"detail":if *directory {"directory"} else {"file"},"insert":insert})
    }).collect();
    Some(
        json!({"items":items,"indexed":indexed,"generation":1,"source_count":items.len(),"loading":false,"unavailable":false}),
    )
}

/// Answers `method` from the fixtures, or reduces it into fixture-shaped events, and delivers
/// the result through the app's reply path.
pub fn request(state: &mut State, method: &str, params: Value) {
    let result = fixtures(CONNECTION_LOCALE.get()).and_then(|fixtures| match method {
        "_reirin/draft/update" => update_draft(state, fixtures, &params),
        "_reirin/turn/submit" => submit_turn(state, fixtures, &params),
        "_reirin/interaction/respond" => respond(state, fixtures, &params),
        "_reirin/interaction/cancel" => {
            let id = params["interaction_id"].as_str().ok_or("invalid_params")?;
            pending(state, id)?;
            resolve(state, fixtures, id, "cancelled").map(|()| json!({}))
        }
        "_reirin/whiteboard/get" => {
            Ok(json!({ "whiteboard": crate::views::whiteboard::demo_board() }))
        }
        "_reirin/command/execute" => execute(state, fixtures, &params),
        // The fixture attach snapshot is the session's starting state; once attached, the
        // demo's own events are authoritative, so a reattach returns the reduced snapshot as
        // a daemon returns its current one.
        "_reirin/session/attach" => match params["session_id"]
            .as_str()
            .and_then(|id| state.sessions.get(id))
            .and_then(|store| store.snapshot.clone())
        {
            Some(snapshot) => Ok(json!({"snapshot": snapshot})),
            None => fixtures.answer(method, &params),
        },
        crate::app::FILE_REVIEW_METHOD => file_review(fixtures, &params),
        // A search names its query, as the live worker's reply context does.
        "_reirin/session/list" => fixtures.answer(method, &params).map(|mut value| {
            if let Some(query) = params["query"].as_str() {
                value["__client_query"] = json!(query);
            }
            value
        }),
        _ => fixtures.answer(method, &params),
    });
    state.reply(method, result, &mut Tx::default());
}

/// `Action::Submit` in demo mode: the same draft update then turn submit the worker sends,
/// for the draft frozen at the keypress.
pub fn submit(state: &mut State, mode: &str, draft: Value) {
    let result = fixtures(CONNECTION_LOCALE.get()).and_then(|fixtures| {
        let revision = update_draft(state, fixtures, &draft)?["revision"].clone();
        submit_turn(
            state,
            fixtures,
            &json!({"session_id": state.active, "draft_revision": revision, "mode": mode}),
        )
    });
    state.reply("_reirin/turn/submit", result, &mut Tx::default());
}

/// An interactive visual's structured turn in demo mode, as the host admits it: at the current
/// draft revision, which it leaves unconsumed, starting a turn whose user block is the
/// action's label carrying the `visual_action`.
pub fn submit_visual(state: &mut State, mode: &str, revision: u64, action: Value) {
    let result = fixtures(CONNECTION_LOCALE.get())
        .and_then(|fixtures| submit_visual_turn(state, fixtures, mode, revision, action));
    state.reply(crate::app::VISUAL_SUBMIT, result, &mut Tx::default());
}

fn submit_visual_turn(
    state: &mut State,
    fixtures: &Fixtures,
    mode: &str,
    revision: u64,
    action: Value,
) -> Result<Value, String> {
    let snapshot = state.snapshot();
    if snapshot["draft"]["revision"].as_u64() != Some(revision) {
        return Err("draft_conflict".into());
    }
    let running = snapshot["session"]["running"].as_bool().unwrap_or(false);
    match mode {
        "prompt" if running => return Err("session_busy".into()),
        "prompt" | "steer" => (),
        _ => return Err("invalid_params".into()),
    }
    let last_block = snapshot["blocks"]
        .as_array()
        .and_then(|blocks| blocks.last())
        .map(|block| block["block_id"].clone());
    let seq = snapshot["seq"].as_u64().unwrap_or(0);
    let turn_id = (mode == "prompt").then(|| format!("demo-turn-{}", seq + 1));
    if let Some(turn_id) = &turn_id {
        emit(
            state,
            fixtures.event("turn_started")?,
            json!({"turn_id": turn_id, "root": "foreground"}),
        )?;
    }
    let mut block = fixtures.block("user")?.clone();
    let object = block
        .as_object_mut()
        .ok_or("user block fixture is not an object")?;
    let ordinal = state.snapshot()["seq"].as_u64().unwrap_or(0) + 1;
    object.insert(
        "block_id".into(),
        json!(format!(
            "{}-user-{ordinal}",
            turn_id.as_deref().unwrap_or("steer")
        )),
    );
    match &turn_id {
        Some(turn_id) => object.insert("turn_id".into(), json!(turn_id)),
        None => object.remove("turn_id"),
    };
    object.insert("text".into(), action["label"].clone());
    object.insert("images".into(), json!([]));
    object.insert("skills".into(), json!([]));
    object.insert("steering".into(), json!(mode == "steer"));
    object.insert("queued".into(), Value::Null);
    object.remove("correction");
    object.insert("visual_action".into(), action);
    emit(
        state,
        fixtures.event("block_added")?,
        json!({"block": block, "after": last_block}),
    )?;
    Ok(turn_id.map_or_else(|| json!({}), |turn_id| json!({"turn_id": turn_id})))
}

/// A visual's scene blob from its recorded `blob/get` chunks.
pub(crate) fn visual_scene(id: &str) -> Result<Value, String> {
    let bytes = fixtures(CONNECTION_LOCALE.get())?.blob_bytes(id)?;
    serde_json::from_slice(&bytes).map_err(|error| format!("scene {id}: {error}"))
}

/// Applies a session event built from a fixture event of the same type, at the next seq.
fn emit(state: &mut State, template: &Value, fields: Value) -> Result<(), String> {
    let session = state.active.clone().ok_or("session_not_found")?;
    let seq = state.snapshot()["seq"]
        .as_u64()
        .ok_or("session_not_found")?
        + 1;
    let mut params = template.clone();
    let object = params
        .as_object_mut()
        .ok_or("fixture event is not an object")?;
    if let Value::Object(fields) = fields {
        object.extend(fields);
    }
    object.insert("session_id".into(), json!(session));
    object.insert("seq".into(), json!(seq));
    let kind = object["type"].clone();
    state.event(
        ClientEvent::Notification {
            method: "_reirin/session/event".into(),
            params,
        },
        &mut Tx::default(),
    );
    if state.snapshot()["seq"].as_u64() != Some(seq) {
        return Err(format!("the session store rejected the demo {kind} event"));
    }
    Ok(())
}

fn emit_daemon(state: &mut State, template: &Value, fields: Value) {
    let mut params = template.clone();
    if let (Some(object), Value::Object(fields)) = (params.as_object_mut(), fields) {
        object.extend(fields);
        object.insert("seq".into(), json!(state.daemon.seq + 1));
    }
    state.event(
        ClientEvent::Notification {
            method: "_reirin/daemon/event".into(),
            params,
        },
        &mut Tx::default(),
    );
}

fn update_draft(state: &mut State, fixtures: &Fixtures, params: &Value) -> Result<Value, String> {
    if params["session_id"] != json!(state.active) {
        return Err("session_not_found".into());
    }
    let current = state.snapshot()["draft"]["revision"]
        .as_u64()
        .ok_or("session_not_found")?;
    if params["base_revision"].as_u64() != Some(current) {
        return Err("draft_conflict".into());
    }
    let revision = current + 1;
    emit(
        state,
        fixtures.event("draft")?,
        json!({
            "draft": {"revision": revision, "text": params["text"], "attachments": params["attachments"], "skills": params["skills"]},
            "origin_connection_id": fixtures.connection_id(),
        }),
    )?;
    Ok(json!({"revision": revision}))
}

/// The host's `turn/submit` admission (`registry.zig` `submitRevision`): the revision must be
/// current, a prompt needs an idle session, background starts a new root, and steering carries no attachments.
fn submit_turn(state: &mut State, fixtures: &Fixtures, params: &Value) -> Result<Value, String> {
    if params["session_id"] != json!(state.active) {
        return Err("session_not_found".into());
    }
    let snapshot = state.snapshot();
    let draft = snapshot["draft"].clone();
    let running = snapshot["session"]["running"].as_bool().unwrap_or(false);
    let last_block = snapshot["blocks"]
        .as_array()
        .and_then(|blocks| blocks.last())
        .map(|block| block["block_id"].clone());
    if params["draft_revision"].as_u64() != draft["revision"].as_u64() {
        return Err("draft_conflict".into());
    }
    let mode = params["mode"].as_str().unwrap_or("");
    let attachments = draft["attachments"].as_array().cloned().unwrap_or_default();
    match mode {
        "prompt" if running => return Err("session_busy".into()),
        "steer" if !attachments.is_empty() => return Err("invalid_params".into()),
        "prompt" | "background" | "steer" | "follow_up" => (),
        _ => return Err("invalid_params".into()),
    }
    let root_mode = mode == "prompt" || mode == "background";
    if mode == "background" && running {
        let mut background = snapshot["background"]
            .as_array()
            .cloned()
            .unwrap_or_default();
        if let Some(previous) = snapshot["blocks"].as_array().and_then(|blocks| {
            blocks.iter().rev().find(|block| {
                block["kind"] == "user"
                    && block["turn_id"].is_string()
                    && !background
                        .iter()
                        .any(|row| row["turn_id"] == block["turn_id"])
            })
        }) {
            background.push(json!({
                "turn_id": previous["turn_id"], "title": previous["text"],
                "state": "running", "started_at_ms": previous["created_at_ms"],
            }));
        }
        emit(
            state,
            fixtures.event("background")?,
            json!({"background": background}),
        )?;
    }
    let revision = draft["revision"].as_u64().unwrap_or(0) + 1;
    emit(
        state,
        fixtures.event("draft")?,
        json!({
            "draft": {"revision": revision, "text": "", "attachments": [], "skills": []},
            "origin_connection_id": fixtures.connection_id(),
        }),
    )?;
    let seq = state.snapshot()["seq"].as_u64().unwrap_or(0);
    let turn_id = root_mode.then(|| format!("demo-turn-{}", seq + 1));
    if let Some(turn_id) = &turn_id {
        emit(
            state,
            fixtures.event("turn_started")?,
            json!({"turn_id": turn_id, "root": "foreground"}),
        )?;
    }
    let mut block = fixtures.block("user")?.clone();
    let object = block
        .as_object_mut()
        .ok_or("user block fixture is not an object")?;
    let ordinal = state.snapshot()["seq"].as_u64().unwrap_or(0) + 1;
    object.insert(
        "block_id".into(),
        json!(format!(
            "{}-user-{ordinal}",
            turn_id.as_deref().unwrap_or("queued")
        )),
    );
    match &turn_id {
        Some(turn_id) => {
            object.insert("turn_id".into(), json!(turn_id));
        }
        None => {
            object.remove("turn_id");
        }
    }
    object.insert("text".into(), draft["text"].clone());
    object.insert("images".into(), json!(attachments));
    object.insert("skills".into(), draft["skills"].clone());
    object.insert("steering".into(), json!(mode == "steer"));
    object.insert(
        "queued".into(),
        if root_mode { Value::Null } else { json!(mode) },
    );
    // Corrections are computed by the host from the prompt; the fixture block's correction
    // describes its own text, not the typed one.
    object.remove("correction");
    // The fixture template anchors its block after `block-user`; a demo block follows the
    // transcript's current last block, or is appended to an empty one.
    let fields = json!({"block": block, "after": last_block});
    emit(state, fixtures.event("block_added")?, fields)?;
    Ok(turn_id.map_or_else(|| json!({}), |turn_id| json!({"turn_id": turn_id})))
}

fn pending(state: &State, id: &str) -> Result<Value, String> {
    state.snapshot()["interactions"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|interaction| interaction["interaction_id"] == id)
        .cloned()
        .ok_or_else(|| "interaction_closed".to_owned())
}

fn respond(state: &mut State, fixtures: &Fixtures, params: &Value) -> Result<Value, String> {
    let id = params["interaction_id"].as_str().ok_or("invalid_params")?;
    let interaction = pending(state, id)?;
    if !valid_response(&interaction, &params["value"]) {
        return Err("invalid_params".into());
    }
    resolve(state, fixtures, id, "answered")?;
    Ok(json!({}))
}

/// Settles a pending interaction the way the daemon does: a turn one through the session and
/// daemon streams, an app one by sending the remaining app list.
fn resolve(
    state: &mut State,
    fixtures: &Fixtures,
    id: &str,
    resolution: &str,
) -> Result<(), String> {
    if crate::interactions::app_scoped(&pending(state, id)?) {
        let rest: Vec<Value> = state.snapshot()["interactions"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|it| crate::interactions::app_scoped(it) && it["interaction_id"] != id)
            .cloned()
            .collect();
        return app_changed(state, rest);
    }
    emit(
        state,
        fixtures.event("interaction_resolved")?,
        json!({
            "interaction_id": id, "resolution": resolution, "by_connection_id": fixtures.connection_id(),
        }),
    )?;
    let session = state.active.clone();
    emit_daemon(
        state,
        fixtures.daemon_event("attention_cleared")?,
        json!({"session_id": session, "interaction_id": id}),
    );
    Ok(())
}

/// `_reirin/interaction/changed` for the active session: its whole app-scoped list.
fn app_changed(state: &mut State, interactions: Vec<Value>) -> Result<(), String> {
    let session = state.active.clone().ok_or("session_not_found")?;
    state.event(
        ClientEvent::Notification {
            method: "_reirin/interaction/changed".into(),
            params: json!({"session_id": session, "interactions": interactions}),
        },
        &mut Tx::default(),
    );
    match state.error.take() {
        Some(error) => Err(error),
        None => Ok(()),
    }
}

fn open_interaction(
    state: &mut State,
    fixtures: &Fixtures,
    interaction: Value,
) -> Result<(), String> {
    if crate::interactions::app_scoped(&interaction) {
        // App prompts raise no attention and never enter the session stream.
        let id = interaction["interaction_id"].clone();
        let mut list: Vec<Value> = state.snapshot()["interactions"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|it| crate::interactions::app_scoped(it) && it["interaction_id"] != id)
            .cloned()
            .collect();
        list.push(interaction);
        return app_changed(state, list);
    }
    let fields = json!({"session_id": state.active, "interaction_id": interaction["interaction_id"],
        "kind": interaction["kind"], "title": interaction["title"]});
    // Reopening an interaction the attach snapshot already holds replaces it in place.
    emit(
        state,
        fixtures.event("interaction_opened")?,
        json!({"interaction": interaction}),
    )?;
    emit_daemon(state, fixtures.daemon_event("attention")?, fields);
    Ok(())
}

fn execute(state: &mut State, fixtures: &Fixtures, params: &Value) -> Result<Value, String> {
    let line = params["line"].as_str().ok_or("invalid_params")?;
    let outcome = fixtures
        .command(line)
        .ok_or_else(|| format!("not_supported: no protocol fixture for {line}"))?
        .result
        .clone()?;
    if outcome["kind"] == "interaction" {
        let id = outcome["interaction_id"]
            .as_str()
            .ok_or("interaction outcome has no interaction_id")?;
        if pending(state, id).is_err() {
            let interaction = fixtures
                .interaction(|interaction| interaction["interaction_id"] == id)
                .ok_or_else(|| format!("interactions.jsonl has no {id}"))?
                .clone();
            open_interaction(state, fixtures, interaction)?;
        }
    }
    Ok(outcome)
}

fn option_ids(options: &Value) -> Vec<&str> {
    options
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|option| option["id"].as_str())
        .collect()
}

fn valid_selection(selected: &Value, options: &Value, multi: &Value) -> bool {
    let (Some(selected), Some(multi)) = (selected.as_array(), multi.as_bool()) else {
        return false;
    };
    let known = option_ids(options);
    (multi || selected.len() <= 1)
        && selected.iter().enumerate().all(|(index, item)| {
            item.as_str().is_some_and(|id| known.contains(&id)) && !selected[..index].contains(item)
        })
}

fn valid_answers(interaction: &Value, value: &Value) -> bool {
    let (Some(questions), Some(answers)) = (
        interaction["questions"].as_array(),
        value["answers"].as_array(),
    ) else {
        return false;
    };
    answers.len() == questions.len()
        && questions.iter().all(|question| {
            let mut matching = answers
                .iter()
                .filter(|answer| answer["id"] == question["id"]);
            let (Some(answer), None) = (matching.next(), matching.next()) else {
                return false;
            };
            let other = answer.get("other").filter(|other| !other.is_null());
            let selected = answer["selected"].as_array().map_or(0, Vec::len);
            other.is_none_or(|other| other.is_string() && question["allow_other"] == true)
                && valid_selection(
                    &answer["selected"],
                    &question["options"],
                    &question["multi"],
                )
                && (selected > 0 || other.is_some())
                && !(other.is_some() && selected > 0 && question["multi"] != true)
        })
}

/// With `actions`, the response must name a known action; only a submit action enforces
/// required fields, but every provided field is still type- and option-checked.
fn valid_form(interaction: &Value, value: &Value) -> bool {
    let (Some(values), Some(fields)) = (
        value["values"].as_object(),
        interaction["fields"].as_array(),
    ) else {
        return false;
    };
    let enforce_required = match interaction["actions"].as_array() {
        Some(actions) => {
            let Some(role) = actions
                .iter()
                .find(|action| action["id"] == value["action"])
                .map(|action| &action["role"])
            else {
                return false;
            };
            role == "submit"
        }
        None => value.get("action").is_none(),
    };
    if !enforce_required && interaction["actions"].is_null() {
        return false;
    }
    fields.iter().all(|field| {
        let Some(id) = field["id"].as_str() else {
            return false;
        };
        let required = enforce_required && field["required"] == true;
        let Some(value) = values.get(id) else {
            return !required;
        };
        match field["type"].as_str() {
            Some("bool") => value.is_boolean(),
            Some("number") => value.is_number(),
            Some(kind) => value.as_str().is_some_and(|text| {
                (kind != "select" || option_ids(&field["options"]).contains(&text))
                    && !(required && text.is_empty())
            }),
            None => false,
        }
    })
}

/// The host's response validation (`interactions.zig` `validate`), so a demo script fails the
/// same way a daemon would.
fn valid_response(interaction: &Value, value: &Value) -> bool {
    if !value.is_object() {
        return false;
    }
    match interaction["kind"].as_str().unwrap_or("") {
        "permission" => {
            value["choice_id"]
                .as_str()
                .is_some_and(|choice| option_ids(&interaction["choices"]).contains(&choice))
                && value.get("feedback").is_none_or(Value::is_string)
        }
        "secret" => value["secret"].is_string(),
        "confirm" => match value["confirmed"].as_bool() {
            Some(true) => interaction["typed_confirmation"]
                .as_str()
                .is_none_or(|expected| value["typed"].as_str() == Some(expected)),
            Some(false) => true,
            None => false,
        },
        "choice" => {
            valid_selection(
                &value["selected"],
                &interaction["options"],
                &interaction["multi"],
            ) && value["selected"]
                .as_array()
                .is_some_and(|selected| !selected.is_empty())
        }
        "question" => valid_answers(interaction, value),
        "form" => valid_form(interaction, value),
        "elicitation" => matches!(
            value["action"].as_str(),
            Some("accept" | "decline" | "cancel")
        ),
        // A blocking visual answers with the action it submitted, at the revision it showed.
        "visual" => {
            value["visual_id"] == interaction["visual_id"]
                && value["state_rev"].is_u64()
                && value["action_id"].is_string()
                && value["label"].is_string()
                && interaction["state_rev"]
                    .as_u64()
                    .is_none_or(|rev| value["state_rev"].as_u64() == Some(rev))
        }
        // Device login is settled by the host's authorization poll, never by a client.
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rune::{Key, KeyEvent, Mods};

    fn demo(view: &str) -> State {
        let mut state = State::default();
        load(&mut state, view, "en", false).unwrap_or_else(|error| panic!("{view}: {error}"));
        state.prepare_fields();
        state
    }

    fn blocks(state: &State) -> Vec<Value> {
        state.snapshot()["blocks"]
            .as_array()
            .cloned()
            .unwrap_or_default()
    }
    fn revision(state: &State) -> u64 {
        state.snapshot()["draft"]["revision"].as_u64().unwrap()
    }
    fn key(key: Key) -> KeyEvent {
        KeyEvent {
            key,
            mods: Mods::default(),
        }
    }

    #[test]
    fn every_view_loads_in_every_locale() {
        let views = views().unwrap();
        assert!(
            views.iter().any(|view| view == "interaction-permission"),
            "{views:?}"
        );
        for view in &views {
            for locale in LOCALES {
                let mut state = State::default();
                load(&mut state, view, locale, true)
                    .unwrap_or_else(|error| panic!("{view} {locale}: {error}"));
                assert_eq!(state.locale, *locale);
                assert_eq!(state.dark, Some(true));
                if let Some(kind) = view.strip_prefix("interaction-") {
                    assert!(
                        state.snapshot()["interactions"]
                            .as_array()
                            .unwrap()
                            .iter()
                            .any(|i| i["kind"] == kind),
                        "{view}"
                    );
                } else if let Some(kind) = view.strip_prefix("block-") {
                    let split = kind == "diff-split";
                    let kind = if split { "diff" } else { kind };
                    let blocks = blocks(&state);
                    assert_eq!(
                        (blocks.len(), blocks[0]["kind"].as_str()),
                        (1, Some(kind)),
                        "{view}"
                    );
                    if kind == "diff" {
                        let diff = &state.diffs[blocks[0]["block_id"].as_str().unwrap()];
                        let expected = if split {
                            rune_kit::diff::DiffMode::Split
                        } else {
                            rune_kit::diff::DiffMode::Unified
                        };
                        assert_eq!((state.split_diff, diff.mode()), (split, expected), "{view}");
                    }
                    assert!(
                        state.snapshot()["interactions"]
                            .as_array()
                            .unwrap()
                            .is_empty(),
                        "{view}"
                    );
                } else if view == "whiteboard" {
                    assert_eq!(state.surface.as_str(), "whiteboard", "{view}");
                } else if let Some(page) = view.strip_prefix("crew-") {
                    assert_eq!(
                        (
                            state.surface.as_str(),
                            state.fields["crew:page"].text.as_str()
                        ),
                        ("crew", page),
                        "{view}"
                    );
                    assert_eq!(
                        state.view_data["kind"], "crew",
                        "{view} shows the crew/get fixture"
                    );
                } else if view == "full-access-warning" {
                    let encoded = &fixtures(locale)
                        .unwrap()
                        .unacknowledged_full_access()
                        .unwrap()["config"];
                    assert_eq!(
                        &state.snapshot()["config"],
                        encoded,
                        "{view} applies the host config"
                    );
                    assert_eq!(
                        state.snapshot()["config"]["full_access_acknowledged"],
                        false,
                        "{view}"
                    );
                    assert!(
                        state.full_access_warning_visible(),
                        "{view} shows the warning"
                    );
                } else if view == "dialog-new-session" {
                    assert_eq!(state.selected["ui:dialog"], ["new_session"], "{view}");
                } else if view == "dialog-remove-session" {
                    assert_eq!(
                        state.selected["ui:dialog"],
                        ["remove", "session-protocol-demo"],
                        "{view}"
                    );
                    assert!(
                        state.daemon.sessions.contains_key("session-protocol-demo"),
                        "{view} names a listed session"
                    );
                } else if let Some(tab) = view.strip_prefix("inspector-") {
                    assert_eq!(state.fields["ui:inspector_tab"].text, tab, "{view}");
                } else if view.starts_with("complete-") {
                    assert!(
                        !state.completions["items"].as_array().unwrap().is_empty(),
                        "{view}"
                    );
                } else if view.starts_with("command-") {
                    assert!(
                        matches!(
                            state.surface.as_str(),
                            "output" | "model_picker" | "transcript"
                        ),
                        "{view}: {}",
                        state.surface
                    );
                } else if view == "remote" {
                    assert_eq!(state.remote["access_state"], "enabled", "{view}");
                    let machines = &state.daemon.machines;
                    assert!(machines.iter().any(|m| m["this_machine"] == true), "{view}");
                } else if SURFACES
                    .iter()
                    .any(|(name, method)| *name == view.as_str() && method.is_some())
                {
                    assert!(!state.view_data.is_null(), "{view} has no query data");
                }
            }
        }
    }

    #[test]
    fn resource_queries_answer_only_for_the_addressed_resource() {
        let fixtures = fixtures("en").unwrap();
        let image = fixtures
            .answer(
                "_reirin/blob/get",
                &json!({"blob_id": "blob-transport-diagram", "offset": 0, "length": 192 * 1024}),
            )
            .unwrap();
        assert!(
            image["data_b64"]
                .as_str()
                .is_some_and(|data| data.starts_with("iVBOR")),
            "the PNG fixture"
        );
        let error = fixtures
            .answer(
                "_reirin/blob/get",
                &json!({"blob_id": "blob-unrecorded", "offset": 0, "length": 1}),
            )
            .unwrap_err();
        assert!(error.starts_with("not_supported"), "{error}");
        // The trace outcome's blob, once its fixture lands, answers with its own bytes.
        if let Some(trace) = fixtures
            .command("/trace")
            .and_then(|exchange| exchange.result.as_ref().ok())
        {
            let blob = &trace["snapshot"];
            let body = fixtures
                .answer(
                    "_reirin/blob/get",
                    &json!({"blob_id": blob["blob_id"], "offset": 0, "length": blob["size"]}),
                )
                .unwrap();
            let bytes = base64::engine::general_purpose::STANDARD
                .decode(body["data_b64"].as_str().unwrap())
                .unwrap();
            assert_eq!(
                (bytes.len() as u64, body["eof"].as_bool()),
                (blob["size"].as_u64().unwrap(), Some(true))
            );
            assert!(bytes.starts_with(b"# "), "the trace markdown, not the PNG");
        }
    }

    #[test]
    fn each_locale_renders_its_own_daemon_encoding() {
        for locale in LOCALES {
            let fixtures = fixtures(locale).unwrap_or_else(|error| panic!("{locale}: {error}"));
            let encoded = fixtures.interaction(|i| i["kind"] == "permission").unwrap();
            let mut state = State::default();
            load(&mut state, "interaction-permission", locale, false).unwrap();
            let shown = state.snapshot()["interactions"]
                .as_array()
                .unwrap()
                .iter()
                .find(|i| i["interaction_id"] == encoded["interaction_id"])
                .unwrap()
                .clone();
            // The demo passes host strings through untouched; the locale set provides them.
            assert_eq!(
                (&shown["title"], &shown["choices"]),
                (&encoded["title"], &encoded["choices"]),
                "{locale}"
            );
            // A later demo request still reads the connection's locale set.
            state.dispatch(
                Action::Request {
                    method: "_reirin/session/tree".into(),
                    params: state.session_params(),
                },
                &mut Tx::default(),
            );
            assert_eq!(
                state.view_data,
                fixtures.answer("_reirin/session/tree", &json!({})).unwrap(),
                "{locale}"
            );
        }
    }

    #[test]
    fn transcript_carries_every_fixture_block_kind() {
        let state = demo("transcript");
        let fixtures = fixtures("en").unwrap();
        let shown: Vec<_> = blocks(&state)
            .iter()
            .map(|block| block["kind"].clone())
            .collect();
        for event in &fixtures.blocks {
            assert!(
                shown.contains(&event["block"]["kind"]),
                "{}",
                event["block"]["kind"]
            );
        }
        assert!(state.daemon.sessions.contains_key("session-protocol-demo"));
        assert!(!state.daemon.machines.is_empty());
        let image = &state.blob_images["blob-transport-diagram"];
        assert_eq!(image.wait().ok(), Some([1, 1]), "the fixture PNG decodes");
    }

    #[test]
    fn typed_follow_up_is_submitted_as_a_queued_user_block() {
        let mut state = demo("transcript");
        let mut tx = Tx::default();
        let text = format!("{} Include replay gaps.", state.composer.text);
        let before = (blocks(&state).len(), revision(&state));
        state.composer.replace_text(&text);
        state.dispatch(Action::Submit("follow_up"), &mut tx);
        assert_eq!(state.error, None);
        let blocks = blocks(&state);
        assert_eq!(blocks.len(), before.0 + 1);
        let user = blocks.last().unwrap();
        assert_eq!(
            (
                user["kind"].as_str(),
                user["text"].as_str(),
                user["queued"].as_str()
            ),
            (Some("user"), Some(text.as_str()), Some("follow_up"))
        );
        assert_eq!(revision(&state), before.1 + 2, "updated, then consumed");
        assert_eq!(state.snapshot()["draft"]["text"], "");
        assert_eq!(state.composer.text, "");
        assert_eq!(state.history, [text]);
    }

    #[test]
    fn background_submission_hands_off_running_root_and_consumes_exact_draft() {
        let mut state = demo("transcript");
        let before_revision = revision(&state);
        let previous = blocks(&state)
            .iter()
            .find(|block| block["kind"] == "user")
            .unwrap()["turn_id"]
            .clone();
        state.composer.replace_text("Next foreground request");
        state.dispatch(Action::Submit("background"), &mut Tx::default());
        assert_eq!(state.error, None);
        assert!(
            state.snapshot()["background"]
                .as_array()
                .unwrap()
                .iter()
                .any(|row| { row["turn_id"] == previous && row["state"] == "running" })
        );
        let state_blocks = blocks(&state);
        let user = state_blocks.last().unwrap();
        assert_eq!(user["text"], "Next foreground request");
        assert_ne!(user["turn_id"], previous);
        assert_eq!(user["queued"], Value::Null);
        assert_eq!(user["steering"], false);
        assert_eq!(revision(&state), before_revision + 2);
        assert_eq!(state.snapshot()["draft"]["text"], "");
        assert_eq!(state.history, ["Next foreground request"]);
    }

    #[test]
    fn submit_follows_host_admission() {
        let mut state = demo("transcript");
        let mut tx = Tx::default();
        let text = state.composer.text.clone();
        state.dispatch(Action::Submit("prompt"), &mut tx);
        assert_eq!(
            state.error.as_deref(),
            Some("session_busy"),
            "the fixture session is running"
        );
        state.dispatch(Action::Submit("steer"), &mut tx);
        assert_eq!(
            state.error.as_deref(),
            Some("invalid_params"),
            "the fixture draft has an attachment"
        );
        assert_eq!(
            state.composer.text, text,
            "a rejected submit keeps the draft"
        );
        state.dispatch(Action::Request { method: "_reirin/draft/update".into(),
            params: json!({"session_id": state.active, "base_revision": 0, "text": "stale", "attachments": [], "skills": []}) }, &mut tx);
        assert_eq!(state.error.as_deref(), Some("draft_conflict"));
    }

    #[test]
    fn permission_choice_resolves_and_clears_attention() {
        let mut state = demo("transcript");
        let mut tx = Tx::default();
        let id = "interaction-permission";
        state.dispatch(
            Action::Respond {
                interaction_id: id.into(),
                value: json!({"choice_id": "not-a-choice"}),
            },
            &mut tx,
        );
        assert_eq!(state.error.as_deref(), Some("invalid_params"));
        assert!(pending(&state, id).is_ok());
        state.dispatch(
            Action::Respond {
                interaction_id: id.into(),
                value: json!({"choice_id": "allow-once"}),
            },
            &mut tx,
        );
        assert_eq!(state.error, None);
        assert!(
            state.snapshot()["interactions"]
                .as_array()
                .unwrap()
                .is_empty()
        );
        assert_eq!(state.snapshot()["session"]["attention"], 0);
        assert!(!state.daemon.attention.contains_key(id));
        state.dispatch(
            Action::Respond {
                interaction_id: id.into(),
                value: json!({"choice_id": "allow-once"}),
            },
            &mut tx,
        );
        assert_eq!(
            state.error.as_deref(),
            Some("interaction_closed"),
            "the second answer loses"
        );
    }

    #[test]
    fn every_interaction_kind_validates_like_the_host() {
        let fixtures = fixtures("en").unwrap();
        let find = |kind: &str| fixtures.interaction(|i| i["kind"] == kind).unwrap();
        // Ids from the host catalog flows the fixtures encode (login account choice, provider
        // wizard step, form navigation).
        assert!(valid_response(
            find("question"),
            &json!({"answers": [{"id": "account-action", "selected": ["log-in"]}]})
        ));
        assert!(
            !valid_response(
                find("question"),
                &json!({"answers": [{"id": "account-action", "selected": ["log-in", "register"]}]}),
            ),
            "a single-choice question takes one option"
        );
        assert!(
            !valid_response(
                find("question"),
                &json!({"answers": [{"id": "account-action", "selected": [], "other": "sso"}]}),
            ),
            "allow_other is false"
        );
        assert!(valid_response(find("secret"), &json!({"secret": "value"})));
        assert!(!valid_response(find("secret"), &json!({"secret": 7})));
        assert!(
            valid_response(find("confirm"), &json!({"confirmed": true})),
            "no typed confirmation is required"
        );
        assert!(!valid_response(
            find("confirm"),
            &json!({"confirmed": "yes"})
        ));
        assert!(
            valid_response(find("form"), &json!({"values": {"action": "next"}})),
            "value is optional"
        );
        assert!(
            !valid_response(find("form"), &json!({"values": {"value": "x"}})),
            "action is required"
        );
        assert!(
            !valid_response(find("form"), &json!({"values": {"action": "skip"}})),
            "select takes a listed option"
        );
        assert!(valid_response(
            find("choice"),
            &json!({"selected": ["save"]})
        ));
        assert!(!valid_response(find("choice"), &json!({"selected": []})));
        assert!(!valid_response(
            find("choice"),
            &json!({"selected": ["save", "back"]})
        ));
        assert!(valid_response(
            find("elicitation"),
            &json!({"action": "decline"})
        ));
        assert!(!valid_response(
            find("elicitation"),
            &json!({"action": "maybe"})
        ));
    }

    #[test]
    fn pre_attach_draft_stays_local_and_is_pushed() {
        let mut state = State::default();
        state.composer.replace_text("local draft");
        load(&mut state, "transcript", "en", false).unwrap();
        assert_eq!(state.composer.text, "local draft");
        assert_eq!(state.snapshot()["draft"]["text"], "local draft");
        assert_eq!(
            revision(&state),
            5,
            "fixture revision 4, then the pushed local draft"
        );
    }

    #[test]
    fn history_walks_up_and_down() {
        let mut state = demo("transcript");
        let mut tx = Tx::default();
        let first = state.composer.text.clone();
        state.dispatch(Action::Submit("follow_up"), &mut tx);
        state.composer.replace_text("second");
        state.dispatch(Action::Submit("follow_up"), &mut tx);
        assert_eq!(state.composer.text, "");
        // History keys act only in the focused composer, as the views route them.
        state.composer.focused = true;
        for (pressed, expected) in [
            (Key::Up, "second"),
            (Key::Up, first.as_str()),
            (Key::Down, "second"),
            (Key::Down, ""),
        ] {
            assert!(crate::app::on_key(
                &mut state,
                &key(pressed.clone()),
                &mut tx
            ));
            assert_eq!(state.composer.text, expected, "after {pressed:?}");
        }
    }

    #[test]
    fn enter_during_ime_composition_does_not_submit() {
        let state = demo("transcript");
        let mut rt = rune::Runtime::new(
            state,
            crate::views::view,
            (1440.0, 940.0),
            rune::Env::new(false, 1.0),
        );
        rt.poll = Some(crate::app::poll);
        rt.on_key = Some(crate::app::on_key);
        rt.frame(0.0);
        let (x, y) = rt
            .find("composer-input")
            .expect("the composer field is keyed composer-input");
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        rt.frame(1.0 / 60.0);
        rt.ime(rune::Ime::Preedit("へんかん".into(), None));
        rt.frame(1.0 / 60.0);
        assert!(
            rt.state.composer.preedit.is_some(),
            "the composer is composing"
        );
        let before = (blocks(&rt.state).len(), revision(&rt.state));
        rt.key(key(Key::Enter));
        rt.frame(1.0 / 60.0);
        assert!(rt.state.history.is_empty());
        assert_eq!((blocks(&rt.state).len(), revision(&rt.state)), before);
    }

    #[test]
    fn long_transcript_mounts_a_bounded_window_of_rows() {
        let state = demo("transcript-long");
        let blocks = blocks(&state);
        assert!(blocks.len() >= LONG_TRANSCRIPT_BLOCKS, "{}", blocks.len());
        let ids: std::collections::HashSet<_> = blocks
            .iter()
            .map(|block| block["block_id"].as_str().unwrap().to_owned())
            .collect();
        assert_eq!(ids.len(), blocks.len(), "block ids are unique");
        let mut rt = rune::Runtime::new(
            state,
            crate::views::view,
            (1440.0, 940.0),
            rune::Env::new(false, 1.0),
        );
        rt.poll = Some(crate::app::poll);
        rt.on_key = Some(crate::app::on_key);
        for _ in 0..4 {
            rt.frame(1.0 / 60.0);
        }
        let mounted = |rt: &rune::Runtime<State>| {
            rt.elements()
                .iter()
                .filter(|element| {
                    element
                        .key
                        .as_deref()
                        .is_some_and(|key| key.starts_with("block/"))
                })
                .count()
        };
        let shown = mounted(&rt);
        assert!(shown > 0, "the transcript shows rows");
        assert!(
            shown < 200,
            "virtualization mounts a window, not {shown} of {} rows",
            blocks.len()
        );
        // The last fixture blocks are a run of routine work (folded under its first call) and a
        // future kind that stays in the full transcript; the status row after them is the end.
        assert!(
            rt.find("transcript/latest").is_some(),
            "the transcript sticks to the latest block"
        );
    }

    #[test]
    fn jump_to_latest_shows_only_away_from_the_bottom() {
        let mut rt = rune::Runtime::new(
            demo("transcript-long"),
            crate::views::view,
            (1440.0, 940.0),
            rune::Env::new(false, 1.0),
        );
        rt.poll = Some(crate::app::poll);
        rt.on_key = Some(crate::app::on_key);
        for _ in 0..4 {
            rt.frame(1.0 / 60.0);
        }
        assert!(rt.state.transcript_at_bottom);
        assert!(
            rt.find("transcript/jump-latest").is_none(),
            "hidden at the end"
        );
        let (x, y) = rt.find("transcript/scroll").unwrap();
        for _ in 0..5 {
            rt.wheel(x, y, 400.0);
            rt.frame(1.0 / 60.0);
        }
        rt.frame(1.0 / 60.0);
        assert!(!rt.state.transcript_at_bottom);
        let (x, y) = rt
            .find("transcript/jump-latest")
            .expect("shown once scrolled up");
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        for _ in 0..240 {
            rt.frame(1.0 / 60.0);
        }
        assert!(
            rt.state.transcript_at_bottom,
            "the button glides to the end"
        );
        assert!(rt.find("transcript/jump-latest").is_none());
    }

    #[test]
    fn palette_types_into_its_query_at_once() {
        let mut rt = rune::Runtime::new(
            demo("transcript"),
            crate::views::view,
            (1440.0, 940.0),
            rune::Env::new(false, 1.0),
        );
        rt.poll = Some(crate::app::poll);
        rt.on_key = Some(crate::app::on_key);
        rt.frame(0.0);
        rt.key(KeyEvent {
            key: Key::Command('k'),
            mods: Mods {
                cmd: true,
                ..Mods::default()
            },
        });
        rt.frame(1.0 / 60.0);
        assert!(rt.state.palette.is_some(), "Cmd/Ctrl+K opens the palette");
        rt.key(key(Key::Text("mod".into())));
        rt.frame(1.0 / 60.0);
        let palette = rt.state.palette.as_ref().expect("still open");
        assert_eq!(palette.query.text, "mod");
        assert_eq!(rt.state.composer.text, demo("transcript").composer.text);
        assert!(
            rt.find("palette-row-models").is_some(),
            "Models & providers matches"
        );
        rt.key(key(Key::Escape));
        rt.frame(1.0 / 60.0);
        assert!(rt.state.palette.is_none(), "Escape closes the palette");
        assert!(rt.find("palette").is_none());
        assert!(!rt.state.search.focused);
    }

    #[test]
    fn slash_in_the_empty_composer_opens_the_palette_and_can_send_it_as_a_message() {
        let mut state = demo("transcript");
        // An idle session with an empty draft, so a prompt is admitted.
        let id = state.active.clone().unwrap();
        let snapshot = state
            .sessions
            .get_mut(&id)
            .unwrap()
            .snapshot
            .as_mut()
            .unwrap();
        snapshot["session"]["running"] = json!(false);
        snapshot["draft"]["attachments"] = json!([]);
        state.composer.clear();
        state.composer.focused = true;
        let mut rt = rune::Runtime::new(
            state,
            crate::views::view,
            (1440.0, 940.0),
            rune::Env::new(false, 1.0),
        );
        rt.poll = Some(crate::app::poll);
        rt.on_key = Some(crate::app::on_key);
        rt.frame(0.0);
        rt.key(key(Key::Text("/".into())));
        rt.frame(1.0 / 60.0);
        rt.key(key(Key::Text("rev".into())));
        rt.frame(1.0 / 60.0);
        assert_eq!(
            rt.state.composer.text, "",
            "the slash never reaches the composer"
        );
        assert_eq!(rt.state.palette.as_ref().unwrap().query.text, "rev");
        let (x, y) = rt.find("palette-row-send").expect("the literal-send row");
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        rt.frame(1.0 / 60.0);
        assert!(rt.state.palette.is_none());
        assert_eq!(rt.state.error, None);
        let user = blocks(&rt.state).last().cloned().unwrap();
        assert_eq!(
            (user["kind"].as_str(), user["text"].as_str()),
            (Some("user"), Some("/rev")),
            "sent as a prompt, not run as a command"
        );
    }

    fn interaction_runtime(state: State) -> rune::Runtime<State> {
        let mut rt = rune::Runtime::new(
            state,
            crate::views::view,
            (1440.0, 1400.0),
            rune::Env::new(false, 1.0),
        );
        rt.poll = Some(crate::app::poll);
        rt.on_key = Some(crate::app::on_key);
        for _ in 0..3 {
            rt.frame(1.0 / 60.0);
        }
        rt
    }

    fn label(rt: &rune::Runtime<State>, key: &str) -> Option<String> {
        rt.elements()
            .into_iter()
            .find(|element| element.key.as_deref() == Some(key))
            .and_then(|element| element.label)
    }

    #[test]
    fn typed_file_approval_fetches_its_full_review_and_names_the_exact_grant() {
        let state = demo("interaction-permission");
        let id = "interaction-permission";
        // Demo replies are synchronous, so the root request's review is already ready.
        let Some(crate::app::FileReviewState::Ready(review)) = state.file_reviews.get(id) else {
            panic!(
                "the root file approval fetched its review: {:?}",
                state.file_reviews.get(id)
            )
        };
        assert_eq!((review.additions, review.deletions), (1, 1));
        assert_eq!(review.lines.len(), 2);
        let rt = interaction_runtime(state);
        assert!(rt.find(&format!("file-review-{id}")).is_some());
        assert!(rt.find(&format!("file-preview-{id}")).is_none());
        assert!(rt.find(&format!("file-review-blocked-{id}")).is_none());
        assert!(rt.find(&format!("permission-root-{id}")).is_some());
        assert_eq!(
            label(&rt, "pending-choice-allow-session").as_deref(),
            Some("Always allow")
        );
        assert_eq!(
            label(&rt, &format!("permission-scope-{id}")).as_deref(),
            Some("Always allow stops asking for changes to files in this workspace.")
        );
    }

    #[test]
    fn file_approval_blocks_affirmative_choices_until_the_review_materializes() {
        let mut state = demo("interaction-permission");
        let id = "interaction-permission";
        state
            .file_reviews
            .insert(id.into(), crate::app::FileReviewState::Loading);
        let mut rt = interaction_runtime(state);
        assert!(rt.find(&format!("file-review-loading-{id}")).is_some());
        assert!(rt.find(&format!("file-preview-{id}")).is_some());
        assert!(rt.find(&format!("file-review-blocked-{id}")).is_some());
        for key in ["pending-choice-allow-once", "pending-choice-allow-session"] {
            let (x, y) = rt.find(key).unwrap_or_else(|| panic!("missing {key}"));
            rt.pointer_down(x, y);
            rt.pointer_up(x, y);
            rt.frame(1.0 / 60.0);
            assert!(
                pending(&rt.state, id).is_ok(),
                "{key} must not answer before review"
            );
        }
        rt.update(|s, _| {
            s.file_reviews.insert(
                id.into(),
                crate::app::FileReviewState::Failed("offline".into()),
            );
        });
        rt.frame(1.0 / 60.0);
        assert!(rt.find(&format!("file-review-failed-{id}")).is_some());
        let (x, y) = rt.find(&format!("file-review-retry-{id}")).unwrap();
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        rt.frame(1.0 / 60.0);
        assert!(matches!(
            rt.state.file_reviews.get(id),
            Some(crate::app::FileReviewState::Ready(_))
        ));
        let (x, y) = rt.find("pending-choice-allow-once").unwrap();
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        rt.frame(1.0 / 60.0);
        assert!(
            pending(&rt.state, id).is_err(),
            "allow once answers after review"
        );
        assert_eq!(rt.state.error, None);
    }

    #[test]
    fn blob_file_review_materializes_from_its_recorded_chunks() {
        let fixtures = fixtures("en").unwrap();
        let review = file_review(
            fixtures,
            &json!({"session_id":"session-protocol-demo","interaction_id":"interaction-permission-large"}),
        )
        .unwrap();
        assert_eq!(
            review["__client_interaction_id"],
            "interaction-permission-large"
        );
        assert!(review.get("review_blob").is_none());
        assert!(
            review["lines"]
                .as_array()
                .is_some_and(|lines| !lines.is_empty())
        );
    }

    #[test]
    fn preview_only_child_and_absent_presentations_never_fetch_a_review() {
        let mut child = json!({"kind":"permission","origin":{"kind":"child","label":"worker"},
            "presentation":{"version":1,"label":"edit_file a","amendment_allowed":true,
                "confirmation_only":false,"file":{"kind":"edit","intent":"mutation","row_count":null,
                "scope":{"kind":"workspace_files"},"preview":{"path":"a","path_basename_start":0,
                "path_source_truncated":false,"lines":[],"additions":0,"deletions":0,"truncated":false}}}});
        assert!(!crate::interactions::needs_file_review(&child));
        child["presentation"]["file"]["row_count"] = json!(3);
        assert!(crate::interactions::needs_file_review(&child));
        child["origin"]["kind"] = json!("root");
        child["presentation"]["file"]["row_count"] = Value::Null;
        assert!(crate::interactions::needs_file_review(&child));
        child["presentation"]["version"] = json!(2);
        assert!(!crate::interactions::needs_file_review(&child));
        child.as_object_mut().unwrap().remove("presentation");
        assert!(!crate::interactions::needs_file_review(&child));
    }

    #[test]
    fn desktop_usage_aliases_keep_snapshot_outcomes_in_every_locale() {
        for locale in LOCALES {
            let fixtures = fixtures(locale).unwrap();
            let usage = fixtures.command("/usage").unwrap().result.as_ref().unwrap();
            let cost = fixtures.command("/cost").unwrap().result.as_ref().unwrap();
            assert_eq!(usage["kind"], "snapshot");
            assert_eq!(usage["snapshot_type"], "usage");
            assert_eq!(usage, cost);
            for view in ["command-usage", "command-cost"] {
                let mut state = State::default();
                load(&mut state, view, locale, false).unwrap();
                assert_eq!(state.surface, "output");
                assert_eq!(state.view_data["snapshot_type"], "usage");
            }
        }
    }

    #[test]
    fn demo_list_names_are_unique() {
        let views = views().unwrap();
        let unique: std::collections::HashSet<_> = views.iter().collect();
        assert_eq!(unique.len(), views.len(), "{views:?}");
    }

    fn laid_out(view: &str, locale: &str, size: (f32, f32)) -> rune::Runtime<State> {
        let mut state = State::default();
        load(&mut state, view, locale, false).unwrap_or_else(|error| panic!("{view}: {error}"));
        state.prepare_fields();
        let mut rt =
            rune::Runtime::new(state, crate::views::view, size, rune::Env::new(false, 1.0));
        rt.poll = Some(crate::app::poll);
        rt.on_key = Some(crate::app::on_key);
        for _ in 0..3 {
            rt.frame(1.0 / 60.0);
        }
        rt
    }

    fn element(rt: &rune::Runtime<State>, key: &str) -> rune::ElementInfo {
        rt.elements()
            .into_iter()
            .find(|element| element.key.as_deref() == Some(key))
            .unwrap_or_else(|| panic!("missing {key}"))
    }

    fn has(rt: &rune::Runtime<State>, key: &str) -> bool {
        rt.elements()
            .into_iter()
            .any(|element| element.key.as_deref() == Some(key))
    }

    /// Runs frames past every exit transition, so a closed dialog has left the tree.
    fn settle(rt: &mut rune::Runtime<State>) {
        for _ in 0..60 {
            rt.frame(1.0 / 60.0);
        }
    }

    #[test]
    fn app_interactions_never_enter_the_conversation() {
        let fixtures = fixtures("en").unwrap();
        for locale in LOCALES {
            let rt = laid_out("transcript-app-scope", locale, (1440.0, 940.0));
            let session = rt.state.snapshot();
            assert_eq!(
                session["session"]["attention"], 1,
                "{locale}: only the turn's request"
            );
            // The turn's own permission stays in the queue above the composer.
            assert!(has(&rt, "interaction-interaction-permission"), "{locale}");
            for it in &fixtures.app_interactions {
                let id = it["interaction_id"].as_str().unwrap();
                assert!(
                    !has(&rt, &format!("interaction-{id}")),
                    "{locale}: {id} card"
                );
                assert!(
                    !has(&rt, &format!("interaction-waiting-{id}")),
                    "{locale}: {id} row"
                );
            }
            let transcript: Vec<_> = rt
                .elements()
                .into_iter()
                .filter(|element| element.path.contains("/block/"))
                .filter_map(|element| element.text)
                .collect();
            for it in &fixtures.app_interactions {
                let title = it["title"].as_str().unwrap();
                assert!(
                    !transcript.iter().any(|text| text == title),
                    "{locale}: {title}"
                );
            }
            // The oldest app request opens as a window dialog instead.
            let first = fixtures.app_interactions[0]["interaction_id"]
                .as_str()
                .unwrap();
            assert!(has(&rt, &format!("app-dialog-{first}")), "{locale}");
        }
    }

    #[test]
    fn an_app_dialog_opens_over_its_owner_page_and_answering_closes_it() {
        let mut rt = laid_out("app-mcp_trust", "en", (1440.0, 940.0));
        assert_eq!(
            rt.state.surface, "mcp",
            "MCP prompts open over the MCP page"
        );
        assert!(has(&rt, "app-dialog-interaction-mcp_trust"));
        assert!(!has(&rt, "interaction-interaction-mcp_trust"));
        let texts = texts_on_card(&rt, "app-dialog-interaction-mcp_trust");
        assert!(
            texts.iter().any(|text| text == "docs"),
            "the dialog names the server it trusts: {texts:?}"
        );
        // Three options are three buttons, answered by one press without a Submit.
        assert!(!has(&rt, "submit-interaction-mcp_trust"));
        let (x, y) = rt
            .find("option-interaction-mcp_trust-approve")
            .expect("Approve");
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        settle(&mut rt);
        assert!(!has(&rt, "app-dialog-interaction-mcp_trust"));
        assert!(
            !rt.state.snapshot()["interactions"]
                .as_array()
                .unwrap()
                .iter()
                .any(|it| it["interaction_id"] == "interaction-mcp_trust")
        );
        let restore = laid_out("app-restore_confirm", "en", (1440.0, 940.0));
        assert!(has(&restore, "app-dialog-interaction-restore_confirm"));
        assert_eq!(
            restore.state.surface, "transcript",
            "no page owns a restore"
        );
    }

    #[test]
    fn refused_sign_in_marks_the_password_and_drops_it() {
        for locale in LOCALES {
            let rt = laid_out("sign-in-error", locale, (1440.0, 940.0));
            assert!(has(&rt, "sign-in-sheet"), "{locale}");
            let error = element(&rt, "sign-in-error-password");
            assert_eq!(
                error.text.as_deref(),
                Some(crate::i18n::tr(locale, "account.invalid_credentials"))
            );
            assert_eq!(rt.state.fields["account:password"].text, "", "{locale}");
            assert_eq!(rt.state.fields["account:name"].text, "demo", "{locale}");
            assert!(rt.state.error.is_none(), "{locale}: no window banner");
        }
    }

    #[test]
    fn sign_in_needs_no_session_and_closes_on_success() {
        let mut state = State::default();
        load(&mut state, "sign-in", "en", false).unwrap();
        // The fixture's accepted credentials, typed into the sheet.
        for (key, value) in [
            ("account:name", "demo"),
            ("account:password", "fixture-only"),
            ("account:device", "Workstation"),
        ] {
            state.fields.get_mut(key).unwrap().replace_text(value);
        }
        state.active = None;
        let mut rt = rune::Runtime::new(
            state,
            crate::views::view,
            (1440.0, 940.0),
            rune::Env::new(false, 1.0),
        );
        rt.frame(1.0 / 60.0);
        let (x, y) = rt.find("sign-in-submit").expect("Sign in");
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        settle(&mut rt);
        assert!(!has(&rt, "sign-in-sheet"));
        assert_eq!(rt.state.daemon.auth["account"], "demo");
        assert!(!rt.state.fields.contains_key("account:password"));
    }

    #[test]
    fn the_update_row_answers_from_its_menu_without_a_dialog() {
        let mut rt = laid_out("update-menu", "en", (1440.0, 940.0));
        assert!(has(&rt, "sidebar-update"));
        assert_eq!(rt.state.daemon.update["state"], "available");
        let later = crate::i18n::tr("en", "update.later");
        let (x, y) = rt
            .elements()
            .into_iter()
            .find(|element| element.text.as_deref() == Some(later))
            .map(|element| {
                let [x, y, w, h] = element.rect;
                (x + w / 2.0, y + h / 2.0)
            })
            .expect("Later");
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        rt.frame(1.0 / 60.0);
        // The fixture daemon answers `later` with the idle status: the row leaves.
        assert_eq!(rt.state.daemon.update["state"], "idle");
        assert!(!has(&rt, "sidebar-update"));
    }

    /// Every text drawn on the card keyed `key` lies within it; returns those texts.
    fn texts_on_card(rt: &rune::Runtime<State>, key: &str) -> Vec<String> {
        let card = element(rt, key);
        let [left, top, width, height] = card.rect;
        let prefix = format!("{}/", card.path);
        let texts: Vec<_> = rt
            .elements()
            .into_iter()
            .filter(|element| element.path.starts_with(&prefix))
            .filter_map(|element| Some((element.text?, element.rect)))
            .collect();
        for (text, [x, y, w, h]) in &texts {
            assert!(
                *x >= left && *y >= top && x + w <= left + width && y + h <= top + height,
                "{text:?} at {:?} leaves its card {:?}",
                [x, y, w, h],
                card.rect
            );
        }
        texts.into_iter().map(|(text, _)| text).collect()
    }

    #[test]
    fn tree_entry_header_keeps_its_marker_and_label_on_the_card() {
        for locale in LOCALES {
            let rt = laid_out("tree", locale, (1440.0, 940.0));
            // Entry 1 carries the label; entry 2, the snapshot's `selected`, is where the
            // conversation is now.
            let first = texts_on_card(&rt, "tree-entry-1");
            assert!(
                first.iter().any(|text| text == "Protocol review"),
                "{locale}: label in {first:?}"
            );
            let current = crate::i18n::tr(locale, "tree.current");
            let second = texts_on_card(&rt, "tree-entry-2");
            assert!(
                second.iter().any(|text| text == current),
                "{locale}: {current:?} in {second:?}"
            );
            assert!(
                !first.iter().any(|text| text == current),
                "{locale}: one current entry"
            );
        }
    }

    #[test]
    fn each_interaction_view_shows_its_interaction_above_the_composer() {
        let fixtures = fixtures("en").unwrap();
        for view in views().unwrap() {
            let Some(kind) = view.strip_prefix("interaction-") else {
                continue;
            };
            let id = fixtures
                .interaction(|interaction| interaction["kind"] == kind)
                .unwrap()["interaction_id"]
                .as_str()
                .unwrap();
            let rt = laid_out(&view, "en", (1440.0, 940.0));
            let dock = element(&rt, "interactions");
            let card = element(&rt, &format!("interaction-{id}"));
            let composer = element(&rt, "composer-dock");
            assert!(dock.rect[3] <= 460.0, "{view}: dock {:?}", dock.rect);
            assert!(
                dock.rect[1] + dock.rect[3] <= composer.rect[1],
                "{view}: dock {:?} runs under the composer {:?}",
                dock.rect,
                composer.rect
            );
            assert!(
                card.visible[3] >= card.rect[3].min(dock.rect[3]) - 0.5,
                "{view}: {id} shows {:?} of {:?} in the dock {:?}",
                card.visible,
                card.rect,
                dock.rect
            );
        }
    }

    #[test]
    fn cjk_descriptions_and_output_wrap_inside_their_column() {
        let line = 20.0;
        let rt = laid_out("settings-agent", "ja", (1440.0, 940.0));
        let row = element(&rt, "settings-row-computer_use");
        let description = rt
            .elements()
            .into_iter()
            .find(|element| element.path == format!("{}/copy/description", row.path))
            .unwrap();
        assert!(
            description.rect[3] > line,
            "the description wraps: {:?}",
            description.rect
        );
        let rt = laid_out("command-trace", "ja", (1100.0, 940.0));
        let output = element(&rt, "command-output-text");
        assert!(output.rect[3] > line, "the output wraps: {:?}", output.rect);
    }

    #[test]
    fn every_effort_level_fits_its_popover_in_every_locale() {
        let levels = ["none", "minimal", "low", "medium", "high", "xhigh", "max"];
        for locale in LOCALES {
            for (view, popover) in [
                ("popover-effort-full", "effort-popover"),
                ("settings-models-full", "settings-effort-popover"),
            ] {
                let rt = laid_out(view, locale, (1440.0, 940.0));
                let [left, top, width, height] = element(&rt, popover).rect;
                for level in std::iter::once("default").chain(levels) {
                    let option = element(&rt, &format!("effort-{level}"));
                    let [x, y, w, h] = option.rect;
                    assert!(
                        x >= left && y >= top && x + w <= left + width && y + h <= top + height,
                        "{view} {locale}: {level} at {:?} leaves {popover} {:?}",
                        option.rect,
                        [left, top, width, height]
                    );
                }
                texts_on_card(&rt, popover);
            }
        }
    }

    #[test]
    fn arrows_and_return_choose_an_effort_and_close_the_popover() {
        let mut rt = laid_out("popover-effort-full", "en", (1440.0, 940.0));
        for pressed in [Key::Down, Key::Enter] {
            rt.key(key(pressed));
            rt.frame(1.0 / 60.0);
        }
        assert!(rt.find("effort-popover").is_none());
    }

    #[test]
    fn the_effort_chip_keeps_its_whole_label_in_a_narrow_composer() {
        for locale in LOCALES {
            let wide = element(
                &laid_out("transcript", locale, (1440.0, 940.0)),
                "composer-effort",
            );
            let rt = laid_out("transcript", locale, (480.0, 940.0));
            let narrow = element(&rt, "composer-effort");
            assert_eq!(wide.rect[2], narrow.rect[2], "{locale}: the chip narrowed");
            let composer = element(&rt, "composer");
            assert!(
                narrow.rect[0] + narrow.rect[2] <= composer.rect[0] + composer.rect[2],
                "{locale}: the chip {:?} leaves the composer {:?}",
                narrow.rect,
                composer.rect
            );
        }
    }

    /// The first viewport keyed `key` and how far its content sits from the top, in points.
    fn scroll_offset(rt: &rune::Runtime<State>, key: &str) -> Option<f32> {
        let elements = rt.elements();
        let viewport = elements
            .iter()
            .position(|element| element.key.as_deref() == Some(key) && !element.exiting)?;
        let content = elements
            .iter()
            .find(|element| element.parent == Some(viewport))?;
        Some(elements[viewport].rect[1] - content.rect[1])
    }

    /// The pointer over the middle of `key`, as a hand rests it there before scrolling.
    fn aim(rt: &mut rune::Runtime<State>, key: &str) -> (f32, f32) {
        let ([x, y, w, h], _) = rt
            .presented(key)
            .unwrap_or_else(|| panic!("no viewport {key}"));
        let at = (x + w / 2.0, y + h / 2.0);
        rt.pointer_move(at.0, at.1);
        rt.frame(1.0 / 60.0);
        at
    }

    /// A two-finger trackpad swipe of `dy` points at `at` (positive moves the content down),
    /// with the phases macOS reports.
    fn swipe(rt: &mut rune::Runtime<State>, (x, y): (f32, f32), dy: f32) {
        let event = |dy: f32| rune::WheelEvent::new(0.0, dy).at(x, y).precise(true);
        rt.wheel_event(event(0.0).phase(rune::GesturePhase::Began));
        for _ in 0..10 {
            rt.wheel_event(event(dy / 10.0));
            rt.frame(1.0 / 120.0);
        }
        rt.wheel_event(event(0.0).phase(rune::GesturePhase::Ended));
        for _ in 0..10 {
            rt.frame(1.0 / 60.0);
        }
    }

    #[test]
    fn the_wheel_scrolls_every_page_that_overflows() {
        // Each view, a window height its fixture content overflows the viewport in, the tab
        // the docked inspector shows (`None`: as the view opens), and the swipe that moves it:
        // up from the transcript's end, down from every other page's top. The transcript runs
        // in the reporting user's 1470x864 window, under a permission card.
        type Case = (&'static str, &'static str, f32, Option<&'static str>, f32);
        let cases: &[Case] = &[
            ("transcript-long", "transcript/scroll", 864.0, None, 300.0),
            ("transcript-long", "transcript/scroll", 600.0, None, 300.0),
            (
                "inspector-activity",
                "inspector-scroll",
                420.0,
                Some("progress"),
                -300.0,
            ),
            ("status", "inspector-scroll", 420.0, None, -300.0),
            ("usage", "usage-scroll", 600.0, None, -300.0),
            ("progress", "progress-scroll", 420.0, None, -300.0),
            ("detail", "detail-scroll", 600.0, None, -300.0),
            ("settings", "settings-scroll", 600.0, None, -300.0),
            ("crew", "crew:content", 600.0, None, -300.0),
            ("remote", "remote-scroll", 420.0, None, -300.0),
            ("mcp", "mcp-scroll", 420.0, None, -300.0),
            (
                "sidebar-conversations",
                "sidebar-scroll",
                600.0,
                None,
                -300.0,
            ),
        ];
        let mut stuck = Vec::new();
        for &(view, key, height, tab, dy) in cases {
            let mut rt = laid_out(view, "en", (1470.0, height));
            if let Some(tab) = tab {
                rt.update(|s, tx| {
                    s.dispatch(
                        Action::SetField {
                            key: "ui:inspector_tab".into(),
                            text: tab.into(),
                        },
                        tx,
                    )
                });
                settle(&mut rt);
            }
            let at = aim(&mut rt, key);
            let before = scroll_offset(&rt, key).unwrap_or_else(|| panic!("{view}: no {key}"));
            swipe(&mut rt, at, dy);
            let after = scroll_offset(&rt, key).unwrap();
            if (after - before).abs() < 1.0 {
                stuck.push(format!("{view} {key} at {height}: {before}"));
            }
        }
        assert!(stuck.is_empty(), "the wheel moved nothing in {stuck:?}");
    }

    /// The conversation keeps a readable viewport above the dock: a long pending interaction
    /// scrolls inside its own queue instead of squeezing the transcript shut.
    #[test]
    fn the_dock_leaves_the_conversation_room_to_scroll() {
        let mut rt = laid_out("transcript-long", "en", (1470.0, 864.0));
        assert!(
            has(&rt, "interaction-interaction-permission"),
            "under a permission card"
        );
        let ([_, _, _, height], _) = rt.presented("transcript/scroll").unwrap();
        assert!(
            height >= 200.0,
            "the transcript is squeezed to {height} points"
        );
        let at = aim(&mut rt, "transcript/scroll");
        let before = scroll_offset(&rt, "transcript/scroll").unwrap();
        swipe(&mut rt, at, 300.0);
        assert!(scroll_offset(&rt, "transcript/scroll").unwrap() < before - 1.0);
    }
}
