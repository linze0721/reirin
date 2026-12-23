use rune::{
    Align, El, Icon, ScrollSpec, Side, TextStyle, auto_grow, col, el, icon, row, text, text_input,
};
use rune_kit::{Kit, glyphs};
use serde_json::Value;

use super::paper::{self, Button, CardTone, IconButton, Size, Variant};
use super::{motion, pickers};
use crate::app::{Action, State};
use crate::i18n::trf;
use crate::theme::{self, Paper, layout};

static PLUS: Icon = Icon {
    name: "composer-plus",
    view: 16.0,
    body: r#"<path d="M8 3.5v9m-4.5-4.5h9" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"/>"#,
};
static SEND: Icon = Icon {
    name: "composer-arrow-up",
    view: 16.0,
    body: r#"<path d="M8 13V3m-4 4 4-4 4 4" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/>"#,
};
static STOP: Icon = Icon {
    name: "composer-stop",
    view: 16.0,
    body: r#"<rect x="3.5" y="3.5" width="9" height="9" rx="1.5" fill="currentColor"/>"#,
};

/// The editor is a client-local cursor over the daemon's revisioned shared draft.
/// All product mutations go through the application's asynchronous dispatcher.
pub fn render(s: &State, k: &Kit) -> El {
    let p = theme::paper(k.dark);
    let level = motion::of(k);
    let running = is_running(s);
    let mut attachments = s.attachments().peekable();
    let has_attachments = attachments.peek().is_some();
    let suggestion = s
        .active
        .as_ref()
        .and_then(|id| s.sessions.get(id))
        .and_then(|session| session.suggestion.as_deref())
        .filter(|text| !text.trim().is_empty())
        .filter(|_| s.composer.text.is_empty() && s.composer.preedit.is_none());
    let has_draft =
        !s.composer.text.trim().is_empty() || has_attachments || s.uploads_in_flight > 0;
    let ready = (s.connected || s.demo) && s.composer.preedit.is_none();
    let shortcuts = s.tr(if running {
        "composer.running_shortcuts"
    } else {
        "composer.idle_shortcuts"
    });
    let focus_state = if s.composer.focused {
        2
    } else if s.composer_drop_hover {
        1
    } else {
        0
    };
    let mut editor = col()
        .key("composer-drop-zone")
        .role("group")
        .label(s.tr("composer.drop_files"))
        .w_full()
        .gap(8.0)
        .padding(12.0)
        .radius(layout::COMPOSER_RADIUS)
        .fill(p.raised)
        .motion(motion::control(level))
        .on_drop_hover(|s: &mut State, over, tx| s.dispatch(Action::DropHover(over), tx))
        .on_drop_files(|s: &mut State, paths, tx| {
            s.dispatch(Action::DropHover(false), tx);
            s.dispatch(Action::Upload(paths.to_vec()), tx);
        });
    for shadow in k.shadow_layers(&theme::composer_shadow(k.dark, focus_state)) {
        editor = editor.box_shadow(shadow);
    }
    if s.composer_drop_hover {
        editor = editor.child(
            note(s.tr("composer.drop_files"), k)
                .key("composer-drop-hint")
                .color(k.c.text_accent),
        );
    }
    if has_attachments {
        let mut chips = row()
            .key("composer-attachments")
            .role("list")
            .label(s.tr("composer.attachments"))
            .w_full()
            .flex_wrap()
            .gap(6.0);
        for item in attachments {
            let Some(id) = item["blob_id"].as_str() else {
                continue;
            };
            let image = item["mime_type"]
                .as_str()
                .is_some_and(|mime| mime.starts_with("image/"));
            let kind = s.tr(if image {
                "composer.attach_image"
            } else {
                "composer.files"
            });
            let name = item["name"].as_str().unwrap_or(kind);
            let remove_id = id.to_owned();
            let mut chip = row()
                .key(format!("composer-attachment-{id}"))
                .role("listitem")
                .label(format!("{kind}: {name}"))
                .max_w(264.0)
                .min_w(0.0)
                .shrink()
                .center_y()
                .gap(6.0)
                .pl(8.0)
                .pr(4.0)
                .py(3.0)
                .radius(layout::CONTROL_RADIUS)
                .fill(k.c.hover)
                .child(
                    icon(
                        if image {
                            &glyphs::FILE_IMAGE
                        } else {
                            &glyphs::FILE
                        },
                        14.0,
                    )
                    .color(p.muted)
                    .a11y_hidden(),
                )
                .child(text(name).font(k.ty.ui_compact).color(p.text).truncate());
            if let Some(size) = item["size"].as_u64() {
                chip = chip.child(text(byte_size(size)).font(k.ty.small).color(p.muted));
            }
            chip = chip.child(
                IconButton::new(&glyphs::CLOSE)
                    .size(Size::Mini)
                    .help(s.tr("composer.remove_attachment"))
                    .on_press_tx(move |s: &mut State, tx| {
                        s.dispatch(Action::RemoveAttachment(remove_id.clone()), tx);
                    })
                    .build(k)
                    .key(format!("composer-remove-attachment-{id}")),
            );
            if let Some(reason) = s.blob_failures.get(id) {
                let retry_id = id.to_owned();
                let error = row()
                    .flex_wrap()
                    .center_y()
                    .gap(4.0)
                    .child(
                        note(
                            &trf(
                                &s.locale,
                                "composer.attachment_unavailable",
                                &[("reason", reason.as_str())],
                            ),
                            k,
                        )
                        .key(format!("composer-attachment-error-{id}"))
                        .role("status")
                        .color(k.c.danger.fg),
                    )
                    .child(
                        Button::new(s.tr("common.retry"))
                            .variant(Variant::Quiet)
                            .size(Size::Mini)
                            .on_press_tx(move |s: &mut State, tx| {
                                s.dispatch(Action::OpenBlob(retry_id.clone()), tx);
                            })
                            .build(k)
                            .key(format!("composer-retry-attachment-{id}")),
                    );
                chips = chips.child(col().shrink().min_w(0.0).gap(3.0).child(chip).child(error));
            } else {
                chips = chips.child(chip);
            }
        }
        editor = editor.child(chips);
    }
    if s.uploads_in_flight > 0 {
        editor = editor.child(
            note(
                &trf(
                    &s.locale,
                    "composer.upload_count",
                    &[("count", &s.uploads_in_flight.to_string())],
                ),
                k,
            )
            .key("composer-upload-status")
            .role("status"),
        );
    }
    let popup = (!s.completions.is_null() && s.composer.focused && s.composer.preedit.is_none())
        .then(|| completions(s, k, p));
    let mut field = text_input(
        &s.composer,
        TextStyle {
            size: 15.0,
            line_height: 22.0,
            ..k.ty.ui
        },
    )
    .key("input")
    .w_full()
    .label(s.tr("composer.editor"))
    .description(shortcuts)
    .placeholder(s.tr("composer.placeholder"), p.muted)
    .color(p.text)
    .caret(p.text, k.selection())
    .wrap_anywhere()
    .on_edit(|s: &mut State| &mut s.composer)
    // A focused editor handles keys before the window hook. Route application
    // shortcuts first, while Rune reserves Return/Escape for IME composition.
    .on_input_key(|s: &mut State, key, tx| {
        if crate::app::on_key(s, key, tx) {
            return true;
        }
        if s.composer.preedit.is_none() && key.is_command('v') {
            tx.read_clipboard(|s: &mut State, content, tx| {
                s.dispatch(Action::PasteContent(content.clone()), tx);
            });
            return true;
        }
        false
    })
    .on_input_change(|s: &mut State, tx| s.dispatch(Action::DraftChanged, tx))
    // Rune's plain multiline editor inserts Shift+Enter and submits Enter.
    .on_submit(|s: &mut State, tx| {
        let mode = if is_running(s) { "steer" } else { "prompt" };
        s.dispatch(Action::Submit(mode), tx);
    });
    if popup.is_some() && s.completions["items"][s.completion_index].is_object() {
        field = field.active_descendant(format!(
            "composer-completions-option-{}",
            s.completion_index
        ));
    }
    editor = editor.child(
        col()
            .key("composer-input")
            .role("textbox")
            .w_full()
            .px(4.0)
            .pt(2.0)
            .child(auto_grow(field, 2, 10)),
    );
    if let Some(suggestion) = suggestion {
        editor = editor.child(
            row()
                .key("composer-ghost")
                .role("group")
                .label(s.tr("composer.contextual"))
                .w_full()
                .child(
                    Button::new(suggestion)
                        .variant(Variant::Quiet)
                        .help(s.tr("composer.ghost_hint"))
                        .label_with({
                            let suggestion = suggestion.to_owned();
                            move |font, ink| {
                                text(suggestion)
                                    .key("composer-ghost-text")
                                    .font(font)
                                    .color(ink)
                                    .truncate()
                            }
                        })
                        .on_press_tx(|s: &mut State, tx| s.dispatch(Action::AcceptSuggestion, tx))
                        .build(k)
                        .key("composer-accept-suggestion")
                        .min_w(0.0)
                        .shrink(),
                ),
        );
    }
    let tools = row()
        .center_y()
        .gap(1.0)
        .child(tool(
            s,
            k,
            &PLUS,
            "composer.attach",
            "composer-attach",
            Action::PickAttachment,
        ))
        .child(tool(
            s,
            k,
            &glyphs::FILE_IMAGE,
            "composer.paste_image",
            "composer-paste-image",
            Action::Command("/image".into()),
        ))
        .child(tool(
            s,
            k,
            &glyphs::SPARKLE,
            "composer.contextual",
            "composer-suggest",
            Action::Request {
                method: "_reirin/suggest".into(),
                params: s.session_params(),
            },
        ));
    let cancelling = crate::views::cancelling(s);
    let mut actions = row().center_y().gap(2.0);
    if running && has_draft && ready {
        // Steer cannot carry attachments; follow-up and background can.
        if !has_attachments && s.uploads_in_flight == 0 && !cancelling {
            actions = actions.child(tool(
                s,
                k,
                &glyphs::ARROW_RIGHT,
                "composer.steer",
                "composer-send",
                Action::Submit("steer"),
            ));
        }
        actions = actions.child(
            Button::new(s.tr("composer.follow_up"))
                .variant(Variant::Quiet)
                .size(Size::Mini)
                .shortcut("cmd+q")
                .on_press_tx(|s: &mut State, tx| s.dispatch(Action::Submit("follow_up"), tx))
                .build(k)
                .key("composer-follow-up"),
        );
        if !cancelling {
            actions = actions.child(
                Button::new(s.tr("composer.background"))
                    .variant(Variant::Quiet)
                    .size(Size::Mini)
                    .dispatch(Action::Submit("background"))
                    .build(k)
                    .key("composer-background"),
            );
        }
    }
    let primary_label = if cancelling {
        "status.cancelling"
    } else if running {
        "composer.interrupt"
    } else {
        "composer.send"
    };
    let send_suggestion = suggestion.is_some() && !has_draft;
    let primary = IconButton::new(if running { &STOP } else { &SEND })
        .label(s.tr(primary_label))
        .help(format!("{}\n{shortcuts}", s.tr(primary_label)))
        .variant(Variant::Send)
        .size(Size::Regular)
        .disabled(if running {
            cancelling || (!s.connected && !s.demo)
        } else {
            !ready || (!has_draft && suggestion.is_none())
        })
        .on_press_tx(move |s: &mut State, tx| {
            if is_running(s) {
                s.dispatch(
                    Action::Request {
                        method: "_reirin/turn/cancel".into(),
                        params: s.session_params(),
                    },
                    tx,
                );
            } else {
                if send_suggestion && s.composer.text.is_empty() {
                    s.dispatch(Action::AcceptSuggestion, tx);
                }
                s.dispatch(Action::Submit("prompt"), tx);
            }
        })
        .build(k)
        .key(if running {
            "composer-interrupt"
        } else {
            "composer-send"
        });
    let (chips, popover) = configuration(s, k);
    let chin = row()
        .w_full()
        .flex_wrap()
        .center_y()
        .gap(4.0)
        .child(tools)
        .child(actions)
        .child(el().grow(1.0))
        .child(
            row()
                .min_w(0.0)
                .shrink()
                .center_y()
                .gap(3.0)
                .child(chips)
                .child(primary),
        );
    let mut body = col()
        .key("composer")
        .role("group")
        .label(s.tr("composer.editor"))
        .w_full()
        .max_w(layout::READING_WIDTH)
        .self_center()
        .gap(6.0)
        .hover_group()
        .children(plan_strip(s, k, p))
        .child(editor.child(chin));
    if let Some(context) = context_usage(s, k) {
        body = body.child(context);
    }
    if let Some(popup) = popup {
        body = body.child(popup);
    }
    if let Some(popover) = popover {
        body = body.child(popover);
    }
    body
}

fn is_running(s: &State) -> bool {
    s.snapshot()["session"]["running"]
        .as_bool()
        .unwrap_or(false)
}

fn plan_done(item: &Value) -> bool {
    matches!(item["state"].as_str(), Some("done" | "completed"))
}

fn plan_active(item: &Value) -> bool {
    matches!(
        item["state"].as_str(),
        Some("active" | "in_progress" | "running")
    )
}

fn plan_strip(s: &State, k: &Kit, p: Paper) -> Option<El> {
    let session = s.active.as_deref()?;
    let blocks = s.snapshot()["blocks"].as_array()?;
    let (index, plan) = blocks
        .iter()
        .enumerate()
        .rfind(|(_, b)| b["kind"] == "checklist")?;
    let items = plan["items"].as_array().filter(|items| !items.is_empty())?;
    let done = items.iter().filter(|item| plan_done(item)).count();
    // Always use the latest checklist, never an older unfinished one. Keep unfinished work
    // visible between turns. Completed work is only useful while its turn is still running;
    // a later summary or a newer admitted prompt also prevents it from resurfacing next turn.
    if done == items.len()
        && (!is_running(s)
            || plan["turn_id"].as_str().is_some_and(|turn| {
                blocks[index + 1..].iter().any(|b| {
                    (b["kind"] == "turn_summary" && b["turn_id"] == turn)
                        || (b["kind"] == "user"
                            && b["queued"].is_null()
                            && b["turn_id"].as_str().is_some_and(|next| next != turn))
                })
            }))
    {
        return None;
    }

    let key = format!("composer-plan/{session}");
    let open = s.expanded.contains(&key);
    let current = items
        .iter()
        .find(|item| plan_active(item))
        .or_else(|| items.iter().find(|item| !plan_done(item)))
        .and_then(|item| item["text"].as_str());
    let title = s.tr("composer.plan");
    let progress = trf(
        &s.locale,
        "composer.plan_progress",
        &[
            ("done", &done.to_string()),
            ("total", &items.len().to_string()),
        ],
    );
    let mut summary = row()
        .w_full()
        .center_y()
        .gap(8.0)
        .child(
            text(title)
                .font(k.ty.ui_compact)
                .color(p.text)
                .a11y_hidden(),
        )
        .child(
            text(format!("{done}/{}", items.len()))
                .font(k.ty.small)
                .color(p.muted)
                .a11y_hidden(),
        );
    if let Some(current) = current.filter(|_| !open) {
        summary = summary.child(
            text(current)
                .font(k.ty.ui_compact)
                .color(p.secondary)
                .min_w(0.0)
                .grow(1.0)
                .truncate()
                .a11y_hidden(),
        );
    } else {
        summary = summary.child(el().grow(1.0));
    }
    let summary = summary.child(
        icon(
            if open {
                k.glyph.chevron_up
            } else {
                k.glyph.chevron_down
            },
            14.0,
        )
        .color(p.muted)
        .a11y_hidden(),
    );
    let toggle = paper::list_row(k, false, summary)
        .key("composer-plan-toggle")
        .role("button")
        .label(format!("{title} · {progress}"))
        .description(current.filter(|_| !open).unwrap_or_default())
        .expanded(open)
        .focusable(true)
        .on_press_tx(move |s: &mut State, tx| s.dispatch(Action::ToggleBlock(key.clone()), tx));
    let mut strip = col().w_full().child(toggle);
    if open {
        let mut list = col()
            .key("composer-plan-items")
            .transition(motion::disclosure(motion::of(k)))
            .role("list")
            .label(title)
            .w_full()
            .max_h(176.0)
            .scroll(ScrollSpec {
                stick_bottom: false,
            })
            .px(10.0)
            .py(6.0);
        for (index, item) in items.iter().enumerate() {
            let (symbol, ink, label) = if plan_done(item) {
                (k.glyph.check, p.muted, "transcript.state_done")
            } else if plan_active(item) {
                (&glyphs::ARROW_RIGHT, p.accent, "transcript.state_active")
            } else if item["state"] == "failed" {
                (k.glyph.circle_x, p.error, "transcript.state_failed")
            } else {
                (k.glyph.dash, p.muted, "transcript.state_pending")
            };
            let title = item["text"].as_str().unwrap_or_default();
            list = list.child(
                row()
                    .key(format!("composer-plan-item-{index}"))
                    .role("listitem")
                    .label(title)
                    .description(s.tr(label))
                    .w_full()
                    .gap(8.0)
                    .py(3.0)
                    .items_start()
                    .child(
                        el().size(14.0, 18.0)
                            .center()
                            .child(icon(symbol, 14.0).color(ink).a11y_hidden()),
                    )
                    .child(
                        text(title)
                            .font(k.ty.ui_compact)
                            .min_w(0.0)
                            .grow(1.0)
                            .wrap_anywhere()
                            .color(if plan_done(item) { p.muted } else { p.text })
                            .a11y_hidden(),
                    ),
            );
        }
        strip = strip.child(paper::hairline_h(k)).child(list);
    }
    Some(
        paper::card(k, CardTone::Surface, strip)
            .key("composer-plan")
            .w_full(),
    )
}

fn note(value: &str, k: &Kit) -> El {
    text(value)
        .font(TextStyle {
            size: 11.0,
            ..k.ty.ui
        })
        .color(k.c.text_muted)
        .wrap_anywhere()
        .shrink()
}

fn tool(s: &State, k: &Kit, glyph: &'static Icon, label: &str, key: &str, action: Action) -> El {
    IconButton::new(glyph)
        .help(s.tr(label))
        .size(Size::Mini)
        .dispatch(action)
        .build(k)
        .key(key)
}

/// A quiet chip in the composer's chin that opens the popover `name` anchored to itself.
/// Only the model chip, whose name has no bound, gives up width; effort and permission
/// labels are a word or two and stay whole.
fn config_chip(
    s: &State,
    k: &Kit,
    key: &'static str,
    name: &'static str,
    label: String,
    help: String,
) -> El {
    let open = pickers::popover_open(s, name);
    let chip = Button::new(label)
        .variant(Variant::Quiet)
        .size(Size::Mini)
        .expanded(open)
        .help(help)
        .on_press(move |s: &mut State| pickers::toggle_popover(s, name));
    // Only the model's name has no bound; effort and permission labels stay whole.
    if name == "model" {
        chip.truncate().build(k).key(key)
    } else {
        chip.build(k).key(key)
    }
}

/// Model, effort and Fast, and permission mode: each a chip showing its current value that
/// opens an anchored popover. All three change the profile default the daemon applies to
/// every open session.
fn configuration(s: &State, k: &Kit) -> (El, Option<El>) {
    let config = &s.snapshot()["config"];
    let effort = config["effort"]
        .as_str()
        .filter(|value| !value.is_empty())
        .unwrap_or("default");
    let fast = config["fast_mode"].as_bool() == Some(true);
    let model_id = config["model"].as_str().filter(|name| !name.is_empty());
    let model = model_id.map_or_else(|| s.tr("models.title").to_owned(), pickers::model_name);
    let mut speed = pickers::effort_label(s, effort).to_owned();
    if fast {
        speed.push_str(" · ");
        speed.push_str(s.tr("models.fast_short"));
    }
    let permission =
        pickers::permission_label(s, config["permission_mode"].as_str().unwrap_or("ask"));
    let chips = row()
        .key("composer-configuration")
        .role("group")
        .label(s.tr("surface.status"))
        .shrink()
        .min_w(0.0)
        .center_y()
        .gap(0.0)
        .child(config_chip(
            s,
            k,
            "composer-model",
            "model",
            model.clone(),
            format!(
                "{}\n{}",
                s.tr("composer.model_chip"),
                model_id.unwrap_or("")
            ),
        ))
        .child(config_chip(
            s,
            k,
            "composer-effort",
            "effort",
            speed.clone(),
            format!("{} · {}", s.tr("models.effort"), speed),
        ))
        .child(config_chip(
            s,
            k,
            "composer-permission",
            "permissions",
            permission.to_owned(),
            s.tr("surface.permissions").to_owned(),
        ));
    let popover = if pickers::popover_open(s, "model") {
        Some(pickers::popover(
            k,
            "model-popover",
            s.tr("models.title"),
            "composer-model",
            Side::Top,
            pickers::model_menu(s, k),
        ))
    } else if pickers::popover_open(s, "effort") {
        Some(pickers::popover(
            k,
            "effort-popover",
            s.tr("models.effort"),
            "composer-effort",
            Side::Top,
            pickers::effort_menu(s, k),
        ))
    } else if pickers::popover_open(s, "permissions") {
        let p = theme::paper(k.dark);
        let body = col()
            .w_full()
            .gap(4.0)
            .child(pickers::permission_modes(s, k))
            .child(
                text(s.tr("permissions.scope"))
                    .font(k.ty.small)
                    .color(p.muted)
                    .w_full()
                    .px(10.0)
                    .py(4.0)
                    .wrap(),
            );
        Some(pickers::popover(
            k,
            "permission-popover",
            s.tr("surface.permissions"),
            "composer-permission",
            Side::Top,
            body,
        ))
    } else {
        None
    };
    (chips, popover)
}

fn completions(s: &State, k: &Kit, p: Paper) -> El {
    let level = motion::of(k);
    let help = s.tr("composer.completion_hint");
    let label = s.tr("composer.completions");
    let row_height = layout::ROW_HEIGHT;
    let kind = s.completions["__client_kind"].as_str();
    let items = s.completions["items"]
        .as_array()
        .map_or(&[][..], Vec::as_slice);
    let mut list = col()
        .w_full()
        .key("rows")
        .role("listbox")
        .growth(motion::growth(level))
        .virtualize(row_height)
        .label(label)
        .description(help)
        .reveal_selected(true);
    for (i, item) in items.iter().enumerate() {
        let title = item["label"].as_str().unwrap_or_default();
        let description = item["detail"].as_str().unwrap_or_default();
        let insert = item["insert"].as_str().unwrap_or_default();
        let glyph = match kind {
            Some("file") => &glyphs::FILE,
            Some("skill") => &glyphs::SPARKLE,
            Some("command") => &glyphs::FILE_CODE,
            _ if insert.starts_with('@') => &glyphs::FILE,
            _ if insert.starts_with('$') || insert.starts_with("!$") => &glyphs::SPARKLE,
            _ => &glyphs::FILE_CODE,
        };
        let selected = i == s.completion_index;
        let mut content = row()
            .w_full()
            .center_y()
            .gap(8.0)
            .child(icon(glyph, 14.0).color(p.muted).a11y_hidden())
            .child(
                text(title)
                    .font(k.ty.ui_compact)
                    .color(p.text)
                    .max_w(240.0)
                    .truncate()
                    .a11y_hidden(),
            );
        if !description.is_empty() {
            content = content.child(
                text(description)
                    .font(k.ty.small)
                    .color(p.muted)
                    .truncate()
                    .grow(1.0)
                    .a11y_hidden(),
            );
        }
        list = list.child(
            paper::list_row(k, selected, content)
                .key(format!("composer-completions-option-{i}"))
                .role("option")
                .label(title)
                .description(description)
                .position_in_set(i + 1, items.len())
                .focus_selected(selected)
                .h(row_height)
                .on_press_tx(move |s: &mut State, tx| {
                    if let Some(insert) = s.completions["items"][i]["insert"].as_str() {
                        s.dispatch(Action::PickCompletion(insert.to_owned()), tx);
                    }
                }),
        );
    }
    if items.is_empty() {
        let message = if s.completions["loading"] == true {
            "common.loading"
        } else {
            "composer.no_completions"
        };
        // A virtual list keys every row; an unkeyed one panics in Rune's measure pass.
        list = list.child(
            row()
                .key("composer-completions-placeholder")
                .h(row_height)
                .px(8.0)
                .center_y()
                .child(note(s.tr(message), k)),
        );
    }
    let viewport = col()
        .key("viewport")
        .h(row_height * items.len().clamp(1, 8) as f32)
        .min_h(row_height)
        .shrink()
        .w_full()
        .scroll(ScrollSpec {
            stick_bottom: false,
        })
        .child(list);
    let scroll = rune_kit::scroll_bar(k, "composer-completions-scroll-area", "viewport", viewport)
        .w_full()
        .shrink()
        .min_h(0.0);
    let mut popup = paper::card(k, CardTone::Raised, scroll)
        .key("composer-completions-content")
        .w(440.0)
        .padding(4.0)
        .preserve_focus_on_press(true)
        .on_press(|_: &mut State| {});
    for shadow in k.shadow_layers(&k.elevation.overlay) {
        popup = popup.box_shadow(shadow);
    }
    popup
        .anchored_fit("composer-drop-zone", Side::Top, Align::Start, 8.0)
        .transition(motion::popover(level))
        .instant_changes()
}

/// Context fill at which the meter stays in view; below it, it appears on hover.
const CONTEXT_PRESSURE: f64 = 0.7;

fn context_usage(s: &State, k: &Kit) -> Option<El> {
    let snapshot = s.snapshot();
    let usage = &snapshot["usage"];
    let segments = &snapshot["status"]["segments"];
    let counter = |key: &str| segments[key].as_u64().or_else(|| usage[key].as_u64());
    // The status line always shows the workspace with its branch next to context usage.
    let mut details: Vec<String> = segments["workspace"]
        .as_str()
        .or_else(|| snapshot["session"]["workspace_root"].as_str())
        .map(|workspace| format!("{}: {workspace}", s.tr("statusline.workspace")))
        .into_iter()
        .collect();
    let mut pressed = false;
    let context = match (counter("context_used"), counter("context_size")) {
        (Some(used), Some(size)) if size > 0 => {
            pressed = used as f64 >= size as f64 * CONTEXT_PRESSURE;
            Some(trf(
                &s.locale,
                "usage.context_meter",
                &[("used", &number(used)), ("size", &number(size))],
            ))
        }
        _ => None,
    };
    let summary = context
        .as_ref()
        .map(|value| format!("{}: {value}", s.tr("usage.context")))
        .or_else(|| (!details.is_empty()).then(|| details.remove(0)))?;
    for (key, field) in [
        ("usage.input", "input_tokens"),
        ("usage.output", "output_tokens"),
        ("usage.cache_read", "cache_read_tokens"),
        ("usage.cache_write", "cache_write_tokens"),
        ("usage.reasoning", "reasoning_tokens"),
    ] {
        if let Some(value) = usage[field].as_u64() {
            details.push(format!("{}: {}", s.tr(key), number(value)));
        }
    }
    if let Some(cost) = usage["cost_usd"].as_f64() {
        details.push(format!("{}: ${cost:.4}", s.tr("usage.cost")));
    }
    let help = if details.is_empty() {
        summary.clone()
    } else {
        format!("{summary}\n{}", details.join("\n"))
    };
    let label = text(context.unwrap_or_else(|| summary.clone()))
        .key("composer-context-label")
        .font(k.ty.small)
        .color(k.c.text_muted)
        .truncate()
        .label(summary)
        .help(help);
    Some(
        row()
            .key("composer-usage")
            .w_full()
            .justify_end()
            .pr(4.0)
            .child(if pressed {
                label
            } else {
                label.group_opacity(0.0, 1.0)
            }),
    )
}

fn number(value: u64) -> String {
    if value >= 1_000_000 {
        format!("{:.1}M", value as f64 / 1_000_000.0)
    } else if value >= 1_000 {
        format!("{:.1}k", value as f64 / 1_000.0)
    } else {
        value.to_string()
    }
}

fn byte_size(value: u64) -> String {
    if value >= 1_048_576 {
        format!("{:.1} MiB", value as f64 / 1_048_576.0)
    } else if value >= 1_024 {
        format!("{:.1} KiB", value as f64 / 1_024.0)
    } else {
        format!("{value} B")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rune::{Cx, Env, Runtime};
    use serde_json::json;

    #[test]
    fn plan_strip_tracks_only_the_selected_sessions_latest_checklist() {
        let mut state = State::default();
        state.demo = true;
        state.active = Some("first".into());
        state.sessions.entry("first".into()).or_default().snapshot = Some(json!({
            "session":{"running":true},
            "blocks":[
                {"kind":"checklist","block_id":"old","items":[{"state":"active","text":"Old work"}]},
                {"kind":"checklist","block_id":"new","items":[{"state":"done","text":"Read the schema"},
                    {"state":"pending","text":"Publish the notes"},{"state":"active","text":"Verify the build"}]},
                {"kind":"assistant","block_id":"answer","text":"Working on it"}
            ]
        }));
        state.sessions.entry("other".into()).or_default().snapshot = Some(json!({"blocks":[]}));
        let mut runtime = Runtime::new(
            state,
            |s: &State, _: &mut Cx<State>| {
                render(s, theme::kit(false, theme::Motion::Off)).self_start()
            },
            (800.0, 560.0),
            Env::new(false, 1.0),
        );
        let draws = |rt: &Runtime<State>, expected: &str| {
            rt.elements()
                .iter()
                .any(|e| e.text.as_deref() == Some(expected))
        };
        runtime.frame(0.0);
        assert!(draws(&runtime, "1/3"));
        assert!(draws(&runtime, "Verify the build"));
        for hidden in ["Old work", "Read the schema", "Publish the notes"] {
            assert!(!draws(&runtime, hidden), "{hidden}");
        }

        let (x, y) = runtime.find("composer-plan-toggle").unwrap();
        runtime.pointer_down(x, y);
        runtime.pointer_up(x, y);
        runtime.frame(1.0 / 60.0);
        assert!(draws(&runtime, "Read the schema"));
        assert!(draws(&runtime, "Publish the notes"));
        assert!(!draws(&runtime, "Old work"));

        runtime.update(|s, _| s.active = Some("other".into()));
        runtime.frame(2.0 / 60.0);
        assert!(runtime.find("composer-plan").is_none());

        runtime.update(|s, _| {
            s.active = Some("first".into());
            s.sessions
                .get_mut("first")
                .unwrap()
                .snapshot
                .as_mut()
                .unwrap()["session"]["running"] = json!(false);
        });
        runtime.frame(3.0 / 60.0);
        assert!(
            draws(&runtime, "Verify the build"),
            "unfinished work survives an idle session"
        );

        runtime.update(|s, _| {
            let snapshot = s.sessions.get_mut("first").unwrap().snapshot.as_mut().unwrap();
            snapshot["session"]["running"] = json!(true);
            snapshot["blocks"].as_array_mut().unwrap().push(json!({
                "kind":"checklist","block_id":"settled","items":[{"state":"done","text":"Publish the notes"}]
            }));
        });
        runtime.frame(4.0 / 60.0);
        assert!(
            draws(&runtime, "1/1"),
            "show completion while the turn is still running"
        );
        assert!(
            draws(&runtime, "Publish the notes"),
            "stay expanded across successive updates"
        );

        runtime.update(|s, _| {
            s.sessions
                .get_mut("first")
                .unwrap()
                .snapshot
                .as_mut()
                .unwrap()["session"]["running"] = json!(false);
        });
        runtime.frame(5.0 / 60.0);
        assert!(
            runtime.find("composer-plan").is_none(),
            "do not fall back to an earlier unfinished plan"
        );
    }

    /// Typing `@` opens the popover while the file query is loading; the reply then fills or
    /// empties it. Every row of the virtual list needs a key, the placeholder included.
    #[test]
    fn completion_popover_survives_loading_rows_and_empty_replies() {
        let mut state = State::default();
        state.demo = true;
        state.active = Some("s".into());
        state.sessions.entry("s".into()).or_default().snapshot =
            Some(json!({"session":{"running":false},"blocks":[]}));
        state.composer.replace_text("@");
        state.composer.focused = true;
        state.completions = json!({"items":[],"loading":true});
        let mut runtime = Runtime::new(
            state,
            |s: &State, _: &mut Cx<State>| {
                render(s, theme::kit(false, theme::Motion::Off)).self_start()
            },
            (800.0, 560.0),
            Env::new(false, 1.0),
        );
        let draws = |rt: &Runtime<State>, expected: &str| {
            rt.elements()
                .iter()
                .any(|e| e.text.as_deref() == Some(expected))
        };
        runtime.frame(0.0);
        assert!(draws(&runtime, runtime.state.tr("common.loading")));

        runtime.update(|s, _| {
            s.completions = json!({"items":[
                {"label":"src/main.rs","insert":"@src/main.rs"},
                {"label":"README.md","insert":"@README.md"}
            ]});
        });
        runtime.frame(1.0 / 60.0);
        assert!(draws(&runtime, "src/main.rs"));

        runtime.update(|s, _| s.completions = json!({"items":[]}));
        runtime.frame(2.0 / 60.0);
        assert!(draws(&runtime, runtime.state.tr("composer.no_completions")));
    }
}
