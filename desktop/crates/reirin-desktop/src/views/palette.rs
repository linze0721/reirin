//! Cmd/Ctrl+K action palette: semantic actions that open the real control or surface, then
//! the daemon's other commands by what they do. Commands run through `_reirin/command/execute`
//! as hidden transport; their slash syntax shows only on the raw-command row.
use rune::{El, Key, KeyEvent, ScrollSpec, TextEdit, TextStyle, Tx, col, el, row, text};
use rune_kit::{Kit, TextInput};

use super::paper::{self, Button, CardTone, Variant};
use super::shell::{open_dialog, reveal_inspector, toggle_inspector, toggle_sidebar};
use crate::app::{Action, State};
use crate::i18n::trf;
use crate::theme::layout::CARD_RADIUS;
use crate::theme::{self, Paper};

/// The panel's width and its distance from the window's top edge.
const PANEL_WIDTH: f32 = 560.0;
const PANEL_TOP: f32 = 72.0;
/// The share of the window's height the panel may take before its list scrolls.
const MAX_HEIGHT: f32 = 0.6;
/// The scrolling list, for reveals and the scroll reset on each query change.
const LIST: &str = "palette-list";
/// Settings' selected category (`CATEGORY` in views/settings.rs).
const SETTINGS_CATEGORY: &str = "settings:category";

/// The open palette: its query, the selected row, and the command awaiting arguments.
#[derive(Default)]
pub struct PaletteState {
    pub query: TextEdit,
    pub index: usize,
    /// The command (registry name) whose argument fields replace the list.
    pub arg_for: Option<String>,
    pub args: Vec<TextEdit>,
    /// Opened by typing `/` into the empty composer: the literal text can still be sent.
    pub from_composer: bool,
    /// The composer had focus when the palette opened; dismissing gives it back.
    refocus: bool,
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Group {
    Actions,
    GoTo,
    Commands,
}

impl Group {
    fn label(self) -> &'static str {
        match self {
            Group::Actions => "palette.group_actions",
            Group::GoTo => "palette.group_go",
            Group::Commands => "palette.group_commands",
        }
    }
}

/// An action the desktop performs itself, ahead of the daemon's commands.
struct Entry {
    id: &'static str,
    label: &'static str,
    hint: &'static str,
    group: Group,
    /// Registry commands this entry replaces: left out of the Commands group and matched as
    /// its aliases.
    covers: &'static [&'static str],
    /// The Cmd (macOS) or Ctrl letter `app::on_key` binds to the same action.
    shortcut: Option<char>,
    run: fn(&mut State, &mut Tx),
}

static ENTRIES: [Entry; 15] = [
    Entry {
        id: "new_session",
        label: "sidebar.new_session",
        hint: "palette.new_session_hint",
        group: Group::Actions,
        covers: &["/new"],
        shortcut: Some('N'),
        run: |s, tx| {
            if s.active.is_some() {
                s.dispatch(Action::Command("/new".into()), tx);
            } else {
                open_dialog(s, vec!["new_session".into()]);
            }
        },
    },
    Entry {
        id: "toggle_sidebar",
        label: "palette.toggle_sidebar",
        hint: "palette.toggle_sidebar_hint",
        group: Group::Actions,
        covers: &[],
        shortcut: None,
        run: |s, _| toggle_sidebar(s),
    },
    Entry {
        id: "toggle_inspector",
        label: "palette.toggle_inspector",
        hint: "palette.toggle_inspector_hint",
        group: Group::Actions,
        covers: &[],
        shortcut: None,
        run: |s, _| toggle_inspector(s),
    },
    Entry {
        id: "settings",
        label: "settings.title",
        hint: "palette.settings_hint",
        group: Group::GoTo,
        covers: &["/settings"],
        shortcut: None,
        run: |s, tx| s.dispatch(Action::Surface("settings".into()), tx),
    },
    Entry {
        id: "models",
        label: "settings.models",
        hint: "palette.models_hint",
        group: Group::GoTo,
        covers: &["/model", "/provider"],
        shortcut: None,
        run: |s, tx| settings_section(s, tx, "models"),
    },
    Entry {
        id: "permissions",
        label: "surface.permissions",
        hint: "palette.permissions_hint",
        group: Group::GoTo,
        covers: &["/permissions"],
        shortcut: None,
        run: |s, tx| settings_section(s, tx, "permissions"),
    },
    Entry {
        id: "mcp",
        label: "surface.mcp",
        hint: "palette.mcp_hint",
        group: Group::GoTo,
        covers: &["/mcp"],
        shortcut: None,
        run: |s, tx| s.dispatch(Action::Surface("mcp".into()), tx),
    },
    Entry {
        id: "skills",
        label: "surface.skills",
        hint: "palette.skills_hint",
        group: Group::GoTo,
        covers: &["/skills"],
        shortcut: None,
        run: |s, tx| s.dispatch(Action::Surface("skills".into()), tx),
    },
    Entry {
        id: "sign_in",
        label: "account.sign_in",
        hint: "palette.sign_in_hint",
        group: Group::Actions,
        covers: &["/login"],
        shortcut: None,
        run: |s, tx| s.dispatch(Action::SignIn, tx),
    },
    Entry {
        id: "remote",
        label: "palette.remote",
        hint: "palette.remote_hint",
        group: Group::GoTo,
        covers: &[],
        shortcut: None,
        run: |s, tx| s.dispatch(Action::Surface("remote".into()), tx),
    },
    Entry {
        id: "crew",
        label: "crew.title",
        hint: "palette.crew_hint",
        group: Group::GoTo,
        covers: &["/crew"],
        shortcut: None,
        run: |s, tx| s.dispatch(Action::Surface("crew".into()), tx),
    },
    Entry {
        id: "whiteboard",
        label: "whiteboard.title",
        hint: "palette.whiteboard_hint",
        group: Group::GoTo,
        covers: &["/whiteboard", "/wb"],
        shortcut: None,
        run: |s, tx| s.dispatch(Action::Surface("whiteboard".into()), tx),
    },
    Entry {
        id: "usage",
        label: "usage.title",
        hint: "palette.usage_hint",
        group: Group::GoTo,
        covers: &["/usage", "/cost"],
        shortcut: None,
        run: |s, tx| {
            reveal_inspector(s);
            s.dispatch(
                Action::SetField {
                    key: "ui:inspector_tab".into(),
                    text: "usage".into(),
                },
                tx,
            );
            s.dispatch(
                Action::Request {
                    method: "_reirin/usage/get".into(),
                    params: super::inspector::usage_params(s),
                },
                tx,
            );
        },
    },
    Entry {
        id: "tree",
        label: "session.branch_history",
        hint: "palette.tree_hint",
        group: Group::GoTo,
        covers: &["/tree"],
        shortcut: None,
        run: |s, tx| s.dispatch(Action::Surface("tree".into()), tx),
    },
    Entry {
        id: "folders",
        label: "folders.title",
        hint: "palette.folders_hint",
        group: Group::GoTo,
        covers: &["/workspace"],
        shortcut: None,
        run: |s, tx| s.dispatch(Action::Surface("folders".into()), tx),
    },
];

fn settings_section(s: &mut State, tx: &mut Tx, category: &str) {
    s.dispatch(Action::Surface("settings".into()), tx);
    s.dispatch(
        Action::SetField {
            key: SETTINGS_CATEGORY.into(),
            text: category.into(),
        },
        tx,
    );
}

#[derive(Clone)]
enum Run {
    /// Submit `/{query}` as a prompt.
    Send,
    Entry(&'static Entry),
    /// A registry command; one with an argument spec asks for its arguments first.
    Command {
        name: String,
        args: String,
    },
    /// Run the query itself as a slash command.
    Raw,
}

struct Row {
    key: String,
    title: String,
    detail: String,
    shortcut: Option<String>,
    group: Option<Group>,
    enabled: bool,
    run: Run,
}

/// Opens the palette over everything. `from_composer`: opened by typing `/` into the empty
/// composer, so the query can still be sent as a message.
pub(crate) fn open(s: &mut State, tx: &mut Tx, from_composer: bool) {
    let mut query = TextEdit::new("");
    query.focused = true;
    s.palette = Some(PaletteState {
        query,
        from_composer,
        refocus: s.composer.focused,
        ..PaletteState::default()
    });
    s.composer.focused = false;
    s.search.focused = false;
    if !s.commands["commands"].is_array() {
        s.dispatch(
            Action::Request {
                method: "_reirin/command/list".into(),
                params: s.session_params(),
            },
            tx,
        );
    }
    select_first(s);
}

/// Dismisses the palette without running anything.
pub(crate) fn close(s: &mut State) {
    if s.palette.take().is_some_and(|palette| palette.refocus) {
        s.composer.focused = true;
    }
}

/// The registry's human title for command `name` (with or without its slash), sentence-cased.
pub(crate) fn command_title(s: &State, name: &str) -> Option<String> {
    let name = format!("/{}", name.trim_start_matches('/'));
    s.commands["commands"]
        .as_array()?
        .iter()
        .find(|command| command["name"] == name.as_str())
        .and_then(|command| command["description"].as_str())
        .filter(|description| !description.is_empty())
        .map(sentence)
}

/// Demo scenes: `list` (the query "mod"), `args` (the fixture command with the most
/// arguments, in argument mode) and `slash` (opened from the composer with "/rev").
pub(crate) fn demo(s: &mut State, scene: &str, tx: &mut Tx) -> Result<(), String> {
    match scene {
        "args" => {
            open(s, tx, false);
            let mut best: Option<(&str, usize)> = None;
            for command in s.commands["commands"].as_array().into_iter().flatten() {
                let count = arguments(command["args"].as_str().unwrap_or("")).len();
                if count > best.map_or(0, |(_, most)| most) {
                    best = command["name"].as_str().map(|name| (name, count));
                }
            }
            let (name, count) = best.ok_or("the command list has no command with arguments")?;
            let name = name.to_owned();
            enter_arguments(s, name, count);
        }
        "slash" => {
            s.composer.clear();
            s.composer.focused = true;
            open(s, tx, true);
            set_query(s, "rev");
        }
        _ => {
            open(s, tx, false);
            set_query(s, "mod");
        }
    }
    Ok(())
}

fn set_query(s: &mut State, query: &str) {
    if let Some(palette) = &mut s.palette {
        palette.query.replace_text(query);
    }
    select_first(s);
}

/// The palette overlay, or `None` while it is closed.
pub(crate) fn overlay(s: &State, k: &Kit) -> Option<El> {
    let palette = s.palette.as_ref()?;
    let p = theme::paper(k.dark);
    let body = match &palette.arg_for {
        Some(name) => argument_form(s, k, p, palette, name),
        None => list(s, k, p, palette),
    };
    let motion = super::motion::of(k);
    let mut panel = paper::card(k, CardTone::Raised, body)
        .key("palette")
        .role("dialog")
        .label(s.tr("palette.search"))
        .w_full()
        .max_w(PANEL_WIDTH)
        .max_h((s.settings.height * MAX_HEIGHT).max(240.0))
        .shrink()
        .min_h(0.0)
        .clip_rounded(CARD_RADIUS)
        .transition(super::motion::popover(motion))
        // A press outside (on the scrim) and Escape dismiss it.
        .modal(true, close);
    for shadow in k.shadow_layers(&theme::composer_shadow(k.dark, 2)) {
        panel = panel.box_shadow(shadow);
    }
    Some(
        col()
            .key("palette-layer")
            .absolute(0.0, 0.0)
            .w_full()
            .h_full()
            .px(16.0)
            .pt(PANEL_TOP)
            .pb(16.0)
            .items_center()
            .fill(k.c.scrim)
            .transition(super::motion::scrim(motion))
            .child(panel),
    )
}

fn list(s: &State, k: &Kit, p: Paper, palette: &PaletteState) -> El {
    let rows = rows(s, palette);
    let selected = palette.index.min(rows.len() - 1);
    let placeholder = s.tr("palette.search");
    let query = TextInput::new(&palette.query)
        .label(placeholder)
        .placeholder(placeholder)
        .text_style(TextStyle {
            size: 15.0,
            line_height: 22.0,
            ..k.ty.ui
        })
        .height(48.0)
        .width(None)
        .active_descendant(Some(rows[selected].key.clone()))
        .on_edit(query_edit)
        .on_change(|s: &mut State, tx| {
            select_first(s);
            tx.scroll_to_instant(LIST, 0.0, 0.0);
        })
        .on_key(list_key);
    let query = paper::search_field(k, palette.query.focused, query)
        .key("palette-query")
        .w_full();
    let typed = !palette.query.text.trim().is_empty();
    let matched = rows
        .iter()
        .any(|row| matches!(row.run, Run::Entry(_) | Run::Command { .. }));
    let mut options = col()
        .key("palette-options")
        .role("listbox")
        .label(placeholder)
        .w_full()
        .padding(6.0)
        .preserve_focus_on_press(true);
    let mut group = None;
    let mut footer = None;
    for (index, item) in rows.iter().enumerate() {
        let row = option(k, p, item, index, rows.len(), index == selected);
        // The raw command stays reachable under the list, however long it gets.
        if matches!(item.run, Run::Raw) {
            footer = Some(row);
            continue;
        }
        if item.group != group {
            if let Some(next) = item.group {
                options = options.child(
                    paper::section_label(k, s.tr(next.label()))
                        .px(10.0)
                        .pt(if index == 0 { 4.0 } else { 12.0 })
                        .pb(4.0),
                );
            }
            group = item.group;
        }
        options = options.child(row);
    }
    if typed && !matched {
        options = options.child(note(k, p, s.tr("palette.empty")));
    }
    if !s.commands["commands"].is_array() {
        options = options.child(note(k, p, s.tr("palette.loading")));
    }
    col()
        .w_full()
        .shrink()
        .min_h(0.0)
        .child(col().w_full().padding(8.0).child(query))
        .child(paper::hairline_h(k))
        .child(
            col()
                .key(LIST)
                .w_full()
                .shrink()
                .min_h(0.0)
                .scroll(ScrollSpec {
                    stick_bottom: false,
                })
                .scroll_edge_fade(16.0)
                .child(options),
        )
        .child(paper::hairline_h(k))
        .children(footer.map(|row| col().w_full().padding(6.0).child(row)))
}

fn option(k: &Kit, p: Paper, item: &Row, index: usize, count: usize, selected: bool) -> El {
    let mut copy = col().grow(1.0).shrink().min_w(0.0).gap(1.0).child(
        text(item.title.clone())
            .font(k.ty.ui)
            .color(if item.enabled { p.text } else { p.muted })
            .truncate(),
    );
    if !item.detail.is_empty() {
        copy = copy.child(
            text(item.detail.clone())
                .font(k.ty.small)
                .color(p.muted)
                .truncate(),
        );
    }
    let mut content = row().grow(1.0).min_w(0.0).gap(12.0).center_y().child(copy);
    if let Some(shortcut) = &item.shortcut {
        content = content.child(text(shortcut.clone()).font(k.ty.small).color(p.muted));
    }
    let mut option = paper::list_row(k, selected, content)
        .key(item.key.clone())
        .role("option")
        .label(item.title.clone())
        .description(item.detail.clone())
        .position_in_set(index + 1, count)
        .focus_selected(selected);
    if item.enabled {
        option = option
            .on_hover(move |s: &mut State| {
                if let Some(palette) = &mut s.palette {
                    palette.index = index;
                }
            })
            .on_press_tx(move |s: &mut State, tx| run_at(s, index, tx));
    }
    option
}

fn note(k: &Kit, p: Paper, value: &str) -> El {
    text(value)
        .font(k.ty.small)
        .color(p.muted)
        .px(10.0)
        .py(6.0)
        .role("status")
}

fn argument_form(s: &State, k: &Kit, p: Paper, palette: &PaletteState, name: &str) -> El {
    let command = find_command(s, name);
    let bare = name.trim_start_matches('/');
    let title = command_title(s, name).unwrap_or_else(|| bare.to_owned());
    let fields = arguments(command.and_then(|c| c["args"].as_str()).unwrap_or(""));
    let mut form = col()
        .key("palette-arguments")
        .role("form")
        .label(title.clone())
        .w_full()
        .padding(20.0)
        .gap(16.0)
        .child(
            col()
                .gap(2.0)
                .child(
                    text(title)
                        .font(TextStyle {
                            size: 15.0,
                            line_height: 22.0,
                            ..k.ty.ui_medium
                        })
                        .color(p.text)
                        .w_full()
                        .wrap(),
                )
                .child(text(bare).font(k.ty.small).color(p.muted)),
        );
    let fields: Vec<(String, bool)> = fields
        .into_iter()
        .map(|(name, optional)| (argument_label(&s.locale, &name), optional))
        .collect();
    let fallback = [(s.tr("palette.arguments").to_owned(), true)];
    let fields = if fields.is_empty() {
        &fallback[..]
    } else {
        &fields[..]
    };
    let mut ready = true;
    for (index, (label, optional)) in fields.iter().enumerate() {
        let edit = palette.args.get(index).cloned().unwrap_or_default();
        ready &= *optional || !edit.text.trim().is_empty();
        let input = TextInput::new(&edit)
            .label(label.clone())
            .placeholder(if *optional {
                s.tr("palette.optional")
            } else {
                ""
            })
            .width(None)
            .on_edit(move |s: &mut State| argument_edit(s, index))
            .on_key(argument_key)
            .on_submit(run_arguments);
        let input = paper::text_field(k, edit.focused, input)
            .key(format!("palette-arg-{index}"))
            .w_full();
        form = form.child(
            col()
                .w_full()
                .gap(6.0)
                .child(
                    text(label.clone())
                        .font(k.ty.small_medium)
                        .color(p.secondary),
                )
                .child(input),
        );
    }
    form.child(
        row()
            .w_full()
            .gap(8.0)
            .child(el().grow(1.0).a11y_hidden())
            .child(
                Button::new(s.tr("common.cancel"))
                    .variant(Variant::Ghost)
                    .on_press_tx(|s: &mut State, _| leave_arguments(s))
                    .build(k)
                    .key("palette-arguments-cancel"),
            )
            .child(
                Button::new(s.tr("commands.run"))
                    .variant(Variant::Primary)
                    .disabled(!ready)
                    .on_press_tx(run_arguments)
                    .build(k)
                    .key("palette-arguments-run"),
            ),
    )
}

/// The rows in display order: the literal send (from the composer), matching actions and
/// commands grouped, the best-matching group first, then the raw command.
fn rows(s: &State, palette: &PaletteState) -> Vec<Row> {
    let typed = palette.query.text.trim();
    let query: String = typed
        .trim_start_matches('/')
        .chars()
        .filter(|c| !c.is_whitespace())
        .flat_map(char::to_lowercase)
        .collect();
    let mut ranked: Vec<(u8, Row)> = Vec::new();
    for entry in &ENTRIES {
        let label = s.tr(entry.label);
        let mut others = vec![s.tr(entry.hint), s.tr(entry.group.label())];
        others.extend(entry.covers.iter().map(|name| name.trim_start_matches('/')));
        if let Some(rank) = rank(&query, label, &others) {
            let shortcut = entry.shortcut.map(|letter| {
                if cfg!(target_os = "macos") {
                    format!("⌘{letter}")
                } else {
                    format!("Ctrl+{letter}")
                }
            });
            ranked.push((
                rank,
                Row {
                    key: format!("palette-row-{}", entry.id),
                    title: label.to_owned(),
                    detail: s.tr(entry.hint).to_owned(),
                    shortcut,
                    group: Some(entry.group),
                    enabled: true,
                    run: Run::Entry(entry),
                },
            ));
        }
    }
    let group = s.tr(Group::Commands.label());
    for command in s.commands["commands"].as_array().into_iter().flatten() {
        let name = command["name"].as_str().unwrap_or("");
        // `/help` is this palette.
        if name.is_empty()
            || name == "/help"
            || ENTRIES.iter().any(|entry| entry.covers.contains(&name))
        {
            continue;
        }
        let bare = name.trim_start_matches('/');
        let description = command["description"].as_str().unwrap_or("");
        let args = command["args"].as_str().unwrap_or("");
        let mut others = vec![
            description,
            command["category"].as_str().unwrap_or(""),
            group,
        ];
        others.extend(
            command["aliases"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|alias| alias.as_str())
                .map(|alias| alias.trim_start_matches('/')),
        );
        let Some(rank) = rank(&query, bare, &others) else {
            continue;
        };
        let mut title = if description.is_empty() {
            bare.to_owned()
        } else {
            sentence(description)
        };
        if !args.is_empty() {
            title.push('…');
        }
        ranked.push((
            rank,
            Row {
                key: format!("palette-row-cmd-{bare}"),
                title,
                detail: bare.to_owned(),
                shortcut: None,
                group: Some(Group::Commands),
                enabled: true,
                run: Run::Command {
                    name: name.to_owned(),
                    args: args.to_owned(),
                },
            },
        ));
    }
    let mut best = [u8::MAX; 3];
    for (rank, row) in &ranked {
        if let Some(group) = row.group {
            best[group as usize] = best[group as usize].min(*rank);
        }
    }
    ranked.sort_by_key(|(rank, row)| {
        let group = row.group.unwrap_or(Group::Commands);
        (best[group as usize], group, *rank)
    });
    let mut rows = Vec::with_capacity(ranked.len() + 2);
    if palette.from_composer {
        let literal = format!("/{}", palette.query.text);
        rows.push(Row {
            key: "palette-row-send".into(),
            title: trf(&s.locale, "palette.send_literal", &[("text", &literal)]),
            detail: String::new(),
            shortcut: None,
            group: None,
            enabled: true,
            run: Run::Send,
        });
    }
    rows.extend(ranked.into_iter().map(|(_, row)| row));
    rows.push(Row {
        key: "palette-row-raw".into(),
        title: s.tr("palette.raw").to_owned(),
        detail: if typed.is_empty() {
            s.tr("palette.raw_hint").to_owned()
        } else {
            raw_line(typed)
        },
        shortcut: None,
        group: None,
        enabled: !typed.is_empty(),
        run: Run::Raw,
    });
    rows
}

/// How `name` matches `query` (lowercase, no whitespace), case-insensitively: 0 a prefix of
/// the name, 1 a subsequence of the name, 2 within one word of `others` (aliases, category,
/// description) as a subsequence; `None` no match. Subsequences spanning words of prose
/// match almost anything, so `others` match word by word.
fn rank(query: &str, name: &str, others: &[&str]) -> Option<u8> {
    if query.is_empty() {
        return Some(0);
    }
    let name = name.to_lowercase();
    if name.starts_with(query) {
        Some(0)
    } else if subsequence(query, &name) {
        Some(1)
    } else if others
        .iter()
        .flat_map(|other| other.split_whitespace())
        .any(|word| subsequence(query, word))
    {
        Some(2)
    } else {
        None
    }
}

fn subsequence(query: &str, haystack: &str) -> bool {
    let mut chars = haystack.chars().flat_map(char::to_lowercase);
    query.chars().all(|wanted| chars.any(|c| c == wanted))
}

/// The argument fields of a registry `args` spec, as (name, optional): each top-level
/// `<required>` or `[optional]` group, as written; anything outside brackets is commentary.
fn arguments(spec: &str) -> Vec<(String, bool)> {
    let mut fields = Vec::new();
    let mut depth = 0usize;
    let mut start = 0;
    let mut optional = false;
    for (at, c) in spec.char_indices() {
        match c {
            '[' | '<' => {
                if depth == 0 {
                    start = at + 1;
                    optional = c == '[';
                }
                depth += 1;
            }
            ']' | '>' if depth > 0 => {
                depth -= 1;
                if depth == 0 {
                    let inner = spec[start..at].trim();
                    if !inner.is_empty() {
                        fields.push((inner.to_owned(), optional));
                    }
                }
            }
            _ => {}
        }
    }
    fields
}

/// Argument names the registry uses, with their chrome strings; the registry gives no
/// localized labels for them.
const ARGUMENT_LABELS: [(&str, &str); 8] = [
    ("skill", "palette.arg_skill"),
    ("goal", "palette.arg_goal"),
    ("name", "palette.arg_name"),
    ("title", "palette.arg_title"),
    ("path", "palette.arg_path"),
    ("focus", "palette.arg_focus"),
    ("entry-id", "palette.arg_entry"),
    ("id-or-query", "palette.arg_model"),
];

/// The field label for argument `name`: its chrome string when it is a known name, else the
/// name humanized (`-` and `_` as spaces, `|` alternatives as ` / `, sentence-cased).
fn argument_label(locale: &str, name: &str) -> String {
    if let Some((_, key)) = ARGUMENT_LABELS.iter().find(|(known, _)| *known == name) {
        return crate::i18n::tr(locale, key).to_owned();
    }
    sentence(&name.replace(['-', '_'], " ").replace('|', " / "))
}

fn sentence(value: &str) -> String {
    let mut chars = value.chars();
    chars
        .next()
        .map(|first| first.to_uppercase().chain(chars).collect())
        .unwrap_or_default()
}

fn raw_line(typed: &str) -> String {
    if typed.starts_with('/') {
        typed.to_owned()
    } else {
        format!("/{typed}")
    }
}

fn find_command<'a>(s: &'a State, name: &str) -> Option<&'a serde_json::Value> {
    s.commands["commands"]
        .as_array()?
        .iter()
        .find(|command| command["name"] == name)
}

/// The palette's query; a closed palette's accessor never runs (Rune drops it with the row).
fn query_edit(s: &mut State) -> &mut TextEdit {
    &mut s.palette.get_or_insert_with(PaletteState::default).query
}

fn argument_edit(s: &mut State, index: usize) -> &mut TextEdit {
    let palette = s.palette.get_or_insert_with(PaletteState::default);
    if palette.args.len() <= index {
        palette.args.resize_with(index + 1, TextEdit::default);
    }
    &mut palette.args[index]
}

/// Selects the first matching action or command; with none, the first row (the literal send
/// from the composer, else the raw command).
fn select_first(s: &mut State) {
    let Some(palette) = &s.palette else {
        return;
    };
    let index = rows(s, palette)
        .iter()
        .position(|row| matches!(row.run, Run::Entry(_) | Run::Command { .. }))
        .unwrap_or(0);
    if let Some(palette) = &mut s.palette {
        palette.index = index;
    }
}

fn step(s: &mut State, delta: isize, tx: &mut Tx) {
    let Some(palette) = &s.palette else {
        return;
    };
    let rows = rows(s, palette);
    let count = rows.len() as isize;
    let mut index = palette.index.min(rows.len() - 1) as isize;
    for _ in 0..count {
        index = (index + delta).rem_euclid(count);
        if rows[index as usize].enabled {
            break;
        }
    }
    let key = rows[index as usize].key.clone();
    if let Some(palette) = &mut s.palette {
        palette.index = index as usize;
    }
    tx.scroll_into_view_in(LIST, key);
}

fn list_key(s: &mut State, key: &KeyEvent, tx: &mut Tx) -> bool {
    if key.mods.cmd || key.mods.ctrl || key.mods.alt || key.mods.logo {
        return false;
    }
    match key.key {
        Key::Up => step(s, -1, tx),
        Key::Down => step(s, 1, tx),
        Key::Enter => {
            let index = s.palette.as_ref().map_or(0, |palette| palette.index);
            run_at(s, index, tx);
        }
        Key::Escape => close(s),
        _ => return false,
    }
    true
}

fn argument_key(s: &mut State, key: &KeyEvent, _: &mut Tx) -> bool {
    if key.key == Key::Escape {
        leave_arguments(s);
        return true;
    }
    false
}

fn run_at(s: &mut State, index: usize, tx: &mut Tx) {
    let Some(palette) = &s.palette else {
        return;
    };
    let Some(row) = rows(s, palette)
        .into_iter()
        .nth(index)
        .filter(|row| row.enabled)
    else {
        return;
    };
    let typed = palette.query.text.clone();
    match row.run {
        Run::Send => {
            s.palette = None;
            s.composer.replace_text(format!("/{typed}"));
            s.composer.focused = true;
            let running = s.snapshot()["session"]["running"] == true;
            s.dispatch(Action::Submit(if running { "steer" } else { "prompt" }), tx);
        }
        Run::Entry(entry) => {
            s.palette = None;
            (entry.run)(s, tx);
        }
        Run::Command { name, args } if args.is_empty() => {
            s.palette = None;
            s.dispatch(Action::Command(name), tx);
        }
        Run::Command { name, args } => {
            let count = arguments(&args).len().max(1);
            enter_arguments(s, name, count);
        }
        Run::Raw => {
            s.palette = None;
            s.dispatch(Action::Command(raw_line(typed.trim())), tx);
        }
    }
}

fn enter_arguments(s: &mut State, name: String, count: usize) {
    if let Some(palette) = &mut s.palette {
        palette.query.focused = false;
        palette.args = vec![TextEdit::default(); count];
        palette.args[0].focused = true;
        palette.arg_for = Some(name);
    }
}

fn leave_arguments(s: &mut State) {
    if let Some(palette) = &mut s.palette {
        palette.arg_for = None;
        palette.args.clear();
        palette.query.focused = true;
    }
}

/// Runs the command in argument mode as `/name arg1 arg2`, once every required field is set.
fn run_arguments(s: &mut State, tx: &mut Tx) {
    let Some(palette) = &s.palette else {
        return;
    };
    let Some(name) = palette.arg_for.clone() else {
        return;
    };
    let spec = find_command(s, &name)
        .and_then(|command| command["args"].as_str())
        .unwrap_or("");
    let fields = arguments(spec);
    let values: Vec<&str> = palette.args.iter().map(|edit| edit.text.trim()).collect();
    let missing = fields
        .iter()
        .enumerate()
        .any(|(index, (_, optional))| !optional && values.get(index).is_none_or(|v| v.is_empty()));
    if missing {
        return;
    }
    let mut line = name;
    for value in values.into_iter().filter(|value| !value.is_empty()) {
        line.push(' ');
        line.push_str(value);
    }
    s.palette = None;
    s.dispatch(Action::Command(line), tx);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ranks_name_prefix_over_name_subsequence_over_other_fields() {
        assert_eq!(rank("mod", "models & providers", &[]), Some(0));
        assert_eq!(rank("mp", "models & providers", &[]), Some(1));
        assert_eq!(rank("prov", "settings", &["provider"]), Some(2));
        assert_eq!(rank("xyz", "settings", &["provider"]), None);
        assert_eq!(rank("", "settings", &[]), Some(0));
    }

    #[test]
    fn argument_specs_become_fields() {
        assert_eq!(
            arguments("[skill] [goal]"),
            [("skill".to_owned(), true), ("goal".to_owned(), true)]
        );
        assert_eq!(arguments("<title>"), [("title".to_owned(), false)]);
        assert_eq!(
            arguments("<path> (/img)"),
            [("path".to_owned(), false)],
            "text outside brackets is commentary"
        );
    }

    #[test]
    fn argument_labels_are_localized_or_humanized() {
        assert_eq!(argument_label("zh", "skill"), "技能");
        assert_eq!(argument_label("ja", "goal"), "目標");
        assert_eq!(argument_label("en", "entry-id"), "Entry");
        assert_eq!(argument_label("en", "backup_id"), "Backup id");
        assert_eq!(argument_label("en", "ask|auto"), "Ask / auto");
    }
}
