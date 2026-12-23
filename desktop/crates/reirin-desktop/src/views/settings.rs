use rune::{
    El, Key, PhysicalInput, PhysicalKeyCode, ScrollSpec, Shortcut, TextEdit, Tx, col, el, row, text,
};
use rune_kit::{Kit, Menu, MenuItem, Placement, Select, SelectAppearance, Switch, TextInput};
use serde_json::{Value, json};

use super::motion;
use super::paper::{self, Button, IconButton, Segmented, Size, Variant};
use crate::app::{Action, MODEL_SETTING_ERROR, REIRIN_PATH_SETTING_ERROR, State};
use crate::i18n::trf;
use crate::theme::layout::{GUTTER, ROW_HEIGHT};

const CATEGORY: &str = "settings:category";
const OPEN: &str = "settings:open";
const WORKSPACE: &str = "settings:workspace";
const RECORDING: &str = "settings:shortcut_recording";

const SHEET_WIDTH: f32 = 880.0;
const CONTROL_WIDTH: f32 = 240.0;
/// The category column: wide enough for "Models & providers" at the UI size.
const NAV_WIDTH: f32 = 172.0;
/// A setting's label and description column never gets narrower than this.
const COPY_MIN_WIDTH: f32 = 200.0;

fn field<'a>(s: &'a State, key: &str) -> &'a str {
    s.fields.get(key).map_or("", |edit| edit.text.as_str())
}

fn with_error(s: &State, k: &Kit, element: El, key: &str) -> El {
    let message = field(s, key);
    if message.is_empty() {
        element
    } else {
        element.child(
            text(message)
                .key(key)
                .role("alert")
                .font(k.ty.small)
                .color(k.c.danger.fg)
                .w_full()
                .wrap_anywhere(),
        )
    }
}

fn set_field(s: &mut State, tx: &mut Tx, key: &str, value: &str) {
    s.dispatch(
        Action::SetField {
            key: key.into(),
            text: value.into(),
        },
        tx,
    );
}

fn scope(s: &State) -> &str {
    s.view_data["scope"].as_str().unwrap_or("profile")
}

fn workspace(s: &State) -> &str {
    let chosen = field(s, WORKSPACE);
    if !chosen.is_empty() {
        chosen
    } else {
        s.view_data["workspace_root"]
            .as_str()
            .filter(|p| !p.is_empty())
            .or_else(|| s.snapshot()["session"]["workspace_root"].as_str())
            .unwrap_or("")
    }
}

/// Whether the settings sheet shows the current error inline, so the shell banner skips it:
/// only a rejected settings write. The model row's own error lives in its field, not `error`.
pub(crate) fn claims_error(s: &State) -> bool {
    s.error.is_some() && s.error_method.as_deref() == Some("_reirin/settings/set")
}

/// The provider form open in Settings → Models & providers.
const PROVIDER_FORM: &str = "settings:provider_form";

pub(crate) fn open_provider_form(s: &mut State) {
    s.fields.insert(PROVIDER_FORM.into(), TextEdit::new("1"));
    s.fields.insert(CATEGORY.into(), TextEdit::new("models"));
}

pub(crate) fn close_provider_form(s: &mut State) {
    s.fields.remove(PROVIDER_FORM);
}

/// Demo: Settings on the profile scope, showing `category`.
pub(crate) fn settings_demo(s: &mut State, category: &str) {
    s.view_data["scope"] = json!("profile");
    s.fields.insert(CATEGORY.into(), TextEdit::new(category));
}

/// Models & providers: the current default model, effort and Fast, then each configured
/// provider with its connection state and repair actions, or the provider form.
fn models_section(s: &State, k: &Kit, layers: &mut Vec<El>) -> Vec<El> {
    let p = crate::theme::paper(k.dark);
    let mut out = vec![heading(
        k,
        "settings-heading-models",
        s.tr("settings.models"),
    )];
    if !field(s, PROVIDER_FORM).is_empty() {
        out.push(super::pickers::provider_form(s, k).max_w(520.0));
        return out;
    }
    let config = &s.snapshot()["config"];
    let model = config["model"].as_str().unwrap_or("");
    let name = if model.is_empty() {
        s.tr("settings.no_model").to_owned()
    } else {
        super::pickers::model_name(model)
    };
    // The value opens the composer's model popover, anchored here.
    let open = super::pickers::popover_open(s, "settings-model");
    out.push(frame(
        k,
        "default-model",
        s.tr("settings.default_model"),
        s.tr("models.scope"),
        Button::new(name)
            .variant(Variant::Ghost)
            .chevron()
            .expanded(open)
            .help(model.to_owned())
            .on_press(|s: &mut State| super::pickers::toggle_popover(s, "settings-model"))
            .build(k)
            .key("settings-model-button"),
    ));
    if open {
        layers.push(super::pickers::popover(
            k,
            "settings-model-popover",
            s.tr("models.title"),
            "settings-model-button",
            rune::Side::Bottom,
            super::pickers::model_menu(s, k),
        ));
    }
    out.push(divider(k));
    // The effort reads like the model above: its value opens the composer's effort list.
    let effort = super::pickers::current_effort(s);
    let label = super::pickers::effort_label(s, effort).to_owned();
    let available = !super::pickers::declared_efforts(s).is_empty();
    let open = super::pickers::popover_open(s, "settings-effort");
    out.push(frame(
        k,
        "effort",
        s.tr("models.effort"),
        s.tr(if available {
            "models.effort_hint"
        } else {
            "models.effort_unavailable"
        }),
        Button::new(label)
            .variant(Variant::Ghost)
            .chevron()
            .disabled(!available)
            .expanded(open)
            .on_press(|s: &mut State| super::pickers::toggle_popover(s, "settings-effort"))
            .build(k)
            .key("settings-effort-button"),
    ));
    if open && available {
        layers.push(super::pickers::popover(
            k,
            "settings-effort-popover",
            s.tr("models.effort"),
            "settings-effort-button",
            rune::Side::Bottom,
            super::pickers::effort_options(s, k),
        ));
    }
    out.push(divider(k));
    out.push(super::pickers::fast_control(s, k).py(10.0));
    out.push(paper::section_label(k, s.tr("settings.providers")).pt(12.0));
    let providers = super::pickers::providers(s);
    if providers.is_empty() {
        out.push(
            col()
                .key("providers-empty")
                .role("status")
                .w_full()
                .gap(8.0)
                .py(12.0)
                .child(
                    text(s.tr(if s.providers.is_null() {
                        "common.loading"
                    } else {
                        "settings.providers_empty"
                    }))
                    .font(k.ty.ui)
                    .color(p.secondary)
                    .w_full()
                    .wrap(),
                ),
        );
    }
    let active = config["provider"].as_str().unwrap_or("");
    for (index, provider) in providers.iter().enumerate() {
        let id = provider["id"].as_str().unwrap_or("");
        let missing = provider["credential"] == "missing";
        let status = if missing {
            ("settings.provider_missing", p.warning)
        } else if id == active {
            ("settings.provider_active", p.success)
        } else {
            ("settings.provider_ready", p.muted)
        };
        let protocol = provider["protocol"].as_str().unwrap_or("");
        let detail = format!(
            "{} · {}",
            s.tr(protocol_label(protocol)),
            provider["base_url"].as_str().unwrap_or("")
        );
        let default_model = provider["default_model"]
            .as_str()
            .map(|id| format!("{}: {id}", s.tr("settings.default_model")));
        // One visible action: Re-enter key when the key is missing, Use when it is ready.
        // Retry, and Use while the key is missing, live in the row's "…" menu.
        let keyed = provider["auth"] != "none";
        let rekey = {
            let owned = id.to_owned();
            move |s: &mut State| {
                super::pickers::reset_provider_form(s, &owned);
                open_provider_form(s);
            }
        };
        let use_provider = {
            let owned = id.to_owned();
            move |s: &mut State, tx: &mut Tx| {
                // The daemon's provider admission: the same notice or key request `/provider` gets.
                let params = json!({"session_id": s.active, "id": owned});
                s.dispatch(
                    Action::Request {
                        method: "_reirin/providers/use".into(),
                        params,
                    },
                    tx,
                );
            }
        };
        let can_use = id != active && s.active.is_some();
        let mut actions = row().gap(2.0).center_y();
        if missing && keyed {
            actions = actions.child(
                Button::new(s.tr("providers.rekey"))
                    .variant(Variant::Quiet)
                    .on_press(rekey.clone())
                    .build(k)
                    .key(format!("provider-rekey-{id}")),
            );
        } else if can_use {
            actions = actions.child(
                Button::new(s.tr("settings.provider_use"))
                    .variant(Variant::Quiet)
                    .on_press_tx(use_provider.clone())
                    .build(k)
                    .key(format!("provider-use-{id}")),
            );
        }
        let menu_key = format!("provider-menu:{id}");
        let mut menu_items = Vec::new();
        if missing && keyed {
            // Readiness is resolved again on every list, so a key stored outside the desktop
            // is picked up without re-entering it.
            menu_items.push(MenuItem::new(s.tr("common.retry")).on_select_tx(
                |s: &mut State, tx| {
                    let params = s.session_params();
                    s.dispatch(
                        Action::Request {
                            method: "_reirin/providers/list".into(),
                            params,
                        },
                        tx,
                    );
                },
            ));
            if can_use {
                menu_items
                    .push(MenuItem::new(s.tr("settings.provider_use")).on_select_tx(use_provider));
            }
        } else if keyed {
            menu_items.push(MenuItem::new(s.tr("providers.rekey")).on_select(rekey));
        }
        if !menu_items.is_empty() {
            let open_key = menu_key.clone();
            let close_key = menu_key.clone();
            let mut menu = Menu::new(format!("provider-more-{id}"))
                .open(s.expanded.contains(&menu_key))
                .placement(Placement::BottomEnd)
                .on_close(move |s: &mut State| {
                    s.expanded.remove(&close_key);
                })
                .trigger(
                    IconButton::new(&super::shell::MORE)
                        .variant(Variant::Quiet)
                        .size(Size::Small)
                        .label(s.tr("common.more"))
                        .on_press(move |s: &mut State| {
                            if !s.expanded.remove(&open_key) {
                                s.expanded.insert(open_key.clone());
                            }
                        })
                        .build(k)
                        .key(format!("provider-more-{id}-trigger")),
                );
            for item in menu_items {
                menu = menu.item(item);
            }
            actions = actions.child(super::motion::menu(k, menu, layers));
        }
        if index != 0 {
            out.push(divider(k));
        }
        out.push(
            row()
                .key(format!("provider-row-{id}"))
                .role("group")
                .label(id)
                .w_full()
                .min_h(ROW_HEIGHT + 14.0)
                .py(6.0)
                .flex_wrap()
                .gaps(6.0, 12.0)
                .center_y()
                .child(
                    col()
                        .grow(1.0)
                        .shrink()
                        .min_w(160.0)
                        .gap(2.0)
                        .child(
                            row()
                                .gap(8.0)
                                .center_y()
                                .child(text(id).font(k.ty.ui_medium).color(p.text))
                                .child(
                                    text(s.tr(status.0)).font(k.ty.small_medium).color(status.1),
                                ),
                        )
                        .child(text(detail).font(k.ty.small).color(p.muted).truncate())
                        .children(
                            default_model.map(|label| {
                                text(label).font(k.ty.small).color(p.muted).truncate()
                            }),
                        ),
                )
                .child(actions),
        );
    }
    out.push(
        Button::new(s.tr("models.provider_add"))
            .variant(Variant::Quiet)
            .icon(&super::shell::PLUS)
            .on_press(|s: &mut State| {
                super::pickers::reset_provider_form(s, "");
                open_provider_form(s);
            })
            .build(k)
            .key("settings-provider-add")
            .self_start()
            // The ghost button's icon lines up with the provider names above it.
            .ml(-8.0)
            .mt(4.0),
    );
    out
}

fn protocol_label(protocol: &str) -> &'static str {
    match protocol {
        "openai-responses" => "providers.protocol_responses",
        "anthropic-messages" => "providers.protocol_anthropic",
        _ => "providers.protocol_chat",
    }
}

/// Permissions: the mode radios and the session's saved rules with revoke.
fn permissions_section(s: &State, k: &Kit) -> Vec<El> {
    let p = crate::theme::paper(k.dark);
    let mut out = vec![
        heading(
            k,
            "settings-heading-permissions",
            s.tr("surface.permissions"),
        ),
        super::pickers::permission_modes(s, k).max_w(520.0),
        paper::section_label(k, s.tr("permissions.rules")).pt(12.0),
    ];
    if s.active.is_none() {
        out.push(
            text(s.tr("settings.no_workspace"))
                .font(k.ty.small)
                .color(p.muted),
        );
    } else {
        out.push(super::pickers::saved_rules(
            s,
            k,
            &s.permissions["saved_rules"],
        ));
    }
    out
}

pub(crate) fn refresh(s: &mut State, tx: &mut Tx) {
    let target_scope = scope(s).to_owned();
    let root = workspace(s).to_owned();
    get_settings(s, tx, &target_scope, &root);
}

fn get_settings(s: &mut State, tx: &mut Tx, target_scope: &str, root: &str) {
    set_field(s, tx, OPEN, "");
    s.dispatch(
        Action::Request {
            method: "_reirin/settings/get".into(),
            params: json!({"scope":target_scope,"workspace_root":root}),
        },
        tx,
    );
}

fn set_setting(s: &mut State, tx: &mut Tx, id: &str, value: Value, target_scope: &str) {
    let root = workspace(s).to_owned();
    set_field(s, tx, OPEN, "");
    s.dispatch(
        Action::Request {
            method: "_reirin/settings/set".into(),
            params: json!({"scope":target_scope,"workspace_root":root,"id":id,"value":value}),
        },
        tx,
    );
}

fn set_local(s: &mut State, tx: &mut Tx, id: &str, value: Value) {
    let value = if id == "sidebar_width" {
        value
            .as_str()
            .and_then(|value| value.trim().parse::<f64>().ok())
            .and_then(serde_json::Number::from_f64)
            .map(Value::Number)
            .unwrap_or(value)
    } else {
        value
    };
    s.dispatch(
        Action::SetLocalSetting {
            id: id.into(),
            value,
        },
        tx,
    );
}

/// Search all daemon-provided representations, ranking a named setting ahead of a
/// description-only match without removing the broader catalog search results.
fn search_rank(item: &Value, query: &str) -> Option<u8> {
    if query.is_empty() {
        return Some(0);
    }
    if ["label", "id"].iter().any(|key| {
        item[key]
            .as_str()
            .unwrap_or("")
            .to_lowercase()
            .contains(query)
    }) {
        Some(0)
    } else if ["description", "value", "display_value"].iter().any(|key| {
        item[key]
            .as_str()
            .unwrap_or("")
            .to_lowercase()
            .contains(query)
    }) {
        Some(1)
    } else {
        None
    }
}

fn section_matches(query: &str, terms: &[&str]) -> bool {
    query.is_empty()
        || terms
            .iter()
            .any(|term| !term.is_empty() && term.to_lowercase().contains(query))
}

fn account_matches(s: &State, query: &str) -> bool {
    section_matches(
        query,
        &[
            "account",
            "login",
            "sign in",
            "sign out",
            "gateway",
            "token",
            "auth",
            s.tr("account.title"),
            s.tr("account.account"),
            s.tr("account.sign_in"),
            s.tr("account.sign_out"),
            s.tr("account.signed_out"),
            s.tr("account.signed_out_body"),
            s.daemon.auth["account"].as_str().unwrap_or(""),
            s.daemon.auth["gateway_url"].as_str().unwrap_or(""),
        ],
    )
}

fn models_matches(s: &State, query: &str) -> bool {
    if section_matches(
        query,
        &[
            "model",
            "models",
            "provider",
            "providers",
            "effort",
            "fast",
            "fast_mode",
            "reasoning",
            s.tr("settings.models"),
            s.tr("settings.default_model"),
            s.tr("settings.providers"),
            s.tr("models.title"),
            s.tr("models.scope"),
            s.tr("models.effort"),
            s.tr("models.effort_hint"),
            s.tr("models.fast"),
            s.tr("models.fast_hint"),
            s.tr("models.provider"),
            s.tr("models.provider_add"),
            s.snapshot()["config"]["model"].as_str().unwrap_or(""),
            s.snapshot()["config"]["provider"].as_str().unwrap_or(""),
        ],
    ) {
        return true;
    }
    super::pickers::providers(s).iter().any(|provider| {
        section_matches(
            query,
            &[
                provider["id"].as_str().unwrap_or(""),
                provider["base_url"].as_str().unwrap_or(""),
                provider["default_model"].as_str().unwrap_or(""),
            ],
        )
    })
}

fn permissions_matches(s: &State, query: &str) -> bool {
    section_matches(
        query,
        &[
            "permission",
            "permissions",
            "permission_mode",
            "approval",
            "approvals",
            "mode",
            "rules",
            "full access",
            "ask",
            "auto",
            s.tr("surface.permissions"),
            s.tr("permissions.rules"),
            s.tr("permissions.rules_hint"),
            s.tr("permissions.scope"),
            s.tr("permissions.ask_hint"),
            s.tr("permissions.auto_hint"),
            s.tr("permissions.full_hint"),
            s.tr("permissions.allowed"),
            s.tr("permissions.denied"),
        ],
    )
}

fn boolean(item: &Value) -> bool {
    let Some(options) = item["options"].as_array() else {
        return false;
    };
    options.len() == 2
        && options.iter().any(|v| v["value"] == "on")
        && options.iter().any(|v| v["value"] == "off")
}

fn numeric(id: &str) -> bool {
    matches!(
        id,
        "max_agent_steps" | "max_tool_result_bytes" | "compaction_trigger_k"
    )
}

fn submitted_value(id: &str, value: &str, target_scope: &str) -> Value {
    let value = value.trim();
    if target_scope == "project" && (value.is_empty() || value == "unset") {
        Value::Null
    } else if numeric(id) {
        value
            .parse::<u64>()
            .map_or_else(|_| json!(value), |number| json!(number))
    } else {
        json!(value)
    }
}

fn hidden_child(item: &Value, searching: bool) -> bool {
    !searching
        && item["parent"].as_str().is_some()
        && !item["enabled"].as_bool().unwrap_or(false)
        && item["unavailable"].is_null()
}

pub(super) fn heading(k: &Kit, key: &str, title: &str) -> El {
    paper::section_label(k, title).key(key).pt(16.0).pb(4.0)
}

pub(super) fn frame(k: &Kit, id: &str, label: &str, description: &str, control: El) -> El {
    // The copy never narrows below a readable measure: past that the row wraps and the
    // control drops below it, rather than the description collapsing to a letter per line.
    let mut copy = col()
        .key("copy")
        .w(COPY_MIN_WIDTH)
        .grow(1.0)
        .shrink()
        .min_w(COPY_MIN_WIDTH)
        .gap(2.0)
        .child(
            text(label)
                .key("label")
                .font(k.ty.body)
                .color(k.c.text_base)
                .w_full(),
        );
    if !description.is_empty() {
        copy = copy.child(
            text(description)
                .key("description")
                .font(k.ty.text_small)
                .color(k.c.text_muted)
                .w_full()
                .wrap(),
        );
    }
    col().w_full().py(8.0).gap(4.0).child(
        row()
            .key(format!("settings-row-{id}"))
            .role("group")
            .label(label)
            .w_full()
            .min_h(ROW_HEIGHT)
            .gaps(8.0, 16.0)
            .flex_wrap()
            .center_y()
            .justify_between()
            .child(copy)
            .child(control.max_w(CONTROL_WIDTH).min_w(0.0).shrink()),
    )
}

fn divider(k: &Kit) -> El {
    paper::hairline_h(k)
}

type Choice = (String, String, Option<String>);

fn segments(
    k: &Kit,
    spec: SelectField<'_>,
    choices: &[Choice],
    choose: impl Fn(&mut State, &str, &mut Tx) + 'static,
) -> El {
    let labels: Vec<_> = choices.iter().map(|(_, label, _)| label.as_str()).collect();
    let selected = choices
        .iter()
        .position(|(value, _, _)| value == spec.current);
    let values: Vec<_> = choices.iter().map(|(value, _, _)| value.clone()).collect();
    Segmented::new(&labels, selected)
        .label(spec.label)
        .disabled(spec.disabled)
        .on_pick(move |state: &mut State, index, tx| choose(state, &values[index], tx))
        .build(k)
        .key(format!("{}-trigger", spec.id))
}

/// Segments are equal-width, each as wide as the widest label, inside the
/// control column: only a set whose widest label fits that share stays segmented,
/// so a choice is never truncated (CJK glyphs count double). A current value outside
/// the choices (a custom theme name) keeps the select, which shows it by name.
fn small_enum(choices: &[Choice], current: &str) -> bool {
    let widest = choices
        .iter()
        .map(|(_, label, _)| {
            label
                .chars()
                .map(|c| if c >= '\u{2E80}' { 2.0 } else { 1.0 })
                .sum::<f32>()
        })
        .fold(0.0, f32::max);
    (2..=3).contains(&choices.len())
        && choices.len() as f32 * (widest * 7.5 + 24.0) <= CONTROL_WIDTH
        && choices
            .iter()
            .all(|(_, _, detail)| detail.as_deref().is_none_or(str::is_empty))
        && choices.iter().any(|(value, _, _)| value == current)
}

struct SelectField<'a> {
    id: &'a str,
    label: &'a str,
    current: &'a str,
    disabled: bool,
}

/// Use the kit's select listbox and keyboard focus group, but route open/close through
/// application Actions as well. The shared dismiss layer is installed before listboxes.
fn select(
    s: &State,
    k: &Kit,
    layers: &mut Vec<El>,
    spec: SelectField<'_>,
    choices: &[Choice],
    choose: impl Fn(&mut State, &str, &mut Tx) + Clone + 'static,
) -> El {
    let SelectField {
        id,
        label,
        current,
        disabled,
    } = spec;
    let labels: Vec<&str> = choices.iter().map(|(_, label, _)| label.as_str()).collect();
    let details: Vec<Option<&str>> = choices
        .iter()
        .map(|(_, _, detail)| detail.as_deref())
        .collect();
    let display = choices
        .iter()
        .find(|(value, _, _)| value == current)
        .map_or(current, |(_, label, _)| label.as_str());
    let open = field(s, OPEN) == id;
    let owned = choices.to_vec();
    let menu_id = id.to_owned();
    let current_index = choices
        .iter()
        .position(|(value, _, _)| value == current)
        .unwrap_or(0);
    let highlighted = field(s, "settings:choice")
        .parse::<usize>()
        .unwrap_or(current_index);
    let keyboard_choices = choices.to_vec();
    let keyboard_choose = choose.clone();
    let keyboard_id = id.to_owned();
    let layer_start = layers.len();
    let mut trigger = Select::new(id, &labels)
        .details(&details)
        .label(label)
        .current(Some(display))
        .open(open)
        .disabled(disabled)
        .highlighted(if open {
            labels.get(highlighted).copied()
        } else {
            None
        })
        .appearance(SelectAppearance::Field)
        .width(CONTROL_WIDTH)
        .on_choose(move |state: &mut State, label, tx| {
            if let Some((value, _, _)) = owned.iter().find(|(_, name, _)| name == label) {
                set_field(state, tx, OPEN, "");
                choose(state, value, tx);
            }
        })
        .build(k, layers);
    if layers.len() > layer_start
        && let Some(surface) = layers.pop()
    {
        layers.push(surface.transition(motion::popover(motion::of(k))));
    }
    trigger = paper::field_shell(k, open, trigger).focus_ring(2.0, 0.0, k.c.border_focus);
    if !disabled {
        trigger = trigger
            .on_press_tx(move |state: &mut State, tx| {
                let value = if field(state, OPEN) == menu_id {
                    ""
                } else {
                    &menu_id
                };
                set_field(state, tx, "settings:choice", &current_index.to_string());
                set_field(state, tx, OPEN, value);
            })
            .on_key(move |state: &mut State, event, tx| {
                let open = field(state, OPEN) == keyboard_id;
                let count = keyboard_choices.len();
                if count == 0 {
                    return false;
                }
                match event.key {
                    Key::Up | Key::Down | Key::Home | Key::End => {
                        let selected = field(state, "settings:choice")
                            .parse::<usize>()
                            .unwrap_or(current_index)
                            .min(count - 1);
                        let selected = match event.key {
                            Key::Home => 0,
                            Key::End => count - 1,
                            Key::Up if open => (selected + count - 1) % count,
                            Key::Down if open => (selected + 1) % count,
                            _ => current_index,
                        };
                        set_field(state, tx, "settings:choice", &selected.to_string());
                        set_field(state, tx, OPEN, &keyboard_id);
                        true
                    }
                    Key::Enter if open => {
                        let selected = field(state, "settings:choice")
                            .parse::<usize>()
                            .unwrap_or(current_index)
                            .min(count - 1);
                        set_field(state, tx, OPEN, "");
                        keyboard_choose(state, &keyboard_choices[selected].0, tx);
                        true
                    }
                    _ => false,
                }
            });
    }
    trigger
}

fn product_row(s: &State, k: &Kit, layers: &mut Vec<El>, item: &Value, rows: &[Value]) -> El {
    let id = item["id"].as_str().unwrap_or("");
    let label = item["label"].as_str().unwrap_or(id);
    let description = item["description"].as_str().unwrap_or("");
    let raw = item["value"].as_str().unwrap_or("");
    let editable = item["enabled"].as_bool().unwrap_or(false);
    let target_scope = scope(s).to_owned();
    let owned_id = id.to_owned();
    let control = if boolean(item) {
        let value = raw != "on";
        Switch::new(raw == "on")
            .label(label)
            .hide_label()
            .disabled(!editable)
            .on_toggle_tx(move |state: &mut State, tx| {
                set_setting(state, tx, &owned_id, json!(value), &target_scope);
            })
            .build(k)
            .key(format!("setting-{id}-switch"))
    } else if let Some(options) = item["options"].as_array().filter(|o| !o.is_empty()) {
        let choices = options
            .iter()
            .map(|option| {
                (
                    option["value"].as_str().unwrap_or("").to_owned(),
                    option["label"].as_str().unwrap_or("").to_owned(),
                    option["description"].as_str().map(str::to_owned),
                )
            })
            .collect::<Vec<_>>();
        let spec = SelectField {
            id: &format!("setting-{id}-select"),
            label,
            current: raw,
            disabled: !editable,
        };
        let choose = move |state: &mut State, value: &str, tx: &mut Tx| {
            set_setting(
                state,
                tx,
                &owned_id,
                submitted_value(&owned_id, value, &target_scope),
                &target_scope,
            );
        };
        if small_enum(&choices, raw) {
            segments(k, spec, &choices, choose)
        } else {
            select(s, k, layers, spec, &choices, choose)
        }
    } else {
        let key = format!("settings:row:{}:{id}", scope(s));
        let initial = if raw == "unset" {
            ""
        } else if id == "compaction_trigger_k" {
            raw.strip_suffix('k').unwrap_or(raw)
        } else {
            raw
        };
        let fallback = TextEdit::new(initial);
        let edit = s.fields.get(&key).unwrap_or(&fallback);
        let edit_key = key.clone();
        let initial = initial.to_owned();
        let submit_id = id.to_owned();
        let submit_scope = scope(s).to_owned();
        let submit_key = key.clone();
        let submit_default = raw.to_owned();
        let input = TextInput::new(edit)
            .label(label)
            .disabled(!editable)
            .width(None)
            .on_edit(move |state: &mut State| {
                state
                    .fields
                    .entry(edit_key.clone())
                    .or_insert_with(|| TextEdit::new(initial.clone()))
            })
            .on_submit(move |state: &mut State, tx| {
                let value = state
                    .fields
                    .get(&submit_key)
                    .map_or(submit_default.as_str(), |e| e.text.as_str());
                let value = submitted_value(&submit_id, value, &submit_scope);
                set_setting(state, tx, &submit_id, value, &submit_scope);
            })
            .height(30.0);
        let input = paper::text_field(k, edit.focused, input).key(format!("setting-{id}-input"));
        let input = if numeric(id) {
            input
                .role("spinbutton")
                .label(label)
                .a11y_value(edit.text.clone())
        } else {
            input
        };
        let apply_id = id.to_owned();
        let apply_scope = scope(s).to_owned();
        let apply_default = raw.to_owned();
        row()
            .w(CONTROL_WIDTH)
            .gap(8.0)
            .center_y()
            .child(input.grow(1.0).shrink())
            .child(
                Button::new(s.tr("settings.apply"))
                    .disabled(!editable)
                    .on_press_tx(move |state: &mut State, tx| {
                        let value = state
                            .fields
                            .get(&key)
                            .map_or(apply_default.as_str(), |e| e.text.as_str());
                        let value = submitted_value(&apply_id, value, &apply_scope);
                        set_setting(state, tx, &apply_id, value, &apply_scope);
                    })
                    .build(k)
                    .key(format!("setting-{id}-apply")),
            )
    };
    let mut result = frame(k, id, label, description, control);
    if id == "model" && scope(s) == "profile" {
        result = with_error(s, k, result, MODEL_SETTING_ERROR);
    }
    if item["gated"].as_bool().unwrap_or(false) || !editable {
        let reason = if let Some(reason) = item["unavailable"].as_str() {
            reason.to_owned()
        } else if let Some(parent) = item["parent"].as_str() {
            let parent = rows
                .iter()
                .find(|r| r["id"] == parent)
                .and_then(|r| r["label"].as_str())
                .unwrap_or(parent);
            trf(&s.locale, "settings.parent_gate", &[("parent", parent)])
        } else {
            s.tr("settings.gated").to_owned()
        };
        result = result.child(
            text(reason)
                .key(format!("setting-{id}-gate"))
                .role("note")
                .font(k.ty.small)
                .color(k.c.text_muted)
                .w_full(),
        );
    }
    let effective = item["effective"].as_str();
    let project = scope(s) == "project";
    if effective.is_some() || project {
        let mut meta = row().w_full().gap(12.0).center_y().justify_end();
        if let Some(effective) = effective {
            meta = meta.child(
                text(effective)
                    .key(format!("setting-{id}-effective"))
                    .font(k.ty.small)
                    .color(k.c.text_muted)
                    .grow(1.0)
                    .shrink()
                    .min_w(0.0)
                    .wrap_anywhere(),
            );
        }
        if project {
            let owned_id = id.to_owned();
            meta = meta.child(
                Button::new(s.tr("settings.unset"))
                    .variant(Variant::Quiet)
                    .disabled(!editable || raw == "unset")
                    .on_press_tx(move |state: &mut State, tx| {
                        set_setting(state, tx, &owned_id, Value::Null, "project")
                    })
                    .build(k)
                    .key(format!("setting-{id}-unset")),
            );
        }
        result = result.child(meta);
    }
    result
}

fn local_text(s: &State, k: &Kit, id: &str, label: &str, description: &str, value: String) -> El {
    let key = format!("settings:local:{id}");
    let fallback = TextEdit::new(&value);
    let edit = s.fields.get(&key).unwrap_or(&fallback);
    let edit_key = key.clone();
    let initial = value.clone();
    let submit_key = key.clone();
    let submit_default = value.clone();
    let submit_id = id.to_owned();
    let input = TextInput::new(edit)
        .label(label)
        .width(None)
        .on_edit(move |state: &mut State| {
            state
                .fields
                .entry(edit_key.clone())
                .or_insert_with(|| TextEdit::new(initial.clone()))
        })
        .on_submit(move |state: &mut State, tx| {
            let value = state
                .fields
                .get(&submit_key)
                .map_or(submit_default.as_str(), |e| e.text.as_str())
                .to_owned();
            set_local(state, tx, &submit_id, json!(value));
        })
        .height(30.0);
    let input = paper::text_field(k, edit.focused, input).key(format!("setting-{id}-input"));
    let owned_id = id.to_owned();
    let input = if id == "sidebar_width" {
        input
            .role("spinbutton")
            .label(label)
            .a11y_value(edit.text.clone())
    } else {
        input
    };
    let result = frame(
        k,
        id,
        label,
        description,
        row()
            .w(CONTROL_WIDTH)
            .gap(8.0)
            .center_y()
            .child(input.grow(1.0).shrink())
            .child(
                Button::new(s.tr("settings.apply"))
                    .on_press_tx(move |state: &mut State, tx| {
                        let value = state
                            .fields
                            .get(&key)
                            .map_or(value.as_str(), |e| e.text.as_str())
                            .to_owned();
                        set_local(state, tx, &owned_id, json!(value));
                    })
                    .build(k)
                    .key(format!("setting-{id}-apply")),
            ),
    );
    if id == "reirin_path" {
        with_error(s, k, result, REIRIN_PATH_SETTING_ERROR)
    } else {
        result
    }
}

fn local_toggle(k: &Kit, id: &str, label: &str, value: bool, disabled: bool) -> El {
    let owned_id = id.to_owned();
    frame(
        k,
        id,
        label,
        "",
        Switch::new(value)
            .label(label)
            .hide_label()
            .disabled(disabled)
            .on_toggle_tx(move |state: &mut State, tx| {
                set_local(state, tx, &owned_id, json!(!value))
            })
            .build(k)
            .key(format!("setting-{id}-switch")),
    )
}

fn shortcut_recorder(s: &State, k: &Kit) -> El {
    let recording = field(s, RECORDING) == "true";
    let caps = s
        .settings
        .global_shortcut
        .parse::<Shortcut>()
        .ok()
        .map(|v| v.keycaps().join(" + "));
    let title = if recording {
        s.tr("settings.press_shortcut").to_owned()
    } else {
        caps.unwrap_or_else(|| s.tr("settings.record_shortcut").into())
    };
    let control = Button::new(&title)
        .variant(Variant::Secondary)
        .selected(recording)
        .truncate()
        .on_press_tx(|state: &mut State, tx| {
            set_field(state, tx, "settings:shortcut_error", "");
            set_field(state, tx, RECORDING, "true");
        })
        .build(k)
        .key("setting-global_shortcut-recorder")
        .justify_start()
        .label(s.tr("settings.global_shortcut"))
        .a11y_value(&title)
        .description(s.tr("settings.shortcut_recording_hint"))
        .w(CONTROL_WIDTH)
        .on_physical_input(|state: &mut State, event, tx| {
            if field(state, RECORDING) != "true" {
                return false;
            }
            match event {
                PhysicalInput::FocusLost => set_field(state, tx, RECORDING, ""),
                PhysicalInput::Modifiers(_) => (),
                PhysicalInput::Key {
                    key,
                    mods,
                    pressed,
                    repeat,
                } => {
                    if !pressed || *repeat {
                        return true;
                    }
                    match key {
                        PhysicalKeyCode::Escape => set_field(state, tx, RECORDING, ""),
                        PhysicalKeyCode::Backspace => {
                            set_field(state, tx, RECORDING, "");
                            set_local(state, tx, "global_shortcut", json!(""));
                        }
                        PhysicalKeyCode::ShiftLeft
                        | PhysicalKeyCode::ShiftRight
                        | PhysicalKeyCode::ControlLeft
                        | PhysicalKeyCode::ControlRight
                        | PhysicalKeyCode::AltLeft
                        | PhysicalKeyCode::AltRight
                        | PhysicalKeyCode::SuperLeft
                        | PhysicalKeyCode::SuperRight
                        | PhysicalKeyCode::Fn
                        | PhysicalKeyCode::FnLock => (),
                        _ => match Shortcut::from_physical_key(*key, *mods).and_then(|shortcut| {
                            shortcut.require_modifier()?;
                            Ok(shortcut)
                        }) {
                            Ok(shortcut) => {
                                set_field(state, tx, RECORDING, "");
                                set_local(
                                    state,
                                    tx,
                                    "global_shortcut",
                                    json!(shortcut.to_string()),
                                );
                            }
                            Err(_) => set_field(state, tx, "settings:shortcut_error", "true"),
                        },
                    }
                }
            }
            true
        });
    let mut result = frame(
        k,
        "global_shortcut",
        s.tr("settings.global_shortcut"),
        s.tr("settings.global_shortcut_hint"),
        control,
    );
    if recording {
        result = result.child(
            text(s.tr("settings.shortcut_recording_hint"))
                .key("settings-shortcut-hint")
                .font(k.ty.small)
                .color(k.c.text_muted)
                .w_full(),
        );
    }
    if field(s, "settings:shortcut_error") == "true" {
        result = result.child(
            text(s.tr("settings.shortcut_invalid"))
                .key("settings-shortcut-error")
                .role("alert")
                .font(k.ty.small)
                .color(k.c.danger.fg)
                .w_full(),
        );
    }
    result
}

fn desktop_rows(s: &State, k: &Kit, query: &str) -> Vec<El> {
    let mut result = Vec::new();
    let matches = |id: &str, label: &str, description: &str, value: &str| {
        search_rank(
            &json!({"id":id,"label":label,"description":description,"value":value}),
            query,
        )
        .is_some()
    };
    let path = s
        .settings
        .reirin_path
        .as_ref()
        .map(|path| path.to_string_lossy().into_owned())
        .unwrap_or_default();
    if matches(
        "reirin_path",
        s.tr("settings.reirin_path"),
        s.tr("settings.reirin_path_hint"),
        &path,
    ) {
        result.push(local_text(
            s,
            k,
            "reirin_path",
            s.tr("settings.reirin_path"),
            s.tr("settings.reirin_path_hint"),
            path,
        ));
    }
    if matches(
        "global_shortcut",
        s.tr("settings.global_shortcut"),
        s.tr("settings.global_shortcut_hint"),
        &s.settings.global_shortcut,
    ) {
        result.push(shortcut_recorder(s, k));
    }
    for (id, key, value, disabled) in [
        (
            "notifications",
            "settings.notifications",
            s.settings.notifications,
            false,
        ),
        (
            "notify_attention",
            "settings.notify_attention",
            s.settings.notify_attention,
            !s.settings.notifications,
        ),
        (
            "notify_turn_finished",
            "settings.notify_turn_finished",
            s.settings.notify_turn_finished,
            !s.settings.notifications,
        ),
    ] {
        if matches(id, s.tr(key), "", if value { "on" } else { "off" }) {
            result.push(local_toggle(k, id, s.tr(key), value, disabled));
        }
    }
    let appearance = match s.dark {
        None => "system",
        Some(false) => "light",
        Some(true) => "dark",
    };
    if matches("appearance", s.tr("settings.appearance"), "", appearance) {
        let choices = [
            ("system", "settings.appearance_system"),
            ("light", "settings.appearance_light"),
            ("dark", "settings.appearance_dark"),
        ]
        .map(|(value, key)| (value.to_owned(), s.tr(key).to_owned(), None));
        let control = segments(
            k,
            SelectField {
                id: "setting-appearance-select",
                label: s.tr("settings.appearance"),
                current: appearance,
                disabled: false,
            },
            &choices,
            |state, value, tx| set_local(state, tx, "appearance", json!(value)),
        );
        result.push(frame(
            k,
            "appearance",
            s.tr("settings.appearance"),
            "",
            control,
        ));
    }
    if matches(
        "sidebar_width",
        s.tr("settings.sidebar_width"),
        s.tr("settings.sidebar_width_hint"),
        &s.settings.sidebar_width.to_string(),
    ) {
        result.push(local_text(
            s,
            k,
            "sidebar_width",
            s.tr("settings.sidebar_width"),
            s.tr("settings.sidebar_width_hint"),
            s.settings.sidebar_width.to_string(),
        ));
    }
    result
}

pub fn render(s: &State, k: &Kit) -> El {
    let query = s.search.text.trim().to_lowercase();
    let category = field(s, CATEGORY);
    let category = if category.is_empty() { "all" } else { category };
    // The profile/project switch and workspace only mean something where project settings
    // live; profile-only sections (Models & providers, Permissions, Interface…) hide them.
    let project_scoped = matches!(category, "all" | "project");
    let rows = s.view_data["rows"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or(&[]);
    let root = workspace(s);
    let mut layers = Vec::new();
    if !field(s, OPEN).is_empty() {
        layers.push(
            el().key("settings-select-dismiss")
                .absolute(0.0, 0.0)
                .w_full()
                .h_full()
                .on_press_tx(|state: &mut State, tx| set_field(state, tx, OPEN, "")),
        );
    }
    let mut navigation = col()
        .key("settings-categories")
        .role("navigation")
        .label(s.tr("settings.title"))
        .w_full()
        .gap(4.0);
    for (id, key) in [
        ("all", "settings.all"),
        ("account", "account.title"),
        ("interface", "settings.interface"),
        ("agent", "settings.agent"),
        ("advanced", "settings.advanced"),
        ("remote", "settings.remote"),
        ("models", "settings.models"),
        ("permissions", "surface.permissions"),
        ("project", "settings.project"),
        ("desktop", "settings.desktop"),
    ] {
        let active_category = if category == "all" && scope(s) == "project" {
            "project"
        } else {
            category
        };
        let selected = active_category == id;
        navigation = navigation.child(
            paper::list_row(
                k,
                selected,
                text(s.tr(key))
                    .font(if selected { k.ty.ui_medium } else { k.ty.ui })
                    .color(if id == "project" && root.is_empty() {
                        k.c.text_faint
                    } else {
                        k.c.text_base
                    })
                    .truncate(),
            )
            .role("button")
            .label(s.tr(key))
            .disabled(id == "project" && root.is_empty())
            .focusable(id != "project" || !root.is_empty())
            .on_press_tx(move |state: &mut State, tx| {
                let root = workspace(state).to_owned();
                let desired_scope = if id == "project" {
                    "project"
                } else {
                    "profile"
                };
                let changed_scope = scope(state) != desired_scope;
                set_field(state, tx, CATEGORY, id);
                set_field(state, tx, OPEN, "");
                if changed_scope {
                    get_settings(state, tx, desired_scope, &root);
                }
                tx.scroll_to_instant("settings-scroll", 0.0, 0.0);
            })
            .key(format!("settings-category-{id}"))
            .w_full()
            .focus_selected(selected),
        );
    }
    let scope_root = root.to_owned();
    let project = scope(s) == "project";
    let scope_toggle = Switch::new(project)
        .label(s.tr("settings.project"))
        .disabled(root.is_empty())
        .on_toggle_tx(move |state: &mut State, tx| {
            set_field(state, tx, CATEGORY, if project { "all" } else { "project" });
            get_settings(
                state,
                tx,
                if project { "profile" } else { "project" },
                &scope_root,
            );
        })
        .build(k)
        .key("settings-project-scope");
    let mut workspaces: Vec<String> = s
        .daemon
        .sessions
        .values()
        .filter_map(|item| item["workspace_root"].as_str())
        .chain(
            s.snapshot()["config"]["workspaces"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_str),
        )
        .chain((!root.is_empty()).then_some(root))
        .map(str::to_owned)
        .collect();
    workspaces.sort();
    workspaces.dedup();
    let workspace_choices = workspaces
        .iter()
        .map(|root| (root.clone(), root.clone(), None))
        .collect::<Vec<_>>();
    let workspace_control = select(
        s,
        k,
        &mut layers,
        SelectField {
            id: "settings-workspace-select",
            label: s.tr("settings.workspace"),
            current: root,
            disabled: workspaces.is_empty(),
        },
        &workspace_choices,
        |state, value, tx| {
            let target_scope = scope(state).to_owned();
            set_field(state, tx, WORKSPACE, value);
            get_settings(state, tx, &target_scope, value);
        },
    );
    let mut content = col().key("settings-rows").w_full();
    if let Some(reason) = s.error.as_deref().filter(|_| claims_error(s)) {
        content = content.child(
            text(trf(&s.locale, "settings.rejected", &[("reason", reason)]))
                .key("settings-rejected-change")
                .role("alert")
                .font(k.ty.small)
                .color(k.c.danger.fg)
                .py(8.0)
                .w_full()
                .wrap_anywhere(),
        );
    }
    let mut matches = rows
        .iter()
        .filter(|item| !hidden_child(item, !query.is_empty()))
        // Models & providers and Permissions draw these with their own controls.
        .filter(|item| {
            !matches!(
                item["id"].as_str(),
                Some("model" | "effort" | "fast_mode" | "permission_mode")
            )
        })
        .filter(|item| category == "all" || item["category"] == category)
        .filter_map(|item| search_rank(item, &query).map(|rank| (rank, item)))
        .collect::<Vec<_>>();
    matches.sort_by_key(|(rank, _)| *rank);
    // Keep each category under one heading, ordered by its best match.
    let mut categories: Vec<&str> = Vec::new();
    for (_, item) in &matches {
        let item_category = item["category"].as_str().unwrap_or("");
        if !categories.contains(&item_category) {
            categories.push(item_category);
        }
    }
    matches.sort_by_key(|(_, item)| {
        let item_category = item["category"].as_str().unwrap_or("");
        categories.iter().position(|c| *c == item_category)
    });
    let mut count = 0;
    if account_matches(s, &query) && matches!(category, "all" | "account") && scope(s) == "profile"
    {
        for section in super::account::settings_section(s, k) {
            content = content.child(section);
            count += 1;
        }
    }
    if models_matches(s, &query) && matches!(category, "all" | "models") && scope(s) == "profile" {
        for section in models_section(s, k, &mut layers) {
            content = content.child(section);
            count += 1;
        }
    }
    if permissions_matches(s, &query)
        && matches!(category, "all" | "permissions")
        && scope(s) == "profile"
    {
        for section in permissions_section(s, k) {
            content = content.child(section);
            count += 1;
        }
    }
    let mut previous_category = "";
    for (_, item) in matches {
        let item_category = item["category"].as_str().unwrap_or("");
        if previous_category != item_category {
            content = content.child(heading(
                k,
                &format!("settings-heading-{item_category}"),
                item["category_label"].as_str().unwrap_or(""),
            ));
            previous_category = item_category;
        } else if count != 0 {
            content = content.child(divider(k));
        }
        content = content.child(product_row(s, k, &mut layers, item, rows));
        count += 1;
    }
    if category == "all" || category == "desktop" {
        let local_rows = desktop_rows(s, k, &query);
        if !local_rows.is_empty() {
            count += local_rows.len();
            content = content.child(heading(
                k,
                "settings-heading-desktop",
                s.tr("settings.desktop"),
            ));
            for (index, setting) in local_rows.into_iter().enumerate() {
                if index != 0 {
                    content = content.child(divider(k));
                }
                content = content.child(setting);
            }
        }
    }
    if count == 0 {
        let message = if rows.is_empty() && category != "desktop" && s.view_data.is_null() {
            s.tr("settings.loading")
        } else {
            s.tr("settings.no_results")
        };
        content = content.child(
            text(message)
                .key("settings-empty")
                .role("status")
                .font(k.ty.ui_medium)
                .color(k.c.text_muted)
                .w_full()
                .py(24.0),
        );
    }
    let search = TextInput::new(&s.search)
        .label(s.tr("settings.search"))
        .placeholder(s.tr("settings.search"))
        .on_edit(|state: &mut State| &mut state.search)
        .on_change(|state: &mut State, tx| {
            set_field(state, tx, OPEN, "");
            tx.scroll_to_instant("settings-scroll", 0.0, 0.0);
        });
    let mut scope_controls = col()
        .key("settings-scope-controls")
        .w_full()
        .gap(6.0)
        .child(
            row()
                .w_full()
                .flex_wrap()
                .gaps(8.0, 16.0)
                .center_y()
                .child(scope_toggle)
                .child(workspace_control.max_w(CONTROL_WIDTH).min_w(0.0).shrink()),
        );
    if root.is_empty() {
        scope_controls = scope_controls.child(
            text(s.tr("settings.no_workspace"))
                .key("settings-no-workspace")
                .font(k.ty.small)
                .color(k.c.text_muted)
                .w_full(),
        );
    }
    // Settings sits directly on the main sheet: no card of its own, whitespace between the
    // categories and their rows.
    let sheet = col()
        .key("settings")
        .role("region")
        .label(s.tr("settings.title"))
        .w_full()
        .max_w(SHEET_WIDTH)
        .h_full()
        .min_h(0.0)
        .px(GUTTER)
        .pt(GUTTER)
        .gap(16.0)
        .child(paper::page_header(k, s.tr("settings.title"), None, None).key("settings-title"))
        .child(
            row()
                .key("settings-layout")
                .w_full()
                .grow(1.0)
                .min_h(0.0)
                .gap(32.0)
                .child(
                    col()
                        .w(NAV_WIDTH)
                        .gap(12.0)
                        .child(
                            paper::search_field(
                                k,
                                s.search.focused,
                                search.height(36.0).width(None),
                            )
                            .key("settings-search"),
                        )
                        .child(navigation),
                )
                .child(
                    col()
                        .grow(1.0)
                        .shrink()
                        .min_w(0.0)
                        .min_h(0.0)
                        .gap(8.0)
                        .children(project_scoped.then_some(scope_controls))
                        .child(
                            col()
                                .key("settings-scroll")
                                .role("scroll-view")
                                .label(s.tr("settings.title"))
                                .w_full()
                                .grow(1.0)
                                .min_h(0.0)
                                .scroll(ScrollSpec {
                                    stick_bottom: false,
                                })
                                .child(content),
                        ),
                ),
        );
    rune_kit::root(col().w_full().h_full().items_center().child(sheet), layers).on_key(
        |state: &mut State, event, tx| {
            if matches!(event.key, Key::Escape) && !field(state, OPEN).is_empty() {
                set_field(state, tx, OPEN, "");
                true
            } else {
                false
            }
        },
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn named_settings_rank_before_incidental_description_matches() {
        let named =
            json!({"id":"model","label":"模型","description":"选择模型","value":"gateway/default"});
        let incidental = json!({"id":"review_model","label":"审查模型","description":"Uses the main model by default","value":"default"});
        assert_eq!(search_rank(&named, "model"), Some(0));
        assert_eq!(search_rank(&incidental, "main model"), Some(1));
        assert_eq!(search_rank(&named, "gateway"), Some(1));
        assert_eq!(search_rank(&named, "选择"), Some(1));
        assert_eq!(search_rank(&named, "absent"), None);
    }

    #[test]
    fn project_context_remains_an_enum_and_inactive_children_are_searchable() {
        assert!(boolean(
            &json!({"options":[{"value":"off"},{"value":"on"}]})
        ));
        assert!(!boolean(
            &json!({"options":[{"value":"unset"},{"value":"off"},{"value":"on"}]})
        ));
        let child = json!({"parent":"auto_compaction","enabled":false,"unavailable":null});
        assert!(hidden_child(&child, false));
        assert!(!hidden_child(&child, true));
    }

    #[test]
    fn numbers_and_project_unset_keep_protocol_types() {
        assert_eq!(submitted_value("max_agent_steps", "0", "project"), json!(0));
        assert_eq!(
            submitted_value("max_tool_result_bytes", "1048576", "project"),
            json!(1048576)
        );
        assert_eq!(
            submitted_value("project_context", "unset", "project"),
            Value::Null
        );
        assert_eq!(
            submitted_value("max_agent_steps", "", "project"),
            Value::Null
        );
        assert_eq!(
            submitted_value("compaction_trigger_k", "default", "profile"),
            json!("default")
        );
    }

    fn fixture() -> State {
        let mut state = State::default();
        state.demo = true;
        state.surface = "settings".into();
        state.view_data = json!({"scope":"profile","workspace_root":"/workspace","rows":[
            {"id":"animations","category":"interface","category_label":"Interface","label":"Animations","description":"Motion level","value":"full","display_value":"Full","enabled":true,"gated":false,"unavailable":null,"parent":null,"options":[{"value":"off","label":"Off"},{"value":"full","label":"Full"}]},
            {"id":"model","category":"agent","category_label":"Agent","label":"Model","description":"Main model","value":"test/model","display_value":"test/model","enabled":true,"gated":false,"unavailable":null,"parent":null,"options":[]},
            {"id":"auto_compaction","category":"agent","category_label":"Agent","label":"Automatic compaction","description":"Compact ahead of time","value":"off","display_value":"Off","enabled":true,"gated":false,"unavailable":null,"parent":null,"options":[{"value":"off","label":"Off"},{"value":"on","label":"On"}]},
            {"id":"compaction_trigger_k","category":"agent","category_label":"Agent","label":"Compaction threshold","description":"Context size that triggers compaction","value":"unset","display_value":"80%","enabled":false,"gated":true,"unavailable":null,"parent":"auto_compaction","options":[]},
            {"id":"theme","category":"interface","category_label":"Interface","label":"Theme","description":"Light, dark or system","value":"solarized","display_value":"solarized","enabled":true,"gated":false,"unavailable":null,"parent":null,"options":[{"value":"auto","label":"Auto"},{"value":"light","label":"Light"},{"value":"dark","label":"Dark"}]}
        ]});
        state
    }

    fn view(state: &State, _: &mut rune::Cx<State>) -> El {
        render(state, crate::theme::kit(false, crate::theme::Motion::Off))
    }

    fn click(runtime: &mut rune::Runtime<State>, key: &str) {
        let (x, y) = runtime.find(key).unwrap_or_else(|| panic!("missing {key}"));
        runtime.pointer_down(x, y);
        runtime.pointer_up(x, y);
        runtime.frame(0.0);
    }

    #[test]
    fn category_filter_and_search_reveal_parent_gated_children() {
        let mut runtime =
            rune::Runtime::new(fixture(), view, (1000.0, 900.0), rune::Env::new(false, 1.0));
        runtime.frame(0.0);
        assert!(runtime.find("setting-animations-select-trigger").is_some());
        // Model, effort, Fast and permission mode live in their own sections.
        assert!(runtime.find("setting-model-input").is_none());
        assert!(runtime.find("settings-heading-models").is_some());
        assert!(runtime.find("setting-compaction_trigger_k-input").is_none());
        click(&mut runtime, "settings-category-agent");
        assert!(runtime.find("setting-animations-select-trigger").is_none());
        assert!(runtime.find("setting-auto_compaction-switch").is_some());
        click(&mut runtime, "settings-search");
        runtime.key(rune::KeyEvent {
            key: Key::Text("threshold".into()),
            mods: rune::Mods::default(),
        });
        runtime.frame(0.0);
        assert!(runtime.find("setting-model-input").is_none());
        assert!(runtime.find("setting-compaction_trigger_k-input").is_some());
        assert!(runtime.find("setting-compaction_trigger_k-gate").is_some());
    }

    #[test]
    fn a_custom_theme_stays_named_until_a_choice_replaces_it() {
        let mut runtime =
            rune::Runtime::new(fixture(), view, (1000.0, 900.0), rune::Env::new(false, 1.0));
        runtime.frame(0.0);
        // A theme name outside Auto / Light / Dark keeps the select, which shows it by name.
        let elements = runtime.elements();
        let trigger = elements
            .iter()
            .find(|element| element.key.as_deref() == Some("setting-theme-select-trigger"))
            .expect("theme select");
        assert!(elements.iter().any(|element| {
            element.path.starts_with(&trigger.path)
                && [&element.text, &element.label]
                    .into_iter()
                    .any(|shown| shown.as_deref().is_some_and(|s| s.contains("solarized")))
        }));
        // A named choice is segmented like any short enum.
        let choices = [
            ("auto".into(), "Auto".into(), None),
            ("light".into(), "Light".into(), None),
            ("dark".into(), "Dark".into(), None),
        ];
        assert!(small_enum(&choices, "dark"));
        assert!(!small_enum(&choices, "solarized"));
    }

    #[test]
    fn ranked_search_keeps_one_heading_per_category() {
        let mut state = fixture();
        state.view_data = json!({"scope":"profile","workspace_root":"/workspace","rows":[
            {"id":"motion","category":"interface","category_label":"Interface","label":"Motion","description":"","value":"","display_value":"","enabled":true,"gated":false,"unavailable":null,"parent":null,"options":[]},
            {"id":"budget","category":"agent","category_label":"Agent","label":"Motion budget","description":"","value":"","display_value":"","enabled":true,"gated":false,"unavailable":null,"parent":null,"options":[]},
            {"id":"blur","category":"interface","category_label":"Interface","label":"Blur","description":"Softens motion","value":"","display_value":"","enabled":true,"gated":false,"unavailable":null,"parent":null,"options":[]}
        ]});
        let mut runtime =
            rune::Runtime::new(state, view, (1000.0, 900.0), rune::Env::new(false, 1.0));
        runtime.frame(0.0);
        click(&mut runtime, "settings-search");
        runtime.key(rune::KeyEvent {
            key: Key::Text("motion".into()),
            mods: rune::Mods::default(),
        });
        runtime.frame(0.0);
        let y = |key: &str| {
            runtime
                .find(key)
                .unwrap_or_else(|| panic!("missing {key}"))
                .1
        };
        assert!(y("settings-row-motion") < y("settings-row-blur"));
        assert!(y("settings-row-blur") < y("settings-heading-agent"));
        assert!(y("settings-heading-agent") < y("settings-row-budget"));
    }

    #[test]
    fn enum_keyboard_navigation_and_escape_use_application_state() {
        let mut runtime =
            rune::Runtime::new(fixture(), view, (1000.0, 900.0), rune::Env::new(false, 1.0));
        runtime.frame(0.0);
        click(&mut runtime, "settings-workspace-select-trigger");
        assert_eq!(field(&runtime.state, OPEN), "settings-workspace-select");
        runtime.key(rune::KeyEvent {
            key: Key::Home,
            mods: rune::Mods::default(),
        });
        runtime.frame(0.0);
        assert_eq!(field(&runtime.state, "settings:choice"), "0");
        runtime.key(rune::KeyEvent {
            key: Key::Escape,
            mods: rune::Mods::default(),
        });
        runtime.frame(0.0);
        assert!(field(&runtime.state, OPEN).is_empty());
    }

    #[test]
    fn search_surfaces_models_permissions_and_account_sections() {
        for (query, expected_key) in [
            ("model", "settings-heading-models"),
            ("permission", "settings-heading-permissions"),
            ("account", "settings-heading-account"),
        ] {
            let mut runtime =
                rune::Runtime::new(fixture(), view, (1000.0, 900.0), rune::Env::new(false, 1.0));
            runtime.frame(0.0);
            click(&mut runtime, "settings-search");
            runtime.key(rune::KeyEvent {
                key: Key::Text(query.into()),
                mods: rune::Mods::default(),
            });
            runtime.frame(0.0);
            assert!(
                runtime.find(expected_key).is_some(),
                "searching {query:?} should surface {expected_key}"
            );
        }
    }
}
