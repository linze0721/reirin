//! Daemon-backed catalogs and command results. Durable state stays in the host;
//! fields here contain only search text, staged choices and local confirmations.
use std::collections::{BTreeMap, BTreeSet, HashSet};

use rune::{Align, El, ScrollSpec, Side, TextEdit, Tx, col, el, icon, row, text};
use rune_kit::{Kit, Markdown, TextInput, glyphs};
use serde_json::{Value, json};

use super::paper::{self, Button, CardTone, IconButton, PillTone, Size, Variant};
use crate::app::{Action, MODEL_SETTING_ERROR, State};
use crate::theme::Paper;
use crate::{i18n::trf, theme};
use theme::layout::{GUTTER, HAIRLINE, READING_WIDTH, ROW_HEIGHT};

pub(crate) const TREE_DETAILS: &str = "picker:tree-details";
/// The folder whose add or remove the daemon has not answered yet.
pub(crate) const FOLDER_PENDING: &str = "folders:pending";
/// Why the daemon rejected the last folder change, shown above the list.
pub(crate) const FOLDER_ERROR: &str = "folders:error";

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
fn note(k: &Kit, value: impl Into<String>) -> El {
    text(value).font(k.ty.ui).color(k.c.text_muted).w_full()
}
fn group_label(k: &Kit, value: impl Into<String>) -> El {
    paper::section_label(k, value).w_full().px(10.0).py(4.0)
}

fn panel(s: &State, k: &Kit, key: &str, title: &str) -> El {
    col()
        .key(key)
        .role("region")
        .label(title)
        .w_full()
        .max_w(READING_WIDTH + GUTTER * 2.0)
        .h_full()
        .min_h(0.0)
        .self_center()
        .px(GUTTER)
        .pt(32.0)
        .pb(GUTTER)
        .gap(12.0)
        .child(paper::page_header(
            k,
            title,
            None,
            Some(
                IconButton::new(k.glyph.close)
                    .variant(Variant::Quiet)
                    .label(s.tr("common.close"))
                    .on_press_tx(|s: &mut State, tx| {
                        s.dispatch(Action::Surface("transcript".into()), tx)
                    })
                    .build(k)
                    .key(format!("{key}-close")),
            ),
        ))
}

fn palette_row(k: &Kit, title: &str, description: &str, detail: &str, selected: bool) -> El {
    let mut copy = col().grow(1.0).shrink().min_w(0.0).child(
        text(title)
            .font(if selected {
                rune::TextStyle {
                    weight: 500.0,
                    ..k.ty.ui
                }
            } else {
                k.ty.ui_medium
            })
            .color(k.c.text_base)
            .truncate(),
    );
    if !description.is_empty() {
        copy = copy.child(
            text(description)
                .font(k.ty.small)
                .color(k.c.text_muted)
                .truncate(),
        );
    }
    let mut result = row().w_full().min_w(0.0).gap(12.0).center_y().child(copy);
    if !detail.is_empty() {
        result = result.child(
            text(detail)
                .font(k.ty.text_xsmall)
                .color(k.c.text_muted)
                .max_w(215.0)
                .min_w(0.0)
                .shrink()
                .truncate(),
        );
    }
    paper::list_row(k, selected, result)
}

fn disclosure(s: &State, k: &Kit, key: String, open: bool) -> El {
    let label = s.tr(if open {
        "common.show_less"
    } else {
        "common.show_more"
    });
    IconButton::new(if open {
        k.glyph.chevron_up
    } else {
        k.glyph.chevron_down
    })
    .label(label)
    .expanded(open)
    .build(k)
    .key(key)
}

fn divider(k: &Kit) -> El {
    paper::hairline_h(k)
}
fn input(s: &State, k: &Kit, key: &str, label: &str, initial: &str) -> El {
    let fallback = TextEdit::new(initial);
    let edit = s.fields.get(key).unwrap_or(&fallback);
    let name = key.to_owned();
    let initial = initial.to_owned();
    let input = TextInput::new(edit)
        .width(None)
        .label(label)
        .placeholder(label)
        .on_edit(move |s: &mut State| {
            s.fields
                .entry(name.clone())
                .or_insert_with(|| TextEdit::new(&initial))
        });
    paper::text_field(k, edit.focused, input).key(key).w_full()
}

fn search_input(s: &State, label: &str) -> TextInput {
    TextInput::new(&s.search)
        .label(label)
        .placeholder(label)
        .height(36.0)
        .width(None)
        .on_edit(|s: &mut State| &mut s.search)
}

fn scroll(body: El, key: &str) -> El {
    col()
        .key(key)
        .w_full()
        .grow(1.0)
        .min_h(0.0)
        .scroll(ScrollSpec {
            stick_bottom: false,
        })
        .child(body.w_full())
}
fn matches(query: &str, values: &[&str]) -> bool {
    query
        .split_whitespace()
        .all(|word| values.iter().any(|v| v.to_lowercase().contains(word)))
}
fn data(s: &State) -> &Value {
    if s.view_data["kind"] == "snapshot" {
        &s.view_data["snapshot"]
    } else {
        &s.view_data
    }
}

/// Which anchored popover is open (`model`, `effort`, `permissions`, `settings-model`).
pub(super) const POPOVER: &str = "ui:popover";
/// The model popover's provider filter: empty for every provider.
const PROVIDER_FILTER: &str = "models:provider_filter";
/// A Full access choice waiting for the user's acknowledgement in the permission popover.
const FULL_ACCESS_CONFIRM: &str = "ui:full_access_confirm";
/// Popovers are a column wide enough for a qualified model id beside its context size.
pub(super) const POPOVER_WIDTH: f32 = 380.0;
/// The model list scrolls past this height inside its popover.
const MODEL_LIST_HEIGHT: f32 = 320.0;

pub(super) fn popover_open(s: &State, name: &str) -> bool {
    s.selected
        .get(POPOVER)
        .and_then(|open| open.first())
        .is_some_and(|open| open == name)
}

/// Opens `name`, or closes it when it is already open; a newly opened popover starts unfiltered.
pub(crate) fn toggle_popover(s: &mut State, name: &str) {
    s.selected.remove(FULL_ACCESS_CONFIRM);
    if popover_open(s, name) {
        s.selected.remove(POPOVER);
    } else {
        s.selected.insert(POPOVER.into(), vec![name.into()]);
        s.search.clear();
    }
}

pub(super) fn close_popover(s: &mut State) {
    s.selected.remove(POPOVER);
    s.selected.remove(FULL_ACCESS_CONFIRM);
}

/// A raised surface anchored to the control it changes. Escape and a press outside close it.
pub(super) fn popover(k: &Kit, key: &str, label: &str, anchor: &str, side: Side, body: El) -> El {
    let mut surface = paper::card(k, CardTone::Raised, body)
        .key(key)
        .role("dialog")
        .label(label)
        .w(POPOVER_WIDTH)
        .min_h(0.0)
        .padding(6.0)
        .modal(true, close_popover);
    for shadow in k.shadow_layers(&k.elevation.floating) {
        surface = surface.box_shadow(shadow);
    }
    surface
        .anchored_fit(anchor, side, Align::End, 6.0)
        .instant_changes()
        .transition(super::motion::popover(super::motion::of(k)))
}

/// The settings write behind every model, effort, Fast and permission control: a profile
/// default the daemon applies to every open session (`_reirin/settings/set`).
pub(super) fn set_default(s: &mut State, tx: &mut Tx, id: &str, value: Value) {
    let params = json!({
        "session_id": s.active,
        "scope": "profile",
        "workspace_root": s.snapshot()["session"]["workspace_root"],
        "id": id,
        "value": value,
    });
    s.dispatch(request("_reirin/settings/set", params), tx);
}

/// A model id's display name: its last path segment in title case with short version numbers
/// joined ("anthropic/claude-sonnet-4-5" → "Claude Sonnet 4.5"); vowelless words read as
/// acronyms ("gpt" → "GPT").
pub(super) fn model_name(id: &str) -> String {
    let base = id.rsplit('/').next().unwrap_or(id);
    let mut words: Vec<String> = Vec::new();
    for token in base
        .split(['-', '_', ' '])
        .filter(|token| !token.is_empty())
    {
        let short_number = token.len() <= 2 && token.bytes().all(|b| b.is_ascii_digit());
        if let Some(last) = words.last_mut()
            && short_number
            && last.bytes().all(|b| b.is_ascii_digit() || b == b'.')
        {
            last.push('.');
            last.push_str(token);
            continue;
        }
        let acronym = token.bytes().all(|b| b.is_ascii_alphabetic())
            && !token.bytes().any(|b| b"aeiouAEIOU".contains(&b));
        words.push(if acronym {
            token.to_ascii_uppercase()
        } else {
            let mut chars = token.chars();
            chars.next().map_or_else(String::new, |first| {
                first.to_uppercase().chain(chars).collect()
            })
        });
    }
    if words.is_empty() {
        base.to_owned()
    } else {
        words.join(" ")
    }
}

/// A context window as people say it: 200K, 1M.
fn context_size(tokens: u64) -> String {
    if tokens >= 1_000_000 && tokens.is_multiple_of(1_000_000) {
        format!("{}M", tokens / 1_000_000)
    } else if tokens >= 1000 {
        format!("{}K", tokens / 1000)
    } else {
        tokens.to_string()
    }
}

pub(super) fn effort_label<'a>(s: &'a State, effort: &'a str) -> &'a str {
    match effort {
        "" | "default" => s.tr("models.effort_default"),
        "none" => s.tr("models.effort_none"),
        "minimal" => s.tr("models.effort_minimal"),
        "low" => s.tr("models.effort_low"),
        "medium" => s.tr("models.effort_medium"),
        "high" => s.tr("models.effort_high"),
        "xhigh" => s.tr("models.effort_xhigh"),
        "max" => s.tr("models.effort_max"),
        _ => effort,
    }
}

/// Every catalog model as `(id, provider, capability record)`, from the parallel `ids` list
/// or, for extensions that send only capability records, from `models`.
fn model_entries<'a>(
    catalog: &'a Value,
    provider: &'a str,
) -> Vec<(&'a str, &'a str, Option<&'a Value>)> {
    let models = catalog["models"].as_array();
    let detail = |id: &str| models.and_then(|models| models.iter().find(|model| model["id"] == id));
    match catalog["ids"].as_array() {
        Some(ids) => ids
            .iter()
            .filter_map(Value::as_str)
            .map(|id| {
                let record = detail(id);
                (
                    id,
                    record
                        .and_then(|m| m["source"].as_str())
                        .unwrap_or(provider),
                    record,
                )
            })
            .collect(),
        None => models
            .into_iter()
            .flatten()
            .filter_map(|m| {
                Some((
                    m["id"].as_str()?,
                    m["source"].as_str().unwrap_or(""),
                    Some(m),
                ))
            })
            .collect(),
    }
}

/// The capability record of the session's current model, when the catalog has one.
pub(super) fn current_model(s: &State) -> Option<&Value> {
    let id = s.snapshot()["config"]["model"].as_str()?;
    s.models["models"]
        .as_array()?
        .iter()
        .find(|model| model["id"] == id)
}

/// Configured providers (`_reirin/providers/list`) in settings order.
pub(super) fn providers(s: &State) -> &[Value] {
    s.providers["providers"]
        .as_array()
        .map_or(&[], Vec::as_slice)
}

type ModelGroup<'a> = (&'a str, Vec<(&'a str, Option<&'a Value>)>);

/// The model catalog as a searchable list grouped by provider: the composer's model popover,
/// the Settings model picker and the Models surface. Choosing a row writes the profile default
/// model; the daemon keeps effort and Fast while the new model supports them.
pub(super) fn model_menu(s: &State, k: &Kit) -> El {
    let p = theme::paper(k.dark);
    let config = &s.snapshot()["config"];
    let current = config["model"].as_str().unwrap_or("");
    let active_provider = config["provider"].as_str().unwrap_or("");
    let filter = field(s, PROVIDER_FILTER);
    let query = s.search.text.to_lowercase();
    let entries = model_entries(&s.models, active_provider);
    let mut sources: Vec<&str> = providers(s)
        .iter()
        .filter_map(|p| p["id"].as_str())
        .collect();
    for (_, source, _) in &entries {
        if !source.is_empty() && !sources.contains(source) {
            sources.push(source);
        }
    }
    // One line of chips that scrolls sideways when providers outnumber the width.
    let mut filters = row()
        .key("model-provider-filter")
        .role("radiogroup")
        .label(s.tr("models.provider"))
        .gap(2.0)
        .px(4.0)
        .child(
            Button::new(s.tr("models.all_providers"))
                .variant(Variant::Quiet)
                .size(Size::Small)
                .selected(filter.is_empty())
                .on_press_tx(|s: &mut State, tx| set(s, tx, PROVIDER_FILTER, ""))
                .build(k)
                .key("model-provider-all"),
        );
    for source in &sources {
        let value = (*source).to_owned();
        filters = filters.child(
            Button::new(*source)
                .variant(Variant::Quiet)
                .size(Size::Small)
                .selected(filter == *source)
                .on_press_tx(move |s: &mut State, tx| set(s, tx, PROVIDER_FILTER, value.clone()))
                .build(k)
                .key(format!("model-provider-{source}")),
        );
    }
    let mut groups: Vec<ModelGroup<'_>> = Vec::new();
    for (id, source, record) in entries {
        if (!filter.is_empty() && source != filter)
            || !matches(&query, &[id, source, &model_name(id)])
        {
            continue;
        }
        match groups.iter_mut().find(|(name, _)| *name == source) {
            Some((_, models)) => models.push((id, record)),
            None => groups.push((source, vec![(id, record)])),
        }
    }
    let mut list = col()
        .key("model-options")
        .role("listbox")
        .label(s.tr("models.title"))
        .w_full()
        .gap(2.0);
    if groups.is_empty() {
        list = list.child(
            text(s.tr(if s.models.is_null() {
                "common.loading"
            } else {
                "models.empty"
            }))
            .key("model-empty")
            .role("status")
            .font(k.ty.ui)
            .color(p.muted)
            .px(10.0)
            .py(12.0),
        );
    }
    for (source, models) in groups {
        let unavailable = providers(s)
            .iter()
            .find(|provider| provider["id"] == source)
            .filter(|provider| provider["credential"] == "missing")
            .map(|_| {
                trf(
                    &s.locale,
                    "models.provider_needs_key",
                    &[("provider", source)],
                )
            });
        list = list.child(
            text(if source.is_empty() {
                s.tr("models.provider")
            } else {
                source
            })
            .role("heading")
            .level(3)
            .font(k.ty.text_xsmall_medium)
            .color(p.muted)
            .w_full()
            .px(10.0)
            .pt(8.0)
            .pb(2.0),
        );
        for (id, record) in models {
            let selected = id == current;
            let mut detail = vec![id.to_owned()];
            if let Some(size) = record.and_then(|r| r["context_window"].as_u64()) {
                detail.push(trf(
                    &s.locale,
                    "models.context",
                    &[("size", &context_size(size))],
                ));
            }
            let secondary = unavailable.clone().unwrap_or_else(|| detail.join(" · "));
            let name = model_name(id);
            let mut content = row().w_full().gap(10.0).center_y().child(
                col()
                    .grow(1.0)
                    .shrink()
                    .min_w(0.0)
                    .gap(1.0)
                    .child(
                        text(&name)
                            .font(k.ty.ui_medium)
                            .color(p.text)
                            .truncate()
                            .a11y_hidden(),
                    )
                    .child(
                        text(&secondary)
                            .font(k.ty.small)
                            .color(if unavailable.is_some() {
                                p.warning
                            } else if selected {
                                p.secondary
                            } else {
                                p.muted
                            })
                            .truncate()
                            .a11y_hidden(),
                    ),
            );
            if selected {
                content = content.child(icon(&glyphs::CHECK, 14.0).color(p.text).a11y_hidden());
            }
            let mut option = paper::list_row(k, selected, content)
                .key(format!("model-{id}"))
                .role("option")
                .label(name)
                .description(secondary)
                .checked(selected)
                .min_h(44.0);
            if unavailable.is_some() {
                option = option.disabled(true).dim(0.7);
            } else {
                let id = id.to_owned();
                option = option
                    .focusable(true)
                    .on_press_tx(move |s: &mut State, tx| {
                        close_popover(s);
                        set_default(s, tx, "model", json!(id));
                    });
            }
            list = list.child(option);
        }
    }
    if s.models["private_models_hidden"] == true {
        list = list.child(note(k, s.tr("pickers.private_models")).px(10.0).py(6.0));
    }
    if s.models["more_count"].as_u64().unwrap_or(0) > 0 {
        list = list.child(
            Button::new(s.tr("common.show_more"))
                .variant(Variant::Ghost)
                .dispatch(request(
                    "_reirin/models/list",
                    json!({"session_id":s.active,"query":s.search.text.as_str()}),
                ))
                .build(k)
                .key("model-load-more")
                .self_start(),
        );
    }
    let mut body = col()
        .w_full()
        .min_h(0.0)
        .gap(6.0)
        .child(
            paper::search_field(k, s.search.focused, search_input(s, s.tr("models.search")))
                .key("model-search"),
        )
        .child(
            row()
                .key("model-provider-filter-scroll")
                .w_full()
                .min_w(0.0)
                .scroll_x()
                .child(filters),
        )
        .child(paper::hairline_h(k))
        .child(
            col()
                .key("model-list")
                .w_full()
                .max_h(MODEL_LIST_HEIGHT)
                .shrink()
                .min_h(0.0)
                .scroll(ScrollSpec {
                    stick_bottom: false,
                })
                .child(list),
        )
        .child(paper::hairline_h(k));
    if let Some(error) = s
        .fields
        .get(MODEL_SETTING_ERROR)
        .filter(|e| !e.text.is_empty())
    {
        body = body.child(
            text(error.text.clone())
                .key("model-error")
                .role("alert")
                .font(k.ty.small)
                .color(p.error)
                .w_full()
                .px(10.0)
                .wrap_anywhere(),
        );
    }
    // The scope note and Add provider share the footer, out of the filter row.
    body.child(
        row()
            .key("model-footer")
            .w_full()
            .gap(8.0)
            .py(2.0)
            .center_y()
            .child(
                scope_note(s, k, p, "models.scope_short")
                    .pb(0.0)
                    .grow(1.0)
                    .shrink()
                    .min_w(0.0),
            )
            .child(
                Button::new(s.tr("models.provider_add"))
                    .variant(Variant::Quiet)
                    .size(Size::Small)
                    .icon(&super::shell::PLUS)
                    .on_press_tx(|s: &mut State, tx| {
                        close_popover(s);
                        s.dispatch(Action::Surface("provider_add".into()), tx);
                    })
                    .build(k)
                    .key("provider-add"),
            ),
    )
}

/// What a default control changes, under it: the profile, so every session.
fn scope_note(s: &State, k: &Kit, p: Paper, key: &str) -> El {
    text(s.tr(key))
        .key("popover-scope")
        .font(k.ty.small)
        .color(p.muted)
        .w_full()
        .px(10.0)
        .pb(4.0)
        .wrap()
}

/// A radio row: a ring that fills with the accent when chosen, a label and its consequence.
fn radio_row(k: &Kit, p: Paper, key: String, label: &str, description: &str, checked: bool) -> El {
    let ring = el()
        .size(16.0, 16.0)
        .radius(8.0)
        .border(HAIRLINE, if checked { p.accent } else { p.border_strong })
        .fill(p.raised)
        .center()
        .children(checked.then(|| paper::status_dot(k, PillTone::Accent)))
        .a11y_hidden();
    paper::list_row(
        k,
        checked,
        row()
            .w_full()
            .gap(10.0)
            .center_y()
            .child(ring.mt(2.0))
            .child(
                col()
                    .grow(1.0)
                    .shrink()
                    .min_w(0.0)
                    .gap(2.0)
                    .child(text(label).font(k.ty.ui_medium).color(p.text).a11y_hidden())
                    .child(
                        text(description)
                            .font(k.ty.small)
                            .color(p.secondary)
                            .wrap()
                            .a11y_hidden(),
                    ),
            ),
    )
    .key(key)
    .role("radio")
    .label(label)
    .description(description)
    .checked(checked)
    .focusable(true)
}

/// The session's wire `permission_mode` as one of the daemon's option values.
pub(super) fn permission_value(mode: &str) -> &str {
    match mode {
        "full-access" => "full-access",
        "auto" => "auto",
        _ => "ask",
    }
}

pub(super) fn permission_label<'a>(s: &'a State, mode: &str) -> &'a str {
    s.tr(match permission_value(mode) {
        "full-access" => "composer.permission_full",
        "auto" => "composer.permission_auto",
        _ => "composer.permission_ask",
    })
}

/// Ask first, Auto-review and Full access as radio rows with their consequences. Full access
/// first asks for the profile's one-time acknowledgement
/// (`_reirin/permissions/acknowledge_full_access`). Shared by the composer popover, Settings
/// and the `/permissions` result.
pub(super) fn permission_modes(s: &State, k: &Kit) -> El {
    let p = theme::paper(k.dark);
    let config = &s.snapshot()["config"];
    let current = permission_value(config["permission_mode"].as_str().unwrap_or("ask"));
    let acknowledged = config["full_access_acknowledged"] == true;
    let mut group = col()
        .key("permission-modes")
        .role("radiogroup")
        .label(s.tr("surface.permissions"))
        .w_full()
        .gap(2.0);
    for (value, label, description) in [
        ("ask", "composer.permission_ask", "permissions.ask_hint"),
        ("auto", "composer.permission_auto", "permissions.auto_hint"),
        (
            "full-access",
            "composer.permission_full",
            "permissions.full_hint",
        ),
    ] {
        let key = format!("permission-mode-{value}");
        group = group.child(
            radio_row(k, p, key, s.tr(label), s.tr(description), current == value).on_press_tx(
                move |s: &mut State, tx| {
                    let acknowledged = s.snapshot()["config"]["full_access_acknowledged"] == true;
                    if value == "full-access" && !acknowledged {
                        s.selected
                            .insert(FULL_ACCESS_CONFIRM.into(), vec![value.into()]);
                    } else {
                        close_popover(s);
                        set_default(s, tx, "permission_mode", json!(value));
                    }
                },
            ),
        );
    }
    if s.selected.contains_key(FULL_ACCESS_CONFIRM) && !acknowledged && current != "full-access" {
        group = group.child(
            paper::inline_confirm(
                k,
                PillTone::Warning,
                text(s.tr("permissions.full_warning"))
                    .font(k.ty.ui)
                    .color(p.text)
                    .w_full()
                    .wrap(),
                Button::new(s.tr("permissions.full_confirm"))
                    .variant(Variant::Primary)
                    .size(Size::Small)
                    .key("full-access-confirm-yes")
                    .on_press_tx(|s: &mut State, tx| {
                        close_popover(s);
                        s.dispatch(
                            request("_reirin/permissions/acknowledge_full_access", json!({})),
                            tx,
                        );
                        set_default(s, tx, "permission_mode", json!("full-access"));
                    }),
                Button::new(s.tr("common.cancel"))
                    .variant(Variant::Quiet)
                    .size(Size::Small)
                    .key("full-access-confirm-no")
                    .on_press(|s: &mut State| {
                        s.selected.remove(FULL_ACCESS_CONFIRM);
                    }),
            )
            .key("full-access-confirm")
            .role("alert")
            .mt(4.0),
        );
    }
    group
}

/// Marks a `/permissions` request whose snapshot stays in place; the reply clears it.
pub(crate) const PERMISSIONS_IN_PLACE: &str = "permissions:in_place";

/// The `/permissions` result's technical details disclosure.
const PERMISSIONS_DETAILS: &str = "permissions:details";

/// The session's saved allow and deny rules, each revocable after the daemon's confirmation.
pub(super) fn saved_rules(s: &State, k: &Kit, rules: &Value) -> El {
    let p = theme::paper(k.dark);
    let mut list = col()
        .key("permission-rules")
        .role("list")
        .label(s.tr("permissions.rules"))
        .w_full();
    let items = rules.as_array().map_or(&[][..], Vec::as_slice);
    if items.is_empty() {
        return list.child(
            text(s.tr(if rules.is_null() {
                "common.loading"
            } else {
                "permissions.no_rules"
            }))
            .key("permission-rules-empty")
            .role("status")
            .font(k.ty.ui)
            .color(p.muted)
            .w_full()
            .py(10.0)
            .wrap(),
        );
    }
    for (index, saved) in items.iter().enumerate() {
        let Some(id) = saved["id"].as_u64() else {
            continue;
        };
        let allowed = saved["decision"] == "allow";
        if index != 0 {
            list = list.child(paper::hairline_h(k));
        }
        list = list.child(
            row()
                .key(format!("permission-rule-{id}"))
                .role("listitem")
                .w_full()
                .min_h(ROW_HEIGHT + 8.0)
                .gap(12.0)
                .center_y()
                .child(
                    text(s.tr(if allowed {
                        "permissions.allowed"
                    } else {
                        "permissions.denied"
                    }))
                    .font(k.ty.small_medium)
                    .color(if allowed { p.success } else { p.error })
                    .w(64.0),
                )
                .child(
                    text(saved["display_identity"].as_str().unwrap_or(""))
                        .font(k.ty.mono)
                        .color(p.text)
                        .grow(1.0)
                        .shrink()
                        .min_w(0.0)
                        .wrap_anywhere(),
                )
                .child(
                    Button::new(s.tr("interaction.revoke_rule"))
                        .variant(Variant::Quiet)
                        .size(Size::Small)
                        .on_press_tx(move |s: &mut State, tx| {
                            set(s, tx, PERMISSIONS_IN_PLACE, "1");
                            s.dispatch(Action::Command(format!("/permissions revoke {id}")), tx);
                        })
                        .build(k)
                        .key(format!("permission-revoke-{id}")),
                ),
        );
    }
    list
}

/// The session's effort, `default` when it defers to the model.
pub(super) fn current_effort(s: &State) -> &str {
    s.snapshot()["config"]["effort"]
        .as_str()
        .filter(|e| !e.is_empty())
        .unwrap_or("default")
}

/// The current model's declared reasoning efforts, without `default`.
pub(super) fn declared_efforts(s: &State) -> Vec<&str> {
    current_model(s)
        .and_then(|model| model["reasoning_efforts"].as_array())
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .filter(|effort| *effort != "default")
        .collect()
}

/// `default` and the current model's reasoning efforts as a vertical list of rows, the
/// current one checked: any number of levels in any language fits a column. Up and Down
/// move, Return or a press chooses and closes the popover holding it. Shared by the
/// composer's effort popover and Settings. Without declared efforts it states why.
pub(super) fn effort_options(s: &State, k: &Kit) -> El {
    let p = theme::paper(k.dark);
    let declared = declared_efforts(s);
    if declared.is_empty() {
        return text(s.tr("models.effort_unavailable"))
            .key("effort-unavailable")
            .font(k.ty.small)
            .color(p.muted)
            .w_full()
            .px(10.0)
            .py(4.0)
            .wrap();
    }
    let current = current_effort(s);
    let mut list = col()
        .key("effort-options")
        .role("listbox")
        .label(s.tr("models.effort"))
        .w_full()
        .gap(1.0)
        .focus_group();
    for effort in std::iter::once("default").chain(declared) {
        let selected = effort == current;
        let label = effort_label(s, effort);
        let mut content = row()
            .w_full()
            .gap(10.0)
            .center_y()
            .child(text(label).font(k.ty.ui).color(p.text).a11y_hidden());
        // `default` is whatever the model does unasked; the catalog does not name that level.
        let hint = (effort == "default").then(|| s.tr("models.effort_default_hint"));
        content = if let Some(hint) = hint {
            content.child(
                text(hint)
                    .font(k.ty.small)
                    .color(p.muted)
                    .grow(1.0)
                    .shrink()
                    .min_w(0.0)
                    .truncate()
                    .a11y_hidden(),
            )
        } else {
            content.child(el().grow(1.0))
        };
        if selected {
            content = content.child(icon(&glyphs::CHECK, 14.0).color(p.text).a11y_hidden());
        }
        let mut option = paper::list_row(k, selected, content)
            .key(format!("effort-{effort}"))
            .role("option")
            .label(label)
            .checked(selected)
            .focusable(true)
            .focus_selected(selected);
        if let Some(hint) = hint {
            option = option.description(hint);
        }
        let value = effort.to_owned();
        list = list.child(option.on_press_tx(move |s: &mut State, tx| {
            close_popover(s);
            set_default(s, tx, "effort", json!(value));
        }));
    }
    list
}

/// Fast mode as a switch. Unknown or unsupported capability disables it with the reason; a
/// saved Fast that the model no longer supports can still be turned off.
pub(super) fn fast_control(s: &State, k: &Kit) -> El {
    let p = theme::paper(k.dark);
    let on = s.snapshot()["config"]["fast_mode"] == true;
    let supported = current_model(s).and_then(|model| model["fast_supported"].as_bool());
    let reason = match supported {
        Some(true) => None,
        Some(false) => Some(s.tr("pickers.fast_unsupported")),
        None => Some(s.tr("pickers.fast_unknown")),
    };
    let mut body = row()
        .key("fast-control")
        .w_full()
        .gap(12.0)
        .center_y()
        .child(
            col()
                .grow(1.0)
                .shrink()
                .min_w(0.0)
                .gap(2.0)
                .child(
                    text(s.tr("models.fast"))
                        .font(k.ty.small_medium)
                        .color(p.secondary),
                )
                .child(
                    text(reason.unwrap_or(s.tr("models.fast_hint")))
                        .key("model-fast-capability")
                        .font(k.ty.small)
                        .color(p.muted)
                        .w_full()
                        .wrap(),
                ),
        );
    body = body.child(
        rune_kit::Switch::new(on)
            .label(s.tr("models.fast"))
            .hide_label()
            .disabled(reason.is_some() && !on)
            .on_toggle_tx(move |s: &mut State, tx| set_default(s, tx, "fast_mode", json!(!on)))
            .build(k)
            .key("model-fast-switch"),
    );
    body
}

/// The effort and Fast popover beside the model chip.
pub(super) fn effort_menu(s: &State, k: &Kit) -> El {
    let p = theme::paper(k.dark);
    col()
        .w_full()
        .gap(6.0)
        .child(
            paper::section_label(k, s.tr("models.effort"))
                .w_full()
                .px(10.0)
                .pt(4.0),
        )
        .child(effort_options(s, k))
        .child(paper::hairline_h(k))
        .child(fast_control(s, k).px(10.0).py(4.0))
        .child(paper::hairline_h(k))
        .child(scope_note(s, k, p, "models.scope"))
}

/// Protocols the daemon's provider form accepts, with what each is for.
const PROTOCOLS: [(&str, &str); 3] = [
    ("openai-chat-completions", "providers.protocol_chat"),
    ("openai-responses", "providers.protocol_responses"),
    ("anthropic-messages", "providers.protocol_anthropic"),
];
const AUTHS: [(&str, &str); 3] = [
    ("bearer", "providers.auth_bearer"),
    ("x-api-key", "providers.auth_header"),
    ("none", "providers.auth_none"),
];
/// Provider form field buffers and the daemon's per-field errors.
pub(crate) const FORM: &str = "provider:";
pub(crate) const FORM_ERROR: &str = "provider:error:";
/// `edit` while the form re-enters one provider's key; empty when it adds a provider.
const FORM_KEY_FOR: &str = "provider:key_for";

fn form_value<'a>(s: &'a State, name: &str) -> &'a str {
    field(s, &format!("{FORM}{name}"))
}

fn form_choice<'a>(s: &'a State, name: &str, fallback: &'a str) -> &'a str {
    Some(form_value(s, name))
        .filter(|v| !v.is_empty())
        .unwrap_or(fallback)
}

/// Clears every form buffer, wiping a typed key, and opens the form for `key_for` (or a new
/// provider when empty).
pub(crate) fn reset_provider_form(s: &mut State, key_for: &str) {
    s.fields.retain(|key, _| !key.starts_with(FORM));
    if !key_for.is_empty() {
        s.fields.insert(FORM_KEY_FOR.into(), TextEdit::new(key_for));
    }
}

/// Demo: the provider form holding the fields of a `_reirin/providers/add` request.
pub(crate) fn fill_provider_form(s: &mut State, params: &Value) {
    reset_provider_form(s, "");
    for (name, value) in params.as_object().into_iter().flatten() {
        if let Some(text) = value.as_str() {
            s.fields
                .insert(format!("{FORM}{name}"), TextEdit::new(text));
        }
    }
}

/// One labelled form field: the label above, the control, then the daemon's error for it.
fn form_row(s: &State, k: &Kit, p: Paper, name: &str, label: &str, control: El) -> El {
    let error = field(s, &format!("{FORM_ERROR}{name}"));
    let mut column = col()
        .key(format!("provider-field-{name}"))
        .w_full()
        .gap(4.0)
        .child(text(label).font(k.ty.small_medium).color(p.secondary))
        .child(control);
    if !error.is_empty() {
        column = column.child(
            text(error)
                .key(format!("provider-error-{name}"))
                .role("alert")
                .font(k.ty.small)
                .color(p.error)
                .w_full()
                .wrap(),
        );
    }
    column
}

fn form_input(s: &State, k: &Kit, name: &str, label: &str, placeholder: &str, secure: bool) -> El {
    let p = theme::paper(k.dark);
    let key = format!("{FORM}{name}");
    let blank = TextEdit::new("");
    let edit = s.fields.get(&key).unwrap_or(&blank);
    let invalid = !field(s, &format!("{FORM_ERROR}{name}")).is_empty();
    let mut input = TextInput::new(edit)
        .label(label)
        .placeholder(placeholder)
        .invalid(invalid)
        .width(None)
        .on_edit(move |s: &mut State| {
            s.fields
                .entry(key.clone())
                .or_insert_with(|| TextEdit::new(""))
        });
    if secure {
        input = input.secure();
    }
    let built = paper::text_field(k, edit.focused, input)
        .key(format!("provider-input-{name}"))
        .w_full();
    form_row(s, k, p, name, label, built)
}

fn form_segments(
    s: &State,
    k: &Kit,
    name: &str,
    label: &str,
    choices: &[(&str, &str)],
    current: &str,
) -> El {
    let p = theme::paper(k.dark);
    // Wrapping choices instead of segments: a narrow window never truncates a protocol name.
    let mut control = row()
        .key(format!("provider-input-{name}"))
        .role("radiogroup")
        .label(label)
        .w_full()
        .flex_wrap()
        .gaps(4.0, 4.0);
    for (value, key) in choices {
        let field_key = format!("{FORM}{name}");
        let key_name = format!("provider-{name}-{value}");
        let selected = *value == current;
        let value = (*value).to_owned();
        control = control.child(
            Button::new(s.tr(key))
                .variant(Variant::Quiet)
                .size(Size::Small)
                .selected(selected)
                .on_press_tx(move |s: &mut State, tx| set(s, tx, &field_key, value.clone()))
                .build(k)
                .key(key_name)
                .role("radio"),
        );
    }
    form_row(s, k, p, name, label, control)
}

/// One screen for a new provider, or for re-entering a configured provider's key. Every field
/// is validated by the daemon at once (`_reirin/providers/add`, `_reirin/providers/set_key`);
/// its errors return beside their fields and the typed values stay.
pub(super) fn provider_form(s: &State, k: &Kit) -> El {
    let p = theme::paper(k.dark);
    let key_for = field(s, FORM_KEY_FOR).to_owned();
    let editing = !key_for.is_empty();
    let protocol = form_choice(s, "protocol", "openai-chat-completions");
    let auth = form_choice(s, "auth", "bearer");
    let pending = s.in_flight.contains("_reirin/providers/add")
        || s.in_flight.contains("_reirin/providers/set_key");
    let mut form = col().key("provider-form").role("form").w_full().gap(16.0);
    if editing {
        form = form.child(
            text(trf(
                &s.locale,
                "providers.rekey_title",
                &[("provider", &key_for)],
            ))
            .font(k.ty.ui)
            .color(p.secondary)
            .w_full()
            .wrap(),
        );
    } else {
        form = form
            .child(form_input(
                s,
                k,
                "name",
                s.tr("providers.name"),
                s.tr("providers.name_placeholder"),
                false,
            ))
            .child(form_segments(
                s,
                k,
                "protocol",
                s.tr("providers.protocol"),
                &PROTOCOLS,
                protocol,
            ))
            .child(form_input(
                s,
                k,
                "base_url",
                s.tr("providers.base_url"),
                "https://api.example.com/v1",
                false,
            ))
            .child(form_segments(
                s,
                k,
                "auth",
                s.tr("providers.auth"),
                &AUTHS,
                auth,
            ));
    }
    if editing || auth != "none" {
        form = form.child(form_input(
            s,
            k,
            "api_key",
            s.tr("providers.api_key"),
            s.tr("providers.api_key_placeholder"),
            true,
        ));
    }
    form = form.child(
        text(s.tr("providers.key_note"))
            .key("provider-key-note")
            .font(k.ty.small)
            .color(p.muted)
            .w_full()
            .wrap(),
    );
    if !editing {
        form = form.child(
            text(s.tr("providers.discover_note"))
                .font(k.ty.small)
                .color(p.muted)
                .w_full()
                .wrap(),
        );
    }
    let message = field(s, &format!("{FORM_ERROR}message"));
    if !message.is_empty() {
        form = form.child(
            text(message)
                .key("provider-error-message")
                .role("alert")
                .font(k.ty.small)
                .color(p.error)
                .w_full()
                .wrap(),
        );
    }
    form.child(
        row()
            .gap(8.0)
            .child(
                Button::new(s.tr(if pending {
                    if editing {
                        "providers.saving"
                    } else {
                        "providers.discovering"
                    }
                } else {
                    "common.save"
                }))
                .variant(Variant::Primary)
                .disabled(pending)
                .on_press_tx(submit_provider_form)
                .build(k)
                .key("provider-save"),
            )
            .child(
                Button::new(s.tr("common.cancel"))
                    .variant(Variant::Quiet)
                    .on_press(|s: &mut State| {
                        reset_provider_form(s, "");
                        super::settings::close_provider_form(s);
                    })
                    .build(k)
                    .key("provider-cancel"),
            ),
    )
}

fn submit_provider_form(s: &mut State, tx: &mut Tx) {
    s.fields.retain(|key, _| !key.starts_with(FORM_ERROR));
    let key_for = field(s, FORM_KEY_FOR).to_owned();
    if !key_for.is_empty() {
        let params =
            json!({"session_id": s.active, "id": key_for, "api_key": form_value(s, "api_key")});
        s.dispatch(request("_reirin/providers/set_key", params), tx);
        return;
    }
    let auth = form_choice(s, "auth", "bearer");
    let mut params = json!({
        "session_id": s.active,
        "name": form_value(s, "name").trim(),
        "protocol": form_choice(s, "protocol", "openai-chat-completions"),
        "base_url": form_value(s, "base_url").trim(),
        "auth": auth,
    });
    if auth != "none" {
        params["api_key"] = json!(form_value(s, "api_key"));
    }
    s.dispatch(request("_reirin/providers/add", params), tx);
}

/// The Models surface (session menu → Models): the same list as the composer's popover.
pub fn model(s: &State, k: &Kit) -> El {
    panel(s, k, "model-picker", s.tr("models.title")).child(
        col()
            .w_full()
            .max_w(POPOVER_WIDTH + 120.0)
            .grow(1.0)
            .min_h(0.0)
            .child(model_menu(s, k)),
    )
}

/// Which entry's restore is asking for confirmation: `tree-restore:{id}` in `State::expanded`.
pub(crate) const TREE_RESTORE: &str = "tree-restore:";
/// Whether the entry ids, checkpoints and backups show.
const TREE_ADVANCED: &str = "tree-advanced";

/// Branch history: the session's turns as a timeline, the current branch first, other
/// branches indented under the turn they left from. An entry opens to Continue from here,
/// Fork here, Restore files and its label. Restore first says what it undoes; the daemon then
/// asks for the typed RESTORE in its own interaction card. Ids, checkpoints and backups stay
/// under Advanced.
pub fn tree(s: &State, k: &Kit) -> El {
    let p = theme::paper(k.dark);
    let snapshot = data(s);
    let entries = snapshot["entries"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or(&[]);
    let by_id: BTreeMap<u64, &Value> = entries
        .iter()
        .filter_map(|v| Some((v["id"].as_u64()?, v)))
        .collect();
    let mut selected_path = HashSet::new();
    let mut cursor = snapshot["selected"].as_u64();
    while let Some(id) = cursor {
        if !selected_path.insert(id) {
            break;
        }
        cursor = by_id
            .get(&id)
            .and_then(|v| v["parent_id"].as_u64())
            .filter(|parent| *parent != id);
    }
    let mut children: BTreeMap<u64, Vec<u64>> = BTreeMap::new();
    let mut roots = Vec::new();
    for (&id, entry) in &by_id {
        let parent = entry["parent_id"].as_u64().unwrap_or(id);
        if parent == id || !by_id.contains_key(&parent) {
            roots.push(id);
        } else {
            children.entry(parent).or_default().push(id);
        }
    }
    // The current branch continues straight down; a branch that left it is indented below.
    for branches in children.values_mut() {
        branches.sort_by_key(|id| !selected_path.contains(id));
    }
    let mut ordered = Vec::with_capacity(entries.len());
    let mut visited = HashSet::new();
    let mut pending: Vec<_> = roots.into_iter().rev().map(|id| (id, 0usize)).collect();
    while let Some((id, depth)) = pending.pop() {
        if !visited.insert(id) {
            continue;
        }
        ordered.push((id, depth));
        if let Some(branches) = children.get(&id) {
            pending.extend(
                branches
                    .iter()
                    .enumerate()
                    .rev()
                    .map(|(i, id)| (*id, if i == 0 { depth } else { depth + 1 })),
            );
        }
    }
    // Preserve malformed or future cyclic topology as visible data rather than dropping nodes.
    ordered.extend(
        by_id
            .keys()
            .filter(|id| !visited.contains(*id))
            .map(|id| (*id, 0)),
    );
    let advanced = s.expanded.contains(TREE_ADVANCED);
    let query = s.search.text.trim().to_lowercase();
    let mut list = col().gap(0.0).role("tree").label(s.tr("tree.title"));
    let mut shown = 0;
    for (id, depth) in ordered {
        let entry = by_id[&id];
        let entry_text = entry["text"].as_str().unwrap_or("");
        let label = entry["label"].as_str().filter(|l| !l.is_empty());
        let at = entry["timestamp_ms"].as_i64().unwrap_or(0);
        let kind = match entry["kind"].as_str().unwrap_or("") {
            "user" => s.tr("tree.kind_user"),
            "assistant" => s.tr("tree.kind_assistant"),
            other => other,
        };
        // `selected` on an entry marks the whole selected path; only the snapshot's own
        // `selected` is where the conversation is now.
        let current = snapshot["selected"].as_u64() == Some(id);
        let on_path = selected_path.contains(&id);
        if !matches(&query, &[entry_text, label.unwrap_or(""), kind]) {
            continue;
        }
        shown += 1;
        let id_text = id.to_string();
        let open = field(s, TREE_DETAILS) == id_text;
        let when = crate::views::sidebar::ago(s, at);
        let mut meta = row()
            .gap(8.0)
            .center_y()
            .child(text(kind).font(k.ty.small_medium).color(p.secondary))
            .child(text(when).font(k.ty.small).color(p.muted));
        if let Some(label) = label {
            meta = meta.child(paper::pill(k, PillTone::Neutral, label));
        }
        if current {
            meta = meta.child(paper::pill(k, PillTone::Accent, s.tr("tree.current")));
        }
        if advanced {
            meta = meta.child(
                text(format!("#{id}"))
                    .font(theme::code(11.0))
                    .color(p.muted),
            );
        }
        let summary = text(if entry_text.is_empty() {
            s.tr("tree.no_text")
        } else {
            entry_text
        })
        .font(k.ty.ui.lh(20.0))
        .color(if on_path { p.text } else { p.secondary })
        .w_full()
        .max_lines(if open { 12 } else { 2 });
        // The rail: a dot per entry, filled on the current branch.
        let dot = if on_path {
            paper::status_dot(k, PillTone::Accent)
        } else {
            el().size(6.0, 6.0)
                .radius(3.0)
                .fill(p.surface)
                .border(HAIRLINE, p.border_strong)
        };
        let rail = col()
            .w(16.0)
            .items_center()
            .child(paper::hairline_v(k).h(10.0))
            .child(dot)
            .child(paper::hairline_v(k).h(0.0).grow(1.0))
            .a11y_hidden();
        let head = paper::list_row(
            k,
            false,
            row().w_full().gap(8.0).items_stretch().child(rail).child(
                col()
                    .grow(1.0)
                    .shrink()
                    .min_w(0.0)
                    .py(8.0)
                    .gap(2.0)
                    .child(meta)
                    .child(summary),
            ),
        )
        .key(format!("tree-details-{id}"))
        .role("button")
        .label(format!("{kind}: {entry_text}"))
        .expanded(open)
        .help(crate::views::sidebar::absolute(s, at))
        .focusable(true)
        .on_press_tx(move |s: &mut State, tx| {
            set(
                s,
                tx,
                TREE_DETAILS,
                if open { "" } else { id_text.as_str() },
            )
        });
        let mut item = col()
            .key(format!("tree-entry-{id}"))
            .role("treeitem")
            .label(entry_text)
            .expanded(open)
            .w_full()
            .pl(depth.min(6) as f32 * 20.0)
            .child(head);
        if open {
            item = item.child(tree_actions(s, k, p, &selected_path, &by_id, id, entry));
        }
        list = list.child(item);
    }
    if shown == 0 {
        list = list.child(note(
            k,
            s.tr(if query.is_empty() {
                "tree.empty"
            } else {
                "settings.no_results"
            }),
        ));
    }
    list = list.child(
        row().pt(16.0).child(
            Button::new(s.tr("settings.advanced"))
                .variant(Variant::Quiet)
                .size(Size::Small)
                .on_press(|s: &mut State| {
                    if !s.expanded.remove(TREE_ADVANCED) {
                        s.expanded.insert(TREE_ADVANCED.into());
                    }
                })
                .build(k)
                .expanded(advanced)
                .key("tree-advanced"),
        ),
    );
    if advanced {
        list = list.child(tree_advanced(s, k, p, snapshot, &by_id));
    }
    panel(s, k, "session-tree", s.tr("session.branch_history"))
        .child(
            paper::search_field(
                k,
                s.search.focused,
                search_input(s, s.tr("common.search"))
                    .on_change(|_: &mut State, tx| tx.scroll_to_instant("tree-scroll", 0.0, 0.0)),
            )
            .key("tree-search"),
        )
        .child(scroll(list, "tree-scroll"))
}

/// An opened entry's actions, with Restore's impact asked about in place.
fn tree_actions(
    s: &State,
    k: &Kit,
    p: Paper,
    selected_path: &HashSet<u64>,
    by_id: &BTreeMap<u64, &Value>,
    id: u64,
    entry: &Value,
) -> El {
    let checkpoint = entry["checkpoint"]
        .as_str()
        .or_else(|| entry["before_checkpoint"].as_str());
    let label = entry["label"].as_str().unwrap_or("");
    let restore_key = format!("{TREE_RESTORE}{id}");
    let mut details = col().w_full().pl(24.0).pr(10.0).pb(12.0).gap(10.0);
    if s.expanded.contains(&restore_key) {
        // What restoring undoes: the replies on this branch whose file changes come after the
        // checkpoint. A checkpoint taken before an entry undoes that entry's reply too.
        let at = entry["timestamp_ms"].as_i64().unwrap_or(0);
        let after = entry["checkpoint"].is_string();
        let undone = selected_path
            .iter()
            .filter(|other| !(after && **other == id))
            .filter_map(|other| by_id.get(other))
            .filter(|v| v["kind"] != "user" && v["timestamp_ms"].as_i64().unwrap_or(0) >= at)
            .count();
        let impact = if undone == 0 {
            s.tr("tree.restore_impact_none").to_owned()
        } else {
            trf(
                &s.locale,
                "tree.restore_impact",
                &[("count", &undone.to_string())],
            )
        };
        let no_key = restore_key.clone();
        let yes_key = restore_key.clone();
        return details.child(
            paper::inline_confirm(
                k,
                PillTone::Danger,
                col()
                    .w_full()
                    .gap(4.0)
                    .child(
                        text(s.tr("tree.restore_title"))
                            .font(k.ty.ui_medium)
                            .color(p.text)
                            .wrap(),
                    )
                    .child(
                        text(impact)
                            .font(k.ty.ui.lh(20.0))
                            .color(p.secondary)
                            .wrap(),
                    )
                    .child(
                        text(s.tr("tree.restore_detail"))
                            .font(k.ty.small)
                            .color(p.muted)
                            .wrap(),
                    ),
                Button::new(s.tr("tree.restore"))
                    .variant(Variant::Destructive)
                    .size(Size::Small)
                    .key(format!("tree-restore-yes-{id}"))
                    .on_press_tx(move |s: &mut State, tx| {
                        s.expanded.remove(&yes_key);
                        s.dispatch(
                            request(
                                "_reirin/session/tree_action",
                                json!({"session_id":s.active,"action":"restore","entry_id":id}),
                            ),
                            tx,
                        );
                        // The daemon's typed confirmation waits above the composer.
                        s.dispatch(Action::Surface("transcript".into()), tx);
                    }),
                Button::new(s.tr("common.cancel"))
                    .variant(Variant::Ghost)
                    .size(Size::Small)
                    .key(format!("tree-restore-no-{id}"))
                    .on_press(move |s: &mut State| {
                        s.expanded.remove(&no_key);
                    }),
            )
            .key(format!("tree-restore-confirm-{id}"))
            .role("group")
            .label(s.tr("tree.restore_title")),
        );
    }
    let mut actions = row()
        .flex_wrap()
        .gaps(4.0, 8.0)
        .child(
            Button::new(s.tr("tree.select"))
                .variant(Variant::Ghost)
                .dispatch(request(
                    "_reirin/session/tree_action",
                    json!({"session_id":s.active,"action":"select","entry_id":id}),
                ))
                .build(k)
                .key(format!("tree-select-{id}")),
        )
        .child(
            Button::new(s.tr("session.fork_here"))
                .variant(Variant::Ghost)
                .dispatch(request(
                    "_reirin/session/fork",
                    json!({"session_id":s.active,"entry_id":id}),
                ))
                .build(k)
                .key(format!("tree-fork-{id}")),
        );
    if checkpoint.is_some() {
        actions = actions.child(
            Button::new(s.tr("tree.restore_files"))
                .variant(Variant::Ghost)
                .on_press(move |s: &mut State| {
                    s.expanded.insert(restore_key.clone());
                })
                .build(k)
                .key(format!("tree-restore-{id}")),
        );
    }
    let label_key = format!("tree.label.{id}");
    let label_field = label_key.clone();
    let mut labels = row()
        .w_full()
        .gap(8.0)
        .center_y()
        .child(
            input(s, k, &label_key, s.tr("tree.label_placeholder"), label)
                .w(0.0)
                .grow(1.0)
                .min_w(0.0)
                .shrink(),
        )
        .child(
            Button::new(s.tr("tree.add_label"))
                .variant(Variant::Ghost).size(Size::Small)
                .on_press_tx(move |s: &mut State, tx| {
                    let label = field(s, &label_field).trim();
                    if !label.is_empty() {
                        s.dispatch(
                            request(
                                "_reirin/session/tree_action",
                                json!({"session_id":s.active,"action":"label","entry_id":id,"text":label}),
                            ),
                            tx,
                        );
                    }
                })
                .build(k)
                .key(format!("tree-label-{id}")),
        );
    if !label.is_empty() {
        labels = labels.child(
            Button::new(s.tr("tree.unlabel"))
                .variant(Variant::Quiet)
                .size(Size::Small)
                .on_press_tx(move |s: &mut State, tx| {
                    s.dispatch(
                        request(
                            "_reirin/session/tree_action",
                            json!({"session_id":s.active,"action":"unlabel","entry_id":id}),
                        ),
                        tx,
                    )
                })
                .build(k)
                .key(format!("tree-unlabel-{id}")),
        );
    }
    details = details.child(actions).child(labels);
    details
}

/// Entry ids, workspace checkpoints and restore backups with Recover.
fn tree_advanced(
    s: &State,
    k: &Kit,
    p: Paper,
    snapshot: &Value,
    by_id: &BTreeMap<u64, &Value>,
) -> El {
    let mono = |value: String| {
        text(value)
            .font(theme::code(11.5))
            .color(p.secondary)
            .wrap_anywhere()
            .selectable(true)
    };
    let mut body = col().key("tree-advanced-body").w_full().pt(8.0).gap(4.0);
    if let Some(root) = snapshot["root_checkpoint"].as_str() {
        body = body.child(mono(format!("{}: {root}", s.tr("tree.checkpoint"))));
    }
    for (id, entry) in by_id {
        if let Some(checkpoint) = entry["checkpoint"]
            .as_str()
            .or_else(|| entry["before_checkpoint"].as_str())
        {
            body = body.child(mono(format!("#{id}  {checkpoint}")));
        }
    }
    let backups: Vec<&Value> = snapshot["backups"]
        .as_array()
        .into_iter()
        .flatten()
        .collect();
    if !backups.is_empty() {
        body = body.child(group_label(k, s.tr("tree.backups")).px(0.0).pt(12.0));
    }
    for (index, backup) in backups.into_iter().enumerate() {
        let id = backup["backup_id"].as_str().unwrap_or("");
        let state = match backup["state"].as_str() {
            Some("incomplete") => s.tr("tree.backup_incomplete"),
            Some("completed") => s.tr("tree.backup_completed"),
            Some("recovered") => s.tr("tree.backup_recovered"),
            _ => s.tr("usage.unknown"),
        };
        let title = backup["journal_name"].as_str().unwrap_or(id);
        let recovery = backup["recovered_by"]
            .as_str()
            .map(|recovery| trf(&s.locale, "tree.recovered_by", &[("backup", recovery)]));
        let description = recovery.as_deref().unwrap_or(id);
        body = body.child(
            row()
                .key(format!("tree-backup-{index}-{id}"))
                .center_y()
                .gap(4.0)
                .child(
                    palette_row(k, title, description, state, false)
                        .w(0.0)
                        .grow(1.0)
                        .shrink(),
                )
                .child(
                    Button::new(s.tr("tree.recover"))
                        .variant(Variant::Ghost)
                        .dispatch(request(
                            "_reirin/session/tree_action",
                            json!({"session_id":s.active,"action":"recover","backup_id":id}),
                        ))
                        .build(k)
                        .key(format!("tree-recover-{index}-{id}")),
                ),
        );
    }
    body
}

/// The folder field of the remote Add form.
const FOLDER_PATH: &str = "folders:path";
/// The folder whose removal asks for confirmation.
const FOLDER_CONFIRM: &str = "folders:confirm";

fn change_folder(s: &mut State, tx: &mut Tx, method: &str, path: &str) {
    s.fields.remove(FOLDER_ERROR);
    s.selected
        .insert(FOLDER_PENDING.into(), vec![path.to_owned()]);
    s.dispatch(
        request(method, json!({ "session_id": s.active, "path": path })),
        tx,
    );
}

/// The active session's folders: its workspace, then the extra folders it may also read and
/// write. Changes go through the typed `_reirin/workspace/*` methods; the daemon refuses them
/// while a turn runs, and that reason shows above the list.
pub fn folders(s: &State, k: &Kit) -> El {
    let p = theme::paper(k.dark);
    let snapshot = data(s);
    let mut body = panel(s, k, "folders", s.tr("folders.title"));
    let mut content = col().w_full().gap(8.0);
    content = content.child(
        text(s.tr("folders.intro"))
            .font(k.ty.ui.lh(20.0))
            .color(p.secondary)
            .wrap(),
    );
    if let Some(error) = s.fields.get(FOLDER_ERROR) {
        content = content.child(
            row()
                .key("folders-error")
                .role("alert")
                .label(error.text.as_str())
                .w_full()
                .gap(8.0)
                .center_y()
                .child(
                    text(error.text.clone())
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
                        .size(Size::Small)
                        .label(s.tr("common.dismiss"))
                        .on_press(|s: &mut State| {
                            s.fields.remove(FOLDER_ERROR);
                        })
                        .build(k)
                        .key("folders-error-dismiss"),
                ),
        );
    }
    let pending = s
        .selected
        .get(FOLDER_PENDING)
        .and_then(|v| v.first())
        .map(String::as_str);
    let folder_row = |key: String, path: &str, label: Option<&str>| {
        let (name, parent) = crate::interactions::split_path(path);
        let mut copy = col().grow(1.0).shrink().min_w(0.0).gap(1.0).child(
            row()
                .gap(8.0)
                .center_y()
                .child(
                    text(name.to_owned())
                        .font(k.ty.ui_medium)
                        .color(p.text)
                        .truncate(),
                )
                .children(label.map(|label| paper::pill(k, PillTone::Neutral, label))),
        );
        if !parent.is_empty() {
            copy = copy.child(
                text(parent.to_owned())
                    .font(theme::code(11.5))
                    .color(p.muted)
                    .truncate_head(),
            );
        }
        row()
            .key(key)
            .role("listitem")
            .label(path.to_owned())
            .help(path.to_owned())
            .w_full()
            .min_h(44.0)
            .px(10.0)
            .gap(10.0)
            .center_y()
            .child(icon(&glyphs::FOLDER, 16.0).color(p.muted).a11y_hidden())
            .child(copy)
    };
    let workspace = snapshot["primary_directory"]
        .as_str()
        .or_else(|| s.snapshot()["session"]["workspace_root"].as_str())
        .unwrap_or("");
    content = content
        .child(paper::section_label(k, s.tr("folders.workspace")).pt(12.0))
        .child(
            paper::card(
                k,
                CardTone::Surface,
                folder_row(
                    "folders-workspace".into(),
                    workspace,
                    Some(s.tr("workspace.primary")),
                ),
            )
            .role("list")
            .label(s.tr("folders.workspace"))
            .w_full(),
        );
    let mut list = col().w_full();
    let folders: Vec<&Value> = snapshot["additional_directories"]
        .as_array()
        .into_iter()
        .flatten()
        .collect();
    if folders.is_empty() {
        list = list.child(
            text(s.tr("workspace.none"))
                .font(k.ty.ui)
                .color(p.muted)
                .px(10.0)
                .py(12.0)
                .key("folders-none"),
        );
    }
    for (index, folder) in folders.into_iter().enumerate() {
        let path = folder["path"].as_str().unwrap_or("").to_owned();
        let available = folder["available"].as_bool().unwrap_or(true);
        let line = folder_row(
            format!("folder-{index}"),
            &path,
            (!available).then(|| s.tr("folders.unavailable")),
        );
        if index > 0 {
            list = list.child(paper::hairline_h(k));
        }
        let confirming = s.selected.get(FOLDER_CONFIRM).and_then(|v| v.first()) == Some(&path);
        let line = if pending == Some(path.as_str()) {
            line.opacity(0.6).child(
                text(s.tr("sidebar.saving"))
                    .font(k.ty.small)
                    .color(p.muted)
                    .role("status"),
            )
        } else if confirming {
            let target = path.clone();
            col().w_full().child(line).child(
                paper::inline_confirm(
                    k,
                    PillTone::Danger,
                    text(s.tr("folders.remove_confirm"))
                        .font(k.ty.small)
                        .color(p.secondary)
                        .wrap(),
                    Button::new(s.tr("workspace.remove"))
                        .variant(Variant::Destructive)
                        .size(Size::Small)
                        .key(format!("folder-remove-yes-{index}"))
                        .on_press_tx(move |s: &mut State, tx| {
                            s.selected.remove(FOLDER_CONFIRM);
                            change_folder(s, tx, "_reirin/workspace/remove_folder", &target);
                        }),
                    Button::new(s.tr("common.cancel"))
                        .variant(Variant::Ghost)
                        .size(Size::Small)
                        .key(format!("folder-remove-no-{index}"))
                        .on_press(|s: &mut State| {
                            s.selected.remove(FOLDER_CONFIRM);
                        }),
                )
                .mx(10.0)
                .mb(8.0),
            )
        } else {
            let target = path.clone();
            line.child(
                Button::new(s.tr("workspace.remove"))
                    .variant(Variant::Quiet)
                    .size(Size::Small)
                    .disabled(pending.is_some())
                    .on_press(move |s: &mut State| {
                        s.selected
                            .insert(FOLDER_CONFIRM.into(), vec![target.clone()]);
                    })
                    .build(k)
                    .key(format!("folder-remove-{index}")),
            )
        };
        list = list.child(line);
    }
    content = content
        .child(paper::section_label(k, s.tr("folders.additional")).pt(12.0))
        .child(
            paper::card(k, CardTone::Surface, list)
                .key("folders-list")
                .role("list")
                .label(s.tr("folders.additional"))
                .w_full(),
        );
    let add = if crate::interactions::remote_window() {
        row()
            .w_full()
            .gap(8.0)
            .center_y()
            .child(
                input(s, k, FOLDER_PATH, s.tr("workspace.add_placeholder"), "")
                    .w(0.0)
                    .grow(1.0)
                    .min_w(0.0)
                    .shrink(),
            )
            .child(
                Button::new(s.tr("folders.add"))
                    .variant(Variant::Ghost)
                    .disabled(pending.is_some() || field(s, FOLDER_PATH).trim().is_empty())
                    .on_press_tx(|s: &mut State, tx| {
                        let path = field(s, FOLDER_PATH).trim().to_owned();
                        s.fields.remove(FOLDER_PATH);
                        change_folder(s, tx, "_reirin/workspace/add_folder", &path);
                    })
                    .build(k)
                    .key("folders-add"),
            )
    } else {
        row().w_full().child(
            Button::new(s.tr("folders.add_local"))
                .variant(Variant::Ghost)
                .disabled(pending.is_some())
                .on_press_tx(|_: &mut State, tx| {
                    tx.open_folder(
                        rune::FileDialogOptions::default(),
                        |s: &mut State, result, tx: &mut Tx| match result {
                            Ok(Some(folder)) => change_folder(
                                s,
                                tx,
                                "_reirin/workspace/add_folder",
                                &folder.to_string_lossy(),
                            ),
                            Ok(None) => {}
                            Err(error) => {
                                s.fields.insert(FOLDER_ERROR.into(), TextEdit::new(error.0));
                            }
                        },
                    )
                })
                .build(k)
                .key("folders-add"),
        )
    };
    content = content.child(add.pt(4.0));
    body = body.child(scroll(content.max_w(640.0), "folders-scroll"));
    body
}

/// Command text is dismissible, snapshots are semantic tables, never a JSON wall.
/// Unknown snapshot fields remain readable for forward-compatible plugin results.
pub fn output(s: &State, k: &Kit) -> El {
    let invoked = field(s, "ui.command")
        .split_whitespace()
        .next()
        .unwrap_or("")
        .trim_start_matches('/');
    let kind = s.view_data["snapshot_type"].as_str().unwrap_or_else(|| {
        let snapshot_kind = data(s)["kind"].as_str().unwrap_or("");
        if matches!(snapshot_kind, "text" | "") {
            if s.surface == "output" {
                invoked
            } else {
                s.surface.as_str()
            }
        } else {
            snapshot_kind
        }
    });
    let key = match kind {
        "usage" => Some("surface.usage"),
        "status" => Some("surface.status"),
        "permissions" => Some("surface.permissions"),
        "allowlist" => Some("surface.allowlist"),
        "workspace" => Some("workspace.title"),
        "computer" | "computer_status" | "computer_machines" => Some("surface.computer"),
        "version" => Some("surface.version"),
        "alias" | "aliases" => Some("surface.alias"),
        "trace" => Some("surface.trace"),
        "review" => Some("surface.review"),
        "login" => Some("surface.login"),
        _ => None,
    };
    // Otherwise the registry's description of what ran, never its slash name.
    let command_title = super::palette::command_title(s, invoked);
    let title = key
        .map(|key| s.tr(key))
        .or(command_title.as_deref())
        .unwrap_or_else(|| s.tr("commands.title"));
    let body = panel(s, k, "command-output", title);
    let snapshot = data(s);
    let mut content = col().gap(14.0);
    if let Some(notice) = s.view_data["client_notice"].as_str() {
        content = content.child(
            note(k, notice)
                .key("command-client-notice")
                .role("status")
                .label(notice),
        );
    }
    match kind {
        "permissions" => {
            let p = theme::paper(k.dark);
            let open = s.expanded.contains(PERMISSIONS_DETAILS);
            content = content
                .child(permission_modes(s, k).max_w(520.0))
                .child(paper::section_label(k, s.tr("permissions.rules")).pt(12.0))
                .child(
                    text(s.tr("permissions.rules_hint"))
                        .font(k.ty.small)
                        .color(p.muted)
                        .w_full()
                        .wrap(),
                )
                .child(saved_rules(s, k, &snapshot["saved_rules"]))
                .child(
                    row()
                        .gap(4.0)
                        .center_y()
                        .child(
                            text(s.tr("permissions.details"))
                                .font(k.ty.small_medium)
                                .color(p.secondary),
                        )
                        .child(
                            disclosure(s, k, "permissions-details".into(), open).on_press(
                                |s: &mut State| {
                                    if !s.expanded.remove(PERMISSIONS_DETAILS) {
                                        s.expanded.insert(PERMISSIONS_DETAILS.into());
                                    }
                                },
                            ),
                        ),
                );
            if open {
                content = content.child(value_table(s, k, snapshot, "snapshot"));
            }
            return body.child(scroll(
                content.max_w(READING_WIDTH),
                "command-output-scroll",
            ));
        }
        "allowlist" => {
            for rule in snapshot["saved_rules"].as_array().into_iter().flatten() {
                if let Some(id) = rule["id"].as_u64() {
                    content = content.child(
                        row()
                            .gap(8.0)
                            .child(
                                note(k, rule["display_identity"].as_str().unwrap_or("")).grow(1.0),
                            )
                            .child(
                                Button::new(s.tr("interaction.revoke_rule"))
                                    .variant(Variant::Ghost)
                                    .dispatch(Action::Command(format!("/permissions revoke {id}")))
                                    .build(k)
                                    .key(format!("permissions-revoke-{id}")),
                            ),
                    );
                }
            }
        }
        _ => {}
    }
    if matches!(kind, "usage" | "status" | "workspace") && snapshot.is_object() {
        content = content.child(value_table(s, k, snapshot, "snapshot"));
    } else if let Some(value) = s.view_data["text"].as_str() {
        if matches!(kind, "alias" | "aliases") {
            let rows: Vec<Value> = value
                .lines()
                .map(|line| {
                    let (alias, command) = line.split_once('→').unwrap_or((line, ""));
                    json!({"alias":alias.trim(),"command":command.trim()})
                })
                .collect();
            content = content.child(value_table(s, k, &Value::Array(rows), "alias-table"));
        } else if matches!(kind, "plan") {
            content = content.child(
                Markdown::new(value)
                    .style(theme::markdown(k).body_font(k.ty.body))
                    .selectable(true)
                    .build(k)
                    .key("command-output-text")
                    .w_full(),
            );
        } else {
            content = content.child(
                text(value)
                    .key("command-output-text")
                    .font(rune::TextStyle::new(14.0, 400.0).lh(22.0))
                    .color(k.c.text_base)
                    .w_full()
                    .wrap_anywhere()
                    .selectable(true),
            );
        }
    } else {
        content = content.child(value_table(s, k, snapshot, "snapshot"));
    }
    body.child(scroll(content, "command-output-scroll"))
}
fn value_table(s: &State, k: &Kit, value: &Value, path: &str) -> El {
    match value {
        Value::Object(object) => {
            let mut table = col()
                .key(path)
                .role("table")
                .label(s.tr("pickers.details"))
                .w_full();
            let fields = object.keys().filter(|name| {
                !matches!(name.as_str(), "kind" | "schema_version")
                    && !super::inspector::USAGE_LABEL_FIELDS
                        .iter()
                        .any(|(raw, label)| name.as_str() == *label && object.contains_key(*raw))
            });
            let mut count = 0;
            for name in fields {
                let value = super::inspector::usage_display_value(value, name);
                if count != 0 {
                    table = table.child(divider(k));
                }
                count += 1;
                let key = format!("{path}.{name}");
                let complex = value.is_object()
                    || value.as_array().is_some_and(|items| {
                        items.iter().any(|item| item.is_object() || item.is_array())
                    });
                let label = text(field_label(s, name))
                    .font(k.ty.text_small_medium)
                    .color(if complex {
                        k.c.text_base
                    } else {
                        k.c.text_muted
                    })
                    .role("rowheader")
                    .wrap_anywhere();
                let content = value_table(s, k, value, &key);
                let line = if complex {
                    col()
                        .gap(4.0)
                        .child(label.w_full())
                        .child(col().role("cell").child(content))
                } else {
                    row()
                        .gap(16.0)
                        .items_start()
                        .child(label.w(160.0).shrink().min_w(80.0))
                        .child(
                            col()
                                .w(0.0)
                                .min_w(0.0)
                                .grow(1.0)
                                .shrink()
                                .role("cell")
                                .child(content),
                        )
                };
                table = table.child(line.key(format!("{key}-row")).role("row").w_full().py(7.0));
            }
            if count == 0 {
                table = table.child(note(k, s.tr("surface.empty")));
            }
            table
        }
        Value::Array(items) => {
            if !items.is_empty() && items.iter().all(Value::is_object) {
                return object_rows(s, k, items, path);
            }
            let mut list = col()
                .key(path)
                .role("list")
                .label(s.tr("pickers.details"))
                .w_full()
                .gap(6.0);
            if items.is_empty() {
                list = list.child(note(k, s.tr("surface.empty")));
            }
            for (index, item) in items.iter().enumerate() {
                list = list
                    .child(value_table(s, k, item, &format!("{path}.{index}")).role("listitem"));
            }
            list
        }
        _ => {
            let display = match value {
                Value::Null => s.tr("usage.unknown").to_owned(),
                Value::Bool(v) => s.tr(if *v { "common.yes" } else { "common.no" }).to_owned(),
                Value::String(v) => v.clone(),
                // Epoch milliseconds read as the host's UTC wall time.
                Value::Number(ms) if path.ends_with("_ms") => ms
                    .as_i64()
                    .and_then(super::inspector::chrono_time)
                    .unwrap_or_else(|| value.to_string()),
                _ => value.to_string(),
            };
            text(display)
                .key(path)
                .font(k.ty.body)
                .color(k.c.text_base)
                .w_full()
                .wrap_anywhere()
                .selectable(true)
        }
    }
}
fn object_rows(s: &State, k: &Kit, items: &[Value], path: &str) -> El {
    let columns: BTreeSet<&str> = items
        .iter()
        .filter_map(Value::as_object)
        .flat_map(|object| object.keys().map(String::as_str))
        .filter(|name| !matches!(*name, "kind" | "schema_version"))
        .collect();
    if columns.len() > 4
        || items.iter().any(|item| {
            item.as_object()
                .is_some_and(|fields| fields.values().any(|v| v.is_array() || v.is_object()))
        })
    {
        let mut list = col()
            .key(path)
            .role("list")
            .label(s.tr("pickers.details"))
            .gap(8.0)
            .w_full();
        for (index, item) in items.iter().enumerate() {
            if index != 0 {
                list = list.child(divider(k));
            }
            list = list.child(col().role("listitem").child(value_table(
                s,
                k,
                item,
                &format!("{path}.{index}"),
            )));
        }
        return list;
    }
    let mut header = row().role("row").gap(12.0);
    for name in &columns {
        header = header.child(
            text(field_label(s, name))
                .font(k.ty.ui_medium)
                .color(k.c.text_muted)
                .role("columnheader")
                .w(150.0)
                .min_w(150.0)
                .py(7.0)
                .wrap_anywhere(),
        );
    }
    let mut table = col()
        .key(format!("{path}-table"))
        .role("table")
        .label(s.tr("pickers.details"))
        .child(header);
    for (index, item) in items.iter().enumerate() {
        let mut cells = row().key(format!("{path}.{index}")).role("row").gap(12.0);
        for name in &columns {
            cells = cells.child(col().role("cell").w(150.0).min_w(150.0).py(7.0).child(
                value_table(s, k, &item[*name], &format!("{path}.{index}.{name}")),
            ));
        }
        table = table.child(divider(k)).child(cells);
    }
    col().key(path).w_full().scroll_x().child(table)
}
/// A result field's chrome label: a catalogued one, else the wire name humanized
/// (`command_line` → "Command line").
fn field_label(s: &State, name: &str) -> String {
    let label = match name {
        "model" => s.tr("session.model"),
        "provider" | "source" => s.tr("models.provider"),
        "workspace_root" | "primary_directory" | "workspace" => s.tr("session.workspace"),
        "input_tokens" => s.tr("usage.input"),
        "output_tokens" => s.tr("usage.output"),
        "cache_read_tokens" => s.tr("usage.cache_read"),
        "cache_write_tokens" => s.tr("usage.cache_write"),
        "reasoning_tokens" => s.tr("usage.reasoning"),
        "cost_usd" | "cost" | "spend" => s.tr("usage.cost"),
        "context_used" | "context_size" | "context_window" => s.tr("usage.context"),
        "usage" => s.tr("usage.title"),
        "saved_rules" => s.tr("surface.saved_rules"),
        "mode" | "permission_mode" => s.tr("session.permission_mode"),
        "aliases" | "alias" => s.tr("surface.alias"),
        "command" => s.tr("commands.title"),
        "version" => s.tr("surface.version"),
        "servers" => s.tr("surface.mcp"),
        "skills" => s.tr("surface.skills"),
        "additional_directories" => s.tr("workspace.title"),
        "history_turns" => s.tr("pickers.history_turns"),
        "name" => s.tr("pickers.name"),
        "description" => s.tr("pickers.description"),
        "state" | "status" => s.tr("surface.status"),
        "rules" => s.tr("pickers.rules"),
        "grants" => s.tr("pickers.grants"),
        "rules_view" => s.tr("pickers.rules_view"),
        "user_shadowed_by_local" => s.tr("pickers.shadowed"),
        "total_tokens" => s.tr("pickers.total_tokens"),
        "request_count" => s.tr("pickers.request_count"),
        "period" => s.tr("pickers.period"),
        "coverage" => s.tr("pickers.coverage"),
        "completeness" => s.tr("pickers.completeness"),
        "totals" => s.tr("pickers.totals"),
        "models" => s.tr("models.title"),
        "origin" | "origins" => s.tr("pickers.origin"),
        "complete" => s.tr("pickers.complete"),
        "spend_estimated" => s.tr("pickers.spend_estimated"),
        "snapshot_time_ms" => s.tr("pickers.snapshot_time"),
        "window_start_ms" => s.tr("pickers.window_start"),
        "started_at_ms" | "paired_at" => s.tr("pickers.started_at"),
        "full_window" => s.tr("pickers.full_window"),
        "grant_count" | "session_permission_grants" => s.tr("pickers.grant_count"),
        "grant_scope" => s.tr("pickers.grant_scope"),
        "runtime_grants_available" => s.tr("pickers.runtime_grants"),
        "rules_scope" => s.tr("pickers.rules_scope"),
        "decision" => s.tr("pickers.decision"),
        "display_identity" | "display_target" => s.tr("pickers.identity"),
        "generation" => s.tr("pickers.generation"),
        "tool_name" | "tool" => s.tr("pickers.tool_name"),
        "target_path" | "path" => s.tr("pickers.target_path"),
        "model_source" => s.tr("pickers.model_source"),
        "provider_endpoint" => s.tr("pickers.endpoint"),
        "build_revision" => s.tr("pickers.build_revision"),
        "auth" => s.tr("pickers.auth"),
        "connected_providers" => s.tr("pickers.connected_providers"),
        "auth_help" => s.tr("pickers.auth_help"),
        "agent_step_limit" => s.tr("pickers.step_limit"),
        "machine_id" => s.tr("pickers.machine_id"),
        "machines" => s.tr("sidebar.machines"),
        "platform" => s.tr("pickers.platform"),
        "online" => s.tr("pickers.online"),
        "last_seen" => s.tr("pickers.last_seen"),
        "revoked" => s.tr("pickers.revoked"),
        "gateway_url" | "gateway_usable" | "gateway_error" => s.tr("pickers.gateway"),
        "probed" => s.tr("pickers.probed"),
        "computer_use" => s.tr("surface.computer"),
        "saved_suppressed" => s.tr("pickers.saved_suppressed"),
        "max_output_tokens" => s.tr("pickers.max_output"),
        "reasoning_efforts" => s.tr("models.effort"),
        _ => {
            let words = name.replace(['_', '-'], " ");
            let mut chars = words.chars();
            return chars
                .next()
                .map(|first| first.to_uppercase().chain(chars).collect())
                .unwrap_or_default();
        }
    };
    label.to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;
    use rune::{Cx, Env, Runtime};

    fn view(s: &State, cx: &mut Cx<State>) -> El {
        cx.reduced_motion(true);
        let k = theme::kit(false, theme::Motion::Off);
        match s.surface.as_str() {
            "model_picker" => model(s, k),
            "tree" => tree(s, k),
            _ => output(s, k),
        }
    }
    fn runtime(surface: &str, value: Value) -> Runtime<State> {
        let mut state = State::default();
        state.surface = surface.into();
        if value["kind"] == "models" {
            state.models = value.clone();
        }
        state.view_data = value;
        let mut rt = Runtime::new(
            state,
            view,
            (1100.0, 900.0),
            Env {
                system_dark: false,
                scale: 1.0,
            },
        );
        rt.settle_all();
        rt.frame(0.0);
        rt
    }
    fn press(rt: &mut Runtime<State>, key: &str) {
        let (x, y) = rt
            .find(key)
            .unwrap_or_else(|| panic!("missing control {key}"));
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        rt.settle_all();
        rt.frame(0.0);
    }
    #[test]
    fn picking_a_model_writes_only_the_model_default() {
        let mut rt = runtime(
            "model_picker",
            json!({"kind":"models","ids":["sample"],"models":[{"id":"sample","source":"provider","reasoning_efforts":["low","high"]}]}),
        );
        press(&mut rt, "model-sample");
        // No effort or Fast stage follows: those keep their own controls and values.
        assert!(rt.find("effort-options").is_none());
        assert!(rt.find("model-fast-switch").is_none());
        // Without a daemon the one write reports the disconnection: it was sent.
        assert_eq!(
            rt.state.error.as_deref(),
            Some(rt.state.tr("app.disconnected"))
        );
        assert!(rt.find("model-popover").is_none());
    }
    #[test]
    fn unknown_or_unsupported_fast_is_disabled_with_its_reason() {
        for capability in [None, Some(false)] {
            let mut entry = json!({"id":"sample","source":"provider"});
            if let Some(supported) = capability {
                entry["fast_supported"] = json!(supported);
            }
            let mut state = State::default();
            state.models = json!({"kind":"models","ids":["sample"],"models":[entry]});
            let mut rt = Runtime::new(
                state,
                |s: &State, _: &mut Cx<State>| {
                    fast_control(s, theme::kit(false, theme::Motion::Off))
                },
                (600.0, 200.0),
                Env {
                    system_dark: false,
                    scale: 1.0,
                },
            );
            rt.frame(0.0);
            assert!(rt.find("model-fast-capability").is_some());
            press(&mut rt, "model-fast-switch");
            // A disabled switch sends nothing, so not even the disconnection is reported.
            assert!(rt.state.error.is_none());
        }
    }
    #[test]
    fn snapshot_tables_preserve_null_and_nested_extension_fields() {
        let rt = runtime(
            "output",
            json!({"kind":"snapshot","snapshot_type":"usage","snapshot":{"kind":"usage","history_turns":5,"totals":null,"extension":{"observed":false}}}),
        );
        assert!(rt.find("snapshot.totals").is_some());
        assert!(rt.find("snapshot.extension.observed").is_some());
    }
    #[test]
    fn model_search_matches_all_words_across_provider_and_model() {
        assert!(matches("provider zig", &["Zig model", "Provider"]));
        assert!(!matches("provider missing", &["zig model", "provider"]));
        assert!(matches("日本語", &["日本語モデル"]));
    }
}
