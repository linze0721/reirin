//! Protocol transcript presentation. The daemon owns content; only disclosure and diff
//! presentation are local. Stable block keys preserve selection and scroll anchors on replay.
use std::cell::RefCell;
use std::collections::{BTreeSet, HashMap};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use rune::{Color, El, Icon, Phase, ScrollSpec, TextStyle, col, el, icon, row, text};
use rune_kit::{
    Kit, Markdown,
    diff::{DiffMode, DiffView},
    glyphs,
    syntax::Highlighter,
};
use serde_json::Value;

use super::motion;
use super::paper::{self, Button, CardTone, IconButton, PillTone, Size, Variant};
use crate::{
    app::{Action, State},
    highlight,
    i18n::{Locale, trf},
    theme::{
        self,
        layout::{CARD_RADIUS, CONTROL_RADIUS, READING_WIDTH},
    },
};

fn string<'a>(v: &'a Value, key: &str) -> &'a str {
    v[key].as_str().unwrap_or("")
}
fn array<'a>(v: &'a Value, key: &str) -> &'a [Value] {
    v[key].as_array().map(Vec::as_slice).unwrap_or(&[])
}
fn yes(v: &Value, key: &str) -> bool {
    v[key].as_bool().unwrap_or(false)
}
fn ui(value: impl Into<String>, k: &Kit) -> El {
    text(value)
        .font(TextStyle::new(12.0, 400.0))
        .color(k.c.text_muted)
        .wrap_anywhere()
}
fn heading(value: impl Into<String>, k: &Kit) -> El {
    text(value)
        .font(TextStyle::new(13.0, 550.0))
        .color(k.c.text_base)
        .wrap_anywhere()
}
fn mono(value: impl Into<String>, k: &Kit) -> El {
    text(value)
        .font(theme::code(12.0))
        .color(k.c.text_base)
        .wrap_anywhere()
        .selectable(true)
        .w_full()
}
fn card_markdown(s: &State, value: &str, k: &Kit) -> El {
    markdown(s, value, false, k)
}

fn markdown(s: &State, value: &str, streaming: bool, k: &Kit) -> El {
    markdown_with_source(s, value, streaming, k, None)
}

fn markdown_with_source(
    s: &State,
    value: &str,
    streaming: bool,
    k: &Kit,
    fence_source: Option<(&str, &'static str)>,
) -> El {
    let level = motion::of(k);
    let style = theme::markdown(k);
    let native = |value: &str, streaming, may_have_fence: bool| {
        let highlighter = if may_have_fence {
            highlight::for_markdown(value)
        } else {
            Highlighter::builtin()
        };
        Markdown::new(value)
            .streaming(streaming)
            .reveal(if streaming {
                motion::word_reveal(level)
            } else {
                0.0
            })
            .selectable(true)
            .highlighter(highlighter)
            .render(&style)
            .w_full()
    };
    if !highlight::may_contain_fence(value) {
        return native(value, streaming, false);
    }
    let fences = highlight::standalone_fences(value);
    if fences.is_empty() {
        return native(value, streaming, true);
    }
    // Let selections cross the native prose sections and the custom code cards.
    let mut body = col().w_full().gap(16.0).selection_group(true);
    let mut end = 0;
    for fence in fences {
        let start = fence.source.start;
        let chunk = &value[end..start];
        if !chunk.trim().is_empty() {
            body = body.child(
                native(chunk, false, highlight::may_contain_fence(chunk))
                    .selection_group(false)
                    .key(format!("prose/{end}")),
            );
        }
        let code = fence.body.trim_end_matches(['\n', '\r']);
        let lang = (!fence.language.is_empty()).then_some(fence.language);
        let copy_action = match fence_source {
            Some((block_id, field)) => Action::CopyBlockFence {
                session_id: s.active.clone(),
                block_id: block_id.into(),
                field,
                start,
            },
            None => Action::CopyText(fence.body.into()),
        };
        let copy = IconButton::new(k.glyph.copy)
            .size(Size::Small)
            .help(s.tr("transcript.copy"))
            .dispatch(copy_action)
            .build(k)
            .key(format!("code-copy/{start}"));
        body = body.child(
            code_card(
                lang,
                mono(code, k)
                    .font(theme::code(13.0))
                    .spans(highlight::spans(lang, code, k)),
                Some(copy),
                k,
            )
            .key(format!("code/{start}")),
        );
        end = fence.source.end;
    }
    let tail = &value[end..];
    if !tail.trim().is_empty() {
        body = body.child(
            native(tail, streaming, highlight::may_contain_fence(tail))
                .selection_group(false)
                .key(format!("prose/{end}")),
        );
    }
    body
}

/// Code on recessed paper, with the language and copy action above a hairline.
fn code_card(language: Option<&str>, code: El, copy: Option<El>, k: &Kit) -> El {
    let mut body = col().w_full();
    if language.is_some() || copy.is_some() {
        body = body
            .child(
                header()
                    .min_h(30.0)
                    .py(2.0)
                    .children(language.map(|language| ui(language, k)))
                    .child(el().grow(1.0))
                    .children(copy),
            )
            .child(paper::hairline_h(k));
    }
    paper::card(k, CardTone::Subtle, body.child(section().child(code)))
        .w_full()
        .role("code")
}

fn section() -> El {
    col().w_full().px(14.0).py(10.0).gap(8.0)
}

fn header() -> El {
    row()
        .w_full()
        .px(14.0)
        .py(6.0)
        .min_h(34.0)
        .center_y()
        .gap(8.0)
}

/// A small muted label naming a group of facts; spacing, not rules, separates groups.
fn eyebrow(value: impl Into<String>, k: &Kit) -> El {
    text(value)
        .font(TextStyle::new(12.0, 550.0))
        .color(k.c.text_muted)
        .wrap_anywhere()
        .role("heading")
}

/// A block's secondary actions (copy, details) rest hidden and appear while its row is
/// hovered; the row is the hover group.
fn on_hover(action: El) -> El {
    action.group_opacity(0.0, 1.0)
}

/// Indent for content under a 14pt state glyph or disclosure chevron, so it lines up with the
/// title text beside the glyph.
const HANG: f32 = 22.0;

/// The least height the conversation viewport keeps beside the dock (points). It leaves the
/// tallest pending card whole at the default window size, and the composer its natural height
/// at the 600 point minimum.
const MIN_VIEWPORT: f32 = 200.0;

/// `content` indented by [`HANG`], under its block's title.
fn hang(content: El) -> El {
    col().w_full().pl(HANG).child(content)
}

fn glyph(symbol: &'static Icon, k: &Kit) -> El {
    icon(symbol, 14.0).color(k.c.text_muted).a11y_hidden()
}

fn toggle(id: &str, label: &str, open: bool, content: El, k: &Kit) -> El {
    Button::new(label)
        .variant(Variant::Quiet)
        .size(Size::Small)
        .icon(if open {
            k.glyph.chevron_down
        } else {
            k.glyph.caret_right
        })
        .expanded(open)
        .truncate()
        .label_with(move |_, _| content)
        .dispatch(Action::ToggleBlock(id.into()))
        .build(k)
        .key(format!("toggle/{id}"))
}

fn fold(k: &Kit, id: &str, label: &str, open: bool, header: El, body: El) -> El {
    let action = Action::ToggleBlock(id.into());
    paper::disclosure(
        k,
        format!("fold/{id}"),
        open,
        header.key(format!("toggle/{id}")).label(label),
        body,
        move |s, tx| s.dispatch(action.clone(), tx),
    )
}

fn column(s: &State, content: El) -> El {
    col()
        .w_full()
        .px(s.shell.gutter())
        .items_center()
        .child(content.w_full().max_w(READING_WIDTH))
}
fn duration(s: &State, ms: u64) -> String {
    if ms < 60_000 {
        trf(
            &s.locale,
            "time.seconds",
            &[("n", &format!("{:.1}", ms as f64 / 1000.0))],
        )
    } else {
        trf(
            &s.locale,
            "time.minutes",
            &[
                ("m", &(ms / 60_000).to_string()),
                ("s", &((ms / 1000) % 60).to_string()),
            ],
        )
    }
}
fn exit(s: &State, code: &Value, k: &Kit) -> El {
    ui(
        trf(
            &s.locale,
            "transcript.exit_code",
            &[("code", &code.to_string())],
        ),
        k,
    )
    .color(if code.as_i64() == Some(0) {
        k.c.text_muted
    } else {
        warning(k, k.c.danger.fg)
    })
}

fn warning(k: &Kit, tone: Color) -> Color {
    k.c.text_muted.mix(tone, 0.65)
}
/// Whether a block kind exposes copyable text without materializing it on every frame.
pub(crate) fn has_block_text(b: &Value) -> bool {
    matches!(
        string(b, "kind"),
        "user"
            | "assistant"
            | "notice"
            | "context"
            | "tool"
            | "command_output"
            | "diff"
            | "question_resolution"
            | "code_action"
            | "visual"
    )
}
/// What Copy puts on the clipboard; `None` for blocks with no text of their own (turn
/// summaries, checklists, subagent cards, welcome), which get no Copy button.
pub(crate) fn block_text(b: &Value) -> Option<String> {
    Some(match string(b, "kind") {
        "user" | "assistant" | "notice" | "context" => string(b, "text").into(),
        "tool" => format!(
            "{}\n{}\n{}",
            string(b, "title"),
            string(b, "raw_input"),
            string(b, "output")
        ),
        "command_output" => format!(
            "{}\n{}\n{}",
            string(b, "cwd"),
            string(b, "command"),
            string(b, "output")
        ),
        "diff" => string(b, "patch").into(),
        "question_resolution" => resolution_text(b),
        "code_action" => string(b, "source").into(),
        "visual" => super::visual::block_text(b),
        _ => return None,
    })
}
/// Resolves a standalone fenced code block's body lazily when its copy button is clicked.
pub(crate) fn block_fence_text(b: &Value, field: &str, start: usize) -> Option<String> {
    let text = b.get(field)?.as_str()?;
    highlight::standalone_fences(text)
        .into_iter()
        .find(|fence| fence.source.start == start)
        .map(|fence| fence.body.to_owned())
}
fn copy(s: &State, b: &Value, k: &Kit) -> Option<El> {
    if !has_block_text(b) {
        return None;
    }
    let block_id = string(b, "block_id");
    Some(
        IconButton::new(k.glyph.copy)
            .size(Size::Small)
            .help(s.tr("transcript.copy"))
            .dispatch(Action::CopyBlock {
                session_id: s.active.clone(),
                block_id: block_id.into(),
            })
            .build(k)
            .key(format!("copy/{block_id}")),
    )
}

/// Virtual rows have their own internal padding, not margins or stack gaps. Rune keeps the
/// visible block anchored while streaming and follows the end only while the reader is already
/// there: scrolling up stops the follow, and nothing but "Jump to latest" or the reader's own
/// send brings them back. At Full, new words fade in as the streaming row grows.
pub fn render(s: &State, k: &Kit) -> El {
    let level = motion::of(k);
    let gutter = s.shell.gutter();
    let blocks = array(s.snapshot(), "blocks");
    let mut rows = col()
        .key("transcript/rows")
        .w_full()
        // Rune requires the virtual stack itself to be the viewport's direct child.
        .max_w(READING_WIDTH + 2.0 * gutter)
        .px(gutter)
        .self_center()
        .growth(motion::growth(level))
        .virtualize(140.0)
        .role("list")
        .label(s.tr("transcript.list"));
    // A command's own tool row already carries its output; the echo block would repeat it.
    let covered: BTreeSet<&str> = blocks
        .iter()
        .filter(|b| string(b, "kind") == "tool" && !string(b, "output").is_empty())
        .map(|b| string(b, "tool_call_id"))
        .filter(|id| !id.is_empty())
        .collect();
    // Waiting on or messaging a helper is bookkeeping: the status line says the turn waits,
    // and the helper's own row says what it does.
    let hidden = |b: &Value| {
        full_only(b)
            || !KINDS.contains(&string(b, "kind"))
            || (string(b, "kind") == "turn_summary" && b.get("evidence").is_none_or(Value::is_null))
            || (string(b, "kind") == "code_action"
                && !matches!(string(b, "status"), "failed" | "error")
                && !matches!(string(b, "outcome"), "failed" | "error"))
            || (string(b, "kind") == "tool"
                && string(b, "name") == "visual"
                && matches!(string(b, "status"), "completed" | "done"))
            || (string(b, "kind") == "command_output"
                && covered.contains(string(b, "tool_call_id")))
            || (string(b, "name") == "subagent"
                && b["child_session_id"].is_null()
                && b["presentation"]["subagent"]["action"] != "run"
                && !matches!(string(b, "status"), "failed" | "held" | "blocked"))
    };
    let mut shown = false;
    let mut i = 0;
    while i < blocks.len() {
        let b = &blocks[i];
        if hidden(b) {
            i += 1;
            continue;
        }
        if routine(b) {
            // Hidden blocks between routine calls neither render nor split the group.
            let mut members = vec![b];
            let mut end = i + 1;
            while end < blocks.len() {
                if hidden(&blocks[end]) {
                    end += 1;
                    continue;
                }
                if routine(&blocks[end]) {
                    members.push(&blocks[end]);
                } else {
                    break;
                }
                end += 1;
            }
            rows = rows.child(work_group(s, &members, k));
            shown = true;
            i = end;
        } else {
            rows = rows.child(render_block(s, b, k, false));
            shown = true;
            i += 1;
        }
    }
    // The empty state and the status row follow the block rows.
    if !shown {
        rows = rows.child(
            col().key("transcript/empty").py(32.0).child(
                text(s.tr("transcript.empty"))
                    .font(theme::prose(23.0, 400.0))
                    .color(k.c.text_muted)
                    .wrap(),
            ),
        );
    }
    rows = rows.child(status(s, k).key("transcript/latest"));
    let jump = (!s.transcript_at_bottom).then(|| {
        Button::new(s.tr("transcript.jump_latest"))
            .variant(Variant::Quiet)
            .size(Size::Small)
            .on_press_tx(move |_: &mut State, tx| {
                motion::scroll_to_bottom(level, tx, "transcript/scroll")
            })
            .build(k)
            .key("transcript/jump-latest")
            .transition(motion::banner(level))
    });
    // The dock beside it shrinks first (views/shell.rs), so the conversation keeps at least
    // `MIN_VIEWPORT` to scroll in; flooring at zero let a long permission card close it shut.
    col()
        .key("transcript")
        .w_full()
        .grow(1.0)
        .min_h(MIN_VIEWPORT)
        .child(
            col()
                .key("transcript/scroll")
                .w_full()
                .grow(1.0)
                .min_h(0.0)
                .scroll(ScrollSpec { stick_bottom: true })
                .on_at_bottom(|s: &mut State, at| s.transcript_at_bottom = at)
                .child(rows),
        )
        .children(jump.map(|jump| column(s, row().justify_end().child(jump))))
}
/// `visibility:"full_only"` notices belong to the full transcript only; absent means
/// `compact_and_full`. Inline surfaces skip them; Ctrl+O and detail views keep them.
pub(crate) fn full_only(notice: &Value) -> bool {
    notice["visibility"].as_str() == Some("full_only")
}
/// The conversation omits historical checklists (the latest is in the composer) and
/// unknown kinds. The full transcript and detail views still render these records.
const KINDS: [&str; 13] = [
    "user",
    "assistant",
    "tool",
    "command_output",
    "diff",
    "notice",
    "subagent",
    "turn_summary",
    "context",
    "welcome",
    "question_resolution",
    "code_action",
    "visual",
];
/// Work a reader skims past: a read, search, command or script that ran (or is running)
/// without failing, waiting on review or changing files. A subagent launch names a helper
/// and its task, so it stays a row of its own.
fn routine(b: &Value) -> bool {
    let settled = matches!(
        string(b, "status"),
        "completed" | "done" | "in_progress" | "running" | "pending"
    ) && string(b, "outcome") != "cancelled"
        && b["exit_code"].as_i64().is_none_or(|code| code == 0);
    match string(b, "kind") {
        "tool" => settled && string(b, "tool_kind") != "edit" && string(b, "name") != "subagent",
        "code_action" => settled,
        _ => false,
    }
}
/// What a run of routine work did, as one sentence: `Read 3 files, ran 2 commands`.
fn work_summary(s: &State, members: &[&Value]) -> String {
    let mut counts = [0usize; 4];
    for b in members {
        counts[match (string(b, "kind"), string(b, "tool_kind")) {
            (_, "read") => 0,
            (_, "search" | "fetch") => 1,
            ("code_action", _) | (_, "execute") => 2,
            _ => 3,
        }] += 1;
    }
    let parts: Vec<String> = [
        ("transcript.work_read", "transcript.work_read_one"),
        ("transcript.work_search", "transcript.work_search_one"),
        ("transcript.work_run", "transcript.work_run_one"),
        ("transcript.work_other", "transcript.work_other_one"),
    ]
    .iter()
    .zip(counts)
    .filter(|(_, count)| *count > 0)
    .map(|((many, one), count)| match count {
        1 => s.tr(one).to_owned(),
        _ => trf(&s.locale, many, &[("count", &count.to_string())]),
    })
    .collect();
    let line = parts.join(s.tr("transcript.work_separator"));
    let mut chars = line.chars();
    chars
        .next()
        .map(|first| first.to_uppercase().chain(chars).collect())
        .unwrap_or_default()
}
/// Consecutive routine work as one row: what the call under way is doing while one runs,
/// else a summary of the whole run. It expands to each call, with its timing and output.
fn work_group(s: &State, members: &[&Value], k: &Kit) -> El {
    let key = format!("work/{}", string(members[0], "block_id"));
    let expanded = s.expanded.contains(&key);
    let summary = work_summary(s, members);
    let current = members
        .iter()
        .rev()
        .find(|b| busy(string(b, "status")) || string(b, "status") == "pending");
    let caption = row().center_y().gap(8.0).min_w(0.0).shrink();
    let caption = match current {
        Some(b) => {
            let presentation = b.get("presentation").unwrap_or(b);
            let title = presentation["title"]
                .as_str()
                .unwrap_or_else(|| string(b, "title"));
            let target = presentation["summary"]
                .as_str()
                .unwrap_or_else(|| string(b, "args_summary"));
            caption
                .child(state_glyph(s, string(b, "status"), &glyphs::FILE_TEXT, k))
                .child(
                    text(title)
                        .font(TextStyle::new(13.0, 400.0))
                        .color(k.c.text_base)
                        .truncate(),
                )
                .children((!target.is_empty() && target != title).then(|| {
                    ui(target, k)
                        .min_w(0.0)
                        .shrink()
                        .truncate()
                        .help_when_truncated(target)
                }))
        }
        None => caption
            .child(glyph(&glyphs::FILE_TEXT, k))
            .child(ui(&summary, k).truncate()),
    };
    let mut content = col().w_full().pl(HANG).gap(2.0);
    if expanded {
        for block in members {
            content = content.child(render_block(s, block, k, true));
        }
    }
    fold(k, &key, &summary, expanded, caption, content)
        .py(3.0)
        .key(format!("block/{key}"))
        .role("listitem")
        .label(summary)
}
/// Render a block in the read-only child/background detail transcript as well.
pub fn block(s: &State, k: &Kit, b: &Value) -> El {
    column(s, render_block(s, b, k, false))
}
fn render_block(s: &State, b: &Value, k: &Kit, in_group: bool) -> El {
    let id = string(b, "block_id");
    let kind = string(b, "kind");
    let body = match kind {
        "user" => user(s, b, k),
        "assistant" => assistant(s, b, k),
        "tool" => tool(s, b, k, in_group),
        "command_output" => command(s, b, k),
        "diff" => diff(s, b, k),
        "notice" => notice(s, b, k),
        "subagent" => subagent(s, b, k),
        "turn_summary" => summary(s, b, k),
        "checklist" => checklist(s, b, k),
        "context" => titled(
            &glyphs::FILE_TEXT,
            s.tr(if yes(b, "compacted") {
                "transcript.context_compacted"
            } else {
                "transcript.context"
            }),
            hang(markdown_with_source(
                s,
                string(b, "text"),
                false,
                k,
                Some((id, "text")),
            )),
            k,
        ),
        "welcome" => welcome(s, b, k),
        "question_resolution" => question_resolution(s, b, k),
        "code_action" => code_action(s, b, k, in_group),
        "visual" => super::visual::render_inline(s, b, k),
        _ => unknown(s, b, k),
    };
    let actions = matches!(kind, "user" | "assistant" | "context")
        .then(|| copy(s, b, k))
        .flatten()
        .map(|copy| {
            let actions = row().pt(2.0).child(on_hover(copy));
            if kind == "user" {
                actions.justify_end()
            } else {
                actions
            }
        });
    col()
        .key(format!("block/{id}"))
        .role("listitem")
        .label(block_label(s, b))
        .w_full()
        .py(match kind {
            "assistant" | "user" => 12.0,
            "tool" | "code_action" => 2.0,
            _ if in_group => 2.0,
            _ => 8.0,
        })
        .hover_group()
        .child(body)
        .children(actions)
}
/// A block kind this client does not know: its own message when it has one, with the raw
/// record behind a disclosure for anyone who needs it.
fn unknown(s: &State, b: &Value, k: &Kit) -> El {
    let raw = b.get("raw").unwrap_or(b);
    let message = ["message", "text", "title", "summary"]
        .iter()
        .find_map(|field| raw[*field].as_str().filter(|t| !t.trim().is_empty()));
    let id = format!("unknown-raw/{}", string(b, "block_id"));
    let open = s.expanded.contains(&id);
    col()
        .w_full()
        .gap(4.0)
        .child(
            row()
                .gap(8.0)
                .center_y()
                .child(glyph(&glyphs::FILE, k))
                .child(heading(s.tr("transcript.unknown_block"), k)),
        )
        .children(message.map(|message| card_markdown(s, message, k).pl(HANG)))
        .child(fold(
            k,
            &id,
            s.tr("transcript.details"),
            open,
            ui(s.tr("transcript.details"), k),
            if open {
                hang(code_card(
                    None,
                    mono(
                        raw.as_str().map(str::to_owned).unwrap_or_else(|| {
                            serde_json::to_string_pretty(raw).unwrap_or_default()
                        }),
                        k,
                    ),
                    None,
                    k,
                ))
            } else {
                el()
            },
        ))
}
fn block_label(s: &State, b: &Value) -> String {
    match string(b, "kind") {
        "user" => s.tr("transcript.you"),
        "assistant" => s.tr("transcript.assistant"),
        "tool" | "command_output" | "subagent" => {
            let title = string(b, "title");
            if title.is_empty() {
                string(b, "command")
            } else {
                title
            }
        }
        "diff" => string(b, "path"),
        "notice" => string(b, "text"),
        "turn_summary" => s.tr("transcript.evidence"),
        "checklist" => s.tr("transcript.checklist"),
        "context" => s.tr("transcript.context"),
        "welcome" => s.tr("transcript.welcome"),
        "question_resolution" => s.tr("transcript.question_resolution"),
        "code_action" => s.tr("transcript.code_action"),
        "visual" => string(b, "title"),
        _ => s.tr("transcript.unknown_block"),
    }
    .into()
}
enum ImagePresentation<'a> {
    Ready(&'a rune::Image, [u32; 2]),
    Unavailable(&'a str),
    Loading,
}

fn image_presentation<'a>(
    failure: Option<&'a str>,
    image: Option<&'a rune::Image>,
) -> ImagePresentation<'a> {
    if let Some(reason) = failure {
        return ImagePresentation::Unavailable(reason);
    }
    if let Some(image) = image {
        if let Some(reason) = image.error() {
            return ImagePresentation::Unavailable(&reason.0);
        }
        if let Some(size) = image.size() {
            return ImagePresentation::Ready(image, size);
        }
    }
    ImagePresentation::Loading
}

fn user(s: &State, b: &Value, k: &Kit) -> El {
    let mut tags = Vec::new();
    if yes(b, "steering") {
        tags.push(paper::pill(
            k,
            PillTone::Accent,
            s.tr("transcript.steering"),
        ));
    }
    if let Some(key) = match string(b, "queued") {
        "steer" => Some("transcript.queued_steer"),
        "follow_up" => Some("transcript.queued_follow_up"),
        _ => None,
    } {
        tags.push(paper::pill(k, PillTone::Neutral, s.tr(key)));
    }
    for skill in array(b, "skills").iter().filter_map(Value::as_str) {
        tags.push(paper::pill(k, PillTone::Accent, format!("${skill}")));
    }
    let mut body = col()
        .w_full()
        .gap(8.0)
        .children((!tags.is_empty()).then(|| row().gap(6.0).flex_wrap().children(tags)))
        .child(
            text(string(b, "text"))
                .font(TextStyle::new(15.0, 400.0).lh(23.0))
                .color(k.c.text_base)
                .wrap_anywhere()
                .selectable(true)
                .w_full(),
        );
    if let Some(correction) = b.get("correction").filter(|value| value.is_object()) {
        let id = format!("prompt-correction/{}", string(b, "block_id"));
        let open = s.expanded.contains(&id);
        let label = s.tr("transcript.prompt_correction");
        let mut details = col().w_full().gap(8.0).pl(HANG);
        if open {
            details = details
                .child(heading(s.tr("transcript.original_prompt"), k))
                .child(
                    text(string(correction, "original"))
                        .font(TextStyle::new(14.0, 400.0).lh(21.0))
                        .color(k.c.text_muted)
                        .wrap_anywhere()
                        .selectable(true)
                        .w_full(),
                );
            let edits = array(correction, "edits");
            if !edits.is_empty() {
                details = details.child(heading(s.tr("transcript.correction_edits"), k));
            }
            for (index, edit) in edits.iter().enumerate() {
                details = details.child(
                    col()
                        .key(format!("{id}/edit/{index}"))
                        .w_full()
                        .gap(4.0)
                        .child(mono(format!("− {}", string(edit, "from")), k).color(k.c.danger.fg))
                        .child(mono(format!("+ {}", string(edit, "to")), k).color(k.c.success.fg)),
                );
            }
        }
        body = body.child(fold(k, &id, label, open, ui(label, k), details));
    }
    let images = array(b, "images");
    if !images.is_empty() {
        let mut attachments = row().gap(8.0).flex_wrap();
        for image in images {
            let blob = string(image, "blob_id");
            let name = image["name"].as_str().unwrap_or(s.tr("transcript.image"));
            let metadata = Button::new(name)
                .variant(Variant::Quiet)
                .size(Size::Mini)
                .icon(&glyphs::FILE_IMAGE)
                .truncate()
                .dispatch(Action::OpenBlob(blob.into()))
                .build(k)
                .key(format!("image-open/{}/{blob}", string(b, "block_id")))
                .label(format!("{name} · {}", string(image, "mime_type")))
                .self_start();
            let mut attachment = col()
                .key(format!("image/{}/{blob}", string(b, "block_id")))
                .max_w(320.0)
                .gap(4.0)
                .child(metadata);
            match image_presentation(
                s.blob_failures.get(blob).map(String::as_str),
                s.blob_images.get(blob),
            ) {
                ImagePresentation::Ready(decoded, [w, h]) => {
                    let width = (w as f32).min(300.0);
                    attachment = attachment.child(
                        el().key(format!("image-pixels/{}/{blob}", string(b, "block_id")))
                            .role("img")
                            .label(name)
                            .size(width, width * h as f32 / w.max(1) as f32)
                            .pixels(decoded.pixels())
                            .radius(5.0),
                    );
                }
                ImagePresentation::Unavailable(reason) => {
                    attachment = attachment.child(
                        col()
                            .key(format!(
                                "image-unavailable/{}/{blob}",
                                string(b, "block_id")
                            ))
                            .role("status")
                            .label(s.tr("transcript.image_unavailable"))
                            .w_full()
                            .gap(4.0)
                            .child(
                                heading(s.tr("transcript.image_unavailable"), k)
                                    .color(k.c.danger.fg),
                            )
                            .child(ui(reason, k).color(k.c.danger.fg))
                            .child(
                                Button::new(s.tr("common.retry"))
                                    .variant(Variant::Quiet)
                                    .size(Size::Mini)
                                    .dispatch(Action::OpenBlob(blob.into()))
                                    .build(k)
                                    .key(format!("image-retry/{}/{blob}", string(b, "block_id"))),
                            ),
                    );
                }
                ImagePresentation::Loading => {
                    attachment = attachment.child(ui(s.tr("common.loading"), k));
                }
            }
            attachments = attachments.child(attachment);
        }
        body = body.child(attachments);
    }
    paper::card(k, CardTone::Subtle, body)
        .w_full()
        .px(16.0)
        .py(12.0)
}
fn assistant(s: &State, b: &Value, k: &Kit) -> El {
    let id = string(b, "block_id");
    let streaming = yes(b, "streaming");
    let mut body = col().w_full().gap(12.0);
    if let Some(thinking) = b["thinking"].as_str().filter(|t| !t.is_empty()) {
        let key = format!("thinking/{id}");
        let open = s.expanded.contains(&key);
        let label = s.tr(if open {
            "transcript.hide_thinking"
        } else {
            "transcript.show_thinking"
        });
        body = body.child(fold(
            k,
            &key,
            label,
            open,
            ui(label, k),
            if open {
                hang(markdown_with_source(
                    s,
                    thinking,
                    streaming,
                    k,
                    Some((id, "thinking")),
                ))
            } else {
                el()
            },
        ));
    }
    if let Some(correction) = b
        .get("review_correction")
        .filter(|v| !v.is_null() && **v != Value::Bool(false))
    {
        let value = correction
            .as_str()
            .map(str::to_owned)
            .unwrap_or_else(|| serde_json::to_string_pretty(correction).unwrap_or_default());
        body = body.child(
            col()
                .w_full()
                .gap(6.0)
                .child(eyebrow(s.tr("transcript.review_correction"), k))
                .child(markdown(s, &value, false, k)),
        );
    }
    body.child(
        markdown_with_source(s, string(b, "text"), streaming, k, Some((id, "text")))
            .key(format!("markdown/{id}")),
    )
}
fn tool_kind(kind: &str) -> (&'static Icon, &'static str) {
    match kind {
        "read" => (&glyphs::FILE_TEXT, "transcript.kind_read"),
        "search" => (&glyphs::SEARCH, "transcript.kind_search"),
        "fetch" => (&glyphs::ARROW_RIGHT, "transcript.kind_fetch"),
        "think" => (&glyphs::SPARKLE, "transcript.kind_think"),
        "edit" => (&glyphs::FILE_CODE, "transcript.kind_edit"),
        "execute" => (&glyphs::FILE_CODE, "transcript.kind_execute"),
        _ => (&glyphs::FILE, "transcript.kind_other"),
    }
}

fn state_key(state: &str) -> &'static str {
    match state {
        "completed" | "done" => "transcript.state_done",
        "failed" => "transcript.state_failed",
        "blocked" => "transcript.state_blocked",
        "held" => "transcript.tool_held",
        "in_progress" | "running" => "transcript.tool_in_progress",
        "active" => "transcript.state_active",
        "cancelled" => "transcript.notice_cancel",
        "waiting" => "status.waiting",
        "idle" => "status.idle",
        _ => "transcript.state_pending",
    }
}

fn busy(state: &str) -> bool {
    matches!(state, "in_progress" | "running" | "active")
}

fn state_glyph(s: &State, state: &str, normal: &'static Icon, k: &Kit) -> El {
    let mark = if busy(state) {
        paper::status_dot(k, PillTone::Accent)
    } else if state == "failed" {
        glyph(k.glyph.circle_x, k).color(k.c.danger.fg)
    } else {
        glyph(normal, k)
    };
    el().size(14.0, 16.0)
        .center()
        .label(s.tr(state_key(state)))
        .role("img")
        .child(mark)
}

fn detail_trigger(content: El, key: String, s: &State, id: &str, k: &Kit) -> El {
    Button::new(s.tr("transcript.details"))
        .variant(Variant::Quiet)
        .size(Size::Small)
        .truncate()
        .label_with(move |_, _| content)
        .dispatch(Action::BlockDetail(id.into()))
        .build(k)
        .key(key)
}

fn tool(s: &State, b: &Value, k: &Kit, in_group: bool) -> El {
    let id = string(b, "block_id");
    let kind = string(b, "tool_kind");
    let state = string(b, "status");
    let (symbol, kind_label) = tool_kind(kind);
    let presentation = b.get("presentation").unwrap_or(b);
    let title = presentation["title"]
        .as_str()
        .unwrap_or_else(|| string(b, "title"));
    let title = if title.is_empty() {
        s.tr(kind_label)
    } else {
        title
    };
    // A subagent launch reads as its task; the host's `started in background` suffix is
    // admission bookkeeping.
    let launch = b["presentation"]["subagent"]["action"] == "run";
    let summary = if launch {
        string(b, "args_summary")
    } else {
        presentation["summary"]
            .as_str()
            .unwrap_or_else(|| string(b, "args_summary"))
    };
    // A subagent call's JSON output is its admission receipt; its own card covers it.
    let child = b["child_session_id"].as_str();
    let output = if string(b, "name") == "subagent" || child.is_some() {
        ""
    } else {
        string(b, "output")
    };
    let default_open =
        matches!(state, "held" | "failed") || !matches!(kind, "read" | "search" | "fetch");
    let closed_key = default_open.then(|| format!("tool-fold/{id}"));
    let toggle_id = closed_key.as_deref().unwrap_or(id);
    let open = default_open != s.expanded.contains(toggle_id);
    let summary_line = row()
        .center_y()
        .gap(8.0)
        .min_w(0.0)
        .shrink()
        .children(output.is_empty().then(|| state_glyph(s, state, symbol, k)))
        .child(
            text(title)
                .font(TextStyle::new(13.0, 400.0))
                .color(k.c.text_base)
                .truncate()
                .shrink(),
        )
        .children((!summary.is_empty() && summary != title).then(|| {
            text(summary)
                .font(if launch {
                    TextStyle::new(13.0, 400.0)
                } else {
                    theme::code(12.0)
                })
                .color(k.c.text_muted)
                .min_w(0.0)
                .shrink()
                .truncate()
                .help_when_truncated(summary)
        }))
        // Timing is detail: shown once the reader opens a folded run of work.
        .children(b["duration_ms"].as_u64().filter(|_| in_group).map(|ms| {
            ui(duration(s, ms), k)
                .font(TextStyle::new(12.0, 400.0).lh(18.0))
                .truncate()
        }));
    let mut top = row().w_full().center_y().gap(4.0);
    if !output.is_empty() {
        top = top.child(
            toggle(
                toggle_id,
                s.tr("transcript.output"),
                open,
                state_glyph(s, state, symbol, k),
                k,
            )
            .help(s.tr("transcript.output")),
        );
    }
    let top = top
        .child(detail_trigger(summary_line, format!("tool/{id}"), s, id, k))
        .child(el().grow(1.0))
        .children(copy(s, b, k).map(on_hover));
    let mut body = col().w_full().gap(4.0).child(top);
    if matches!(state, "failed" | "held" | "blocked" | "cancelled") {
        let tone = if state == "failed" {
            k.c.danger.fg
        } else {
            k.c.warning.fg
        };
        body = body.child(
            ui(s.tr(state_key(state)), k)
                .pl(HANG)
                .color(warning(k, tone)),
        );
    }
    if open && !output.is_empty() {
        let code = &b["exit_code"];
        let mut content = col().w_full();
        // The header earns its place only to carry the exit code.
        if code.is_number() {
            content = content
                .child(
                    header()
                        .min_h(30.0)
                        .py(2.0)
                        .child(ui(s.tr("transcript.output"), k).grow(1.0))
                        .child(exit(s, code, k)),
                )
                .child(paper::hairline_h(k));
        }
        content = content.child(
            section()
                .child(mono(output, k).key(format!("tool-output/{id}")))
                .children(
                    yes(b, "output_truncated").then(|| ui(s.tr("transcript.output_truncated"), k)),
                ),
        );
        let content = paper::card(k, CardTone::Subtle, content)
            .key(format!("tool-output-card/{id}"))
            .w_full()
            .transition(motion::disclosure(motion::of(k)));
        body = body.child(if in_group { content } else { hang(content) });
    } else if b["exit_code"].as_i64().is_some_and(|code| code != 0) {
        body = body.child(exit(s, &b["exit_code"], k).pl(HANG));
    }
    body = body.children(file_paths(s, b, k).map(|paths| paths.ml(HANG - 6.0)));
    if let Some(child) = child {
        body = body.child(
            Button::new(s.tr("transcript.subagent_open"))
                .variant(Variant::Quiet)
                .size(Size::Mini)
                .dispatch(Action::OpenChild(child.into()))
                .build(k)
                .key(format!("tool-child/{id}"))
                .ml(HANG - 6.0)
                .self_start(),
        );
    }
    body
}
/// A shell command: the command line as the heading, its folder underneath, then the output on
/// a tinted surface. Copy appears on hover; the command line opens its details.
fn command(s: &State, b: &Value, k: &Kit) -> El {
    let id = string(b, "block_id");
    let command = format!("$ {}", string(b, "command"));
    let title = detail_trigger(
        text(&command)
            .font(theme::code(12.5))
            .color(k.c.text_base)
            .shrink()
            .truncate()
            .help_when_truncated(command),
        format!("command/{id}"),
        s,
        id,
        k,
    )
    .shrink();
    let bar = header()
        .child(
            el().size(14.0, 16.0)
                .center()
                .child(if yes(b, "streaming") {
                    paper::status_dot(k, PillTone::Accent)
                } else {
                    glyph(&glyphs::FILE_CODE, k)
                }),
        )
        .child(title)
        .child(el().grow(1.0))
        .children(
            b["exit_code"]
                .is_number()
                .then(|| exit(s, &b["exit_code"], k)),
        )
        .children(copy(s, b, k).map(on_hover));
    let mut output =
        section().child(mono(string(b, "output"), k).key(format!("command-output/{id}")));
    if let Some(bytes) = b["elided_bytes"].as_u64().filter(|bytes| *bytes > 0) {
        output = output.child(
            ui(
                trf(
                    &s.locale,
                    "transcript.output_elided",
                    &[("bytes", &bytes.to_string())],
                ),
                k,
            )
            .key(format!("command-elision/{id}")),
        );
    }
    let cwd = ui(
        trf(&s.locale, "transcript.cwd", &[("path", string(b, "cwd"))]),
        k,
    )
    .px(14.0)
    .pb(8.0);
    col()
        .w_full()
        .gap(4.0)
        .child(
            paper::card(
                k,
                CardTone::Subtle,
                col()
                    .w_full()
                    .child(bar)
                    .child(cwd)
                    .child(paper::hairline_h(k))
                    .child(output),
            )
            .w_full(),
        )
        .children(file_paths(s, b, k).map(|paths| paths.ml(HANG - 2.0)))
}
fn diff(s: &State, b: &Value, k: &Kit) -> El {
    let id = string(b, "block_id");
    let mut bar = header()
        .flex_wrap()
        .child(glyph(&glyphs::FILE_CODE, k))
        .child(
            path_handle(
                s,
                string(b, "path"),
                &format!("diff-path/{id}"),
                crate::interactions::remote_window(),
                k,
            )
            .color(k.c.text_base)
            .grow(1.0)
            .min_w(100.0),
        )
        .child(
            ui(format!("+{}", b["additions"].as_u64().unwrap_or(0)), k)
                .color(warning(k, k.c.success.fg)),
        )
        .child(
            ui(format!("−{}", b["deletions"].as_u64().unwrap_or(0)), k)
                .color(warning(k, k.c.danger.fg)),
        );
    let status = match string(b, "status") {
        "added" => s.tr("transcript.diff_added").into(),
        "deleted" => s.tr("transcript.diff_deleted").into(),
        "renamed" => trf(
            &s.locale,
            "transcript.diff_renamed",
            &[("path", string(b, "old_path"))],
        ),
        _ => s.tr("transcript.diff_modified").into(),
    };
    bar = bar.child(ui(status, k));
    let (tone, body) = if let Some(state) = s.diffs.get(id) {
        let split = state.mode() == DiffMode::Split;
        let level = motion::of(k);
        let toggle_id = id.to_owned();
        bar = bar.child(
            Button::new(s.tr(if split {
                "transcript.diff_unified"
            } else {
                "transcript.diff_split"
            }))
            .variant(Variant::Quiet)
            .size(Size::Mini)
            .on_press_tx(move |s: &mut State, tx| {
                motion::reflow(level, tx);
                s.dispatch(Action::ToggleDiff(toggle_id.clone()), tx);
            })
            .build(k)
            .key(format!("diff-mode/{id}")),
        );
        let read_id = id.to_owned();
        let write_id = id.to_owned();
        let key_id = id.to_owned();
        // The kit's growable view needs a height floor inside an auto-height transcript row.
        // Keep small patches compact and scroll within the card for larger ones.
        let lines: usize = state
            .files()
            .iter()
            .enumerate()
            .map(|(index, file)| {
                2 + if state.collapsed(index) {
                    0
                } else {
                    file.hunks
                        .iter()
                        .map(|hunk| 1 + hunk.lines.len())
                        .sum::<usize>()
                }
            })
            .sum();
        let height = (lines as f32 * 22.0).clamp(100.0, 320.0);
        (
            CardTone::Raised,
            DiffView::new(
                move |s: &State| &s.diffs[&read_id],
                move |s: &mut State| s.diffs.get_mut(&write_id).expect("mounted diff state"),
            )
            .key(format!("diff/{id}"))
            .build(s, k)
            .h(height)
            .min_h(height)
            .grow(0.0)
            .on_key(move |s: &mut State, ev, tx| {
                s.diffs.get_mut(&key_id).is_some_and(|d| d.key(ev, tx))
            }),
        )
    } else {
        // A malformed patch still retains its literal source; it never vanishes from review.
        (
            CardTone::Subtle,
            section().child(mono(string(b, "patch"), k)),
        )
    };
    paper::card(
        k,
        tone,
        col()
            .w_full()
            .child(bar.children(copy(s, b, k).map(on_hover)))
            .child(paper::hairline_h(k))
            .child(body),
    )
    .w_full()
    .clip_rounded(CARD_RADIUS)
}
/// One cancellation (or other notice) presentation: the host's text is dropped where it only
/// repeats the heading, as the cancel notice's `cancelled` does. The host's machine code
/// (`client_attached`) shows only when there is no message to read instead.
fn notice(s: &State, b: &Value, k: &Kit) -> El {
    let level = string(b, "level");
    let (mark, key, color) = match level {
        "error" => ("×", "transcript.notice_error", k.c.danger.fg),
        "warning" => ("!", "transcript.notice_warning", k.c.warning.fg),
        "cancel" => ("○", "transcript.notice_cancel", k.c.text_muted),
        _ => ("i", "transcript.notice_info", k.c.text_muted),
    };
    let label = s.tr(key);
    let message = string(b, "text").trim();
    let has_message = !message.is_empty() && !message.eq_ignore_ascii_case(label);
    let code = b["code"]
        .as_str()
        .filter(|code| level != "cancel" && !has_message && !code.eq_ignore_ascii_case(message));
    let tone = if level == "error" || level == "warning" {
        warning(k, color)
    } else {
        k.c.text_muted
    };
    let body = col()
        .w_full()
        .child(
            header()
                .child(
                    el().size(14.0, 16.0)
                        .center()
                        .child(text(mark).font(TextStyle::new(12.0, 600.0)).color(color)),
                )
                .child(heading(label, k).color(tone).grow(1.0))
                .children(copy(s, b, k).map(on_hover)),
        )
        .children((has_message || code.is_some()).then(|| {
            col().w_full().child(paper::hairline_h(k)).child(
                section()
                    .children(has_message.then(|| card_markdown(s, message, k)))
                    .children(code.map(|code| ui(code, k))),
            )
        }));
    paper::card(k, CardTone::Surface, body)
        .w_full()
        .role("status")
}
/// Each answer joined in host order, then the free-text answer; the host already replaced
/// secret values with its localized provided marker.
fn resolution_answers(question: &Value) -> String {
    array(question, "answers")
        .iter()
        .filter_map(Value::as_str)
        .chain(question["other_text"].as_str())
        .collect::<Vec<_>>()
        .join(", ")
}
fn resolution_text(b: &Value) -> String {
    array(b, "questions")
        .iter()
        .map(|q| format!("{}\n{}", string(q, "prompt"), resolution_answers(q)))
        .collect::<Vec<_>>()
        .join("\n")
}
/// The host's action card: a title row, with the full source behind a disclosure. The
/// language labels the opened source; the elapsed time shows only inside an opened run.
fn code_action(s: &State, b: &Value, k: &Kit, in_group: bool) -> El {
    let id = format!("code-source/{}", string(b, "block_id"));
    let state = if string(b, "outcome") == "cancelled" {
        "cancelled"
    } else {
        string(b, "status")
    };
    let source = string(b, "source");
    let title = s.tr("transcript.code_action");
    // The host's title is `language` or `language  elapsed`.
    let caption = string(b, "title");
    let (language, elapsed) = caption.split_once("  ").unwrap_or((caption, ""));
    let summary = row()
        .center_y()
        .gap(8.0)
        .shrink()
        .min_w(0.0)
        .child(state_glyph(s, state, &glyphs::FILE_CODE, k))
        .child(heading(title, k));
    let open = !source.is_empty() && s.expanded.contains(&id);
    let language = b["language"]
        .as_str()
        .filter(|lang| !lang.is_empty())
        .unwrap_or(language);
    let bar = row()
        .center_y()
        .w_full()
        .gap(4.0)
        .child(if source.is_empty() {
            summary
        } else {
            toggle(&id, s.tr("transcript.code_source"), open, summary, k).shrink()
        })
        .child(el().grow(1.0))
        .children((in_group && !elapsed.is_empty()).then(|| ui(elapsed, k)))
        .children((!open).then(|| copy(s, b, k).map(on_hover)).flatten());
    col()
        .w_full()
        .gap(4.0)
        .child(bar)
        .children(matches!(state, "failed" | "cancelled").then(|| ui(s.tr(state_key(state)), k)))
        .children(open.then(|| {
            hang(code_card(
                (!language.is_empty()).then_some(language),
                mono(source, k).key(format!("{id}/text")),
                copy(s, b, k),
                k,
            ))
            .key(format!("code-source-card/{id}"))
            .transition(motion::disclosure(motion::of(k)))
        }))
}
fn question_resolution(s: &State, b: &Value, k: &Kit) -> El {
    let cancelled = yes(b, "cancelled");
    let bar = row()
        .w_full()
        .gap(8.0)
        .center_y()
        .child(glyph(k.glyph.check, k))
        .child(heading(s.tr("transcript.question_resolution"), k).grow(1.0))
        .children(cancelled.then(|| ui(s.tr("transcript.question_cancelled"), k)))
        .children(copy(s, b, k).map(on_hover));
    let mut answers = col().w_full().pl(HANG).gap(10.0);
    for question in array(b, "questions") {
        let answer = resolution_answers(question);
        answers = answers.child(
            col()
                .w_full()
                .gap(2.0)
                .child(ui(string(question, "prompt"), k))
                .child(if answer.is_empty() {
                    ui(s.tr("transcript.question_unanswered"), k)
                } else {
                    text(answer)
                        .font(TextStyle::new(14.0, 400.0).lh(21.0))
                        .color(k.c.text_base)
                        .wrap_anywhere()
                        .selectable(true)
                }),
        );
    }
    col().w_full().gap(6.0).child(bar).child(answers)
}
fn subagent(s: &State, b: &Value, k: &Kit) -> El {
    let id = string(b, "block_id");
    let state = string(b, "state");
    let bar = row()
        .w_full()
        .gap(8.0)
        .center_y()
        .child(state_glyph(s, state, &glyphs::SPARKLE, k))
        .child(heading(
            b["name"].as_str().unwrap_or(s.tr("transcript.subagent")),
            k,
        ))
        .children((!busy(state)).then(|| ui(s.tr(state_key(state)), k)))
        .child(el().grow(1.0))
        .child(
            Button::new(s.tr("transcript.subagent_open"))
                .variant(Variant::Quiet)
                .size(Size::Mini)
                .dispatch(Action::OpenChild(string(b, "session_id").into()))
                .build(k)
                .key(format!("subagent-open/{id}")),
        );
    let mut body = col()
        .w_full()
        .pl(HANG - 4.0)
        .gap(4.0)
        .items_start()
        .child(detail_trigger(
            text(string(b, "title"))
                .font(TextStyle::new(14.0, 400.0).lh(21.0))
                .color(k.c.text_base)
                .wrap_anywhere()
                .px(4.0)
                .py(2.0),
            format!("subagent-title/{id}"),
            s,
            id,
            k,
        ));
    if let Some(outcome) = b["outcome"].as_str() {
        body = body.child(card_markdown(s, outcome, k).pl(4.0));
    }
    col().w_full().gap(2.0).child(bar).child(body)
}
const TOKEN_FIELDS: [(&str, &str); 4] = [
    ("input_tokens", "usage.input"),
    ("output_tokens", "usage.output"),
    ("cache_read_tokens", "usage.cache_read"),
    ("cache_write_tokens", "usage.cache_write"),
];

fn grouped_count(value: u64) -> String {
    // All three chrome locales use ASCII digits and comma grouping here.
    let digits = value.to_string();
    if digits.len() <= 3 {
        return digits;
    }
    let mut result = String::with_capacity(digits.len() + (digits.len() - 1) / 3);
    for (i, ch) in digits.bytes().enumerate() {
        if i > 0 && (digits.len() - i).is_multiple_of(3) {
            result.push(',');
        }
        result.push(char::from(ch));
    }
    result
}

pub(super) fn compact_tokens(locale: &str, value: u64) -> String {
    let units: &[(u64, &str)] = match Locale::from_tag(locale).unwrap_or_default() {
        Locale::En => &[
            (1_000, "k"),
            (1_000_000, "M"),
            (1_000_000_000, "B"),
            (1_000_000_000_000, "T"),
        ],
        Locale::Zh => &[
            (10_000, "万"),
            (100_000_000, "亿"),
            (1_000_000_000_000, "万亿"),
        ],
        Locale::Ja => &[
            (10_000, "万"),
            (100_000_000, "億"),
            (1_000_000_000_000, "兆"),
        ],
    };
    for (i, &(scale, suffix)) in units.iter().enumerate().rev() {
        if value >= scale || i > 0 && value >= scale - units[i - 1].0 / 20 {
            // Round to one decimal without floating point, including promotion after rounding.
            let tenths = (u128::from(value) * 10 + u128::from(scale / 2)) / u128::from(scale);
            let whole = grouped_count((tenths / 10) as u64);
            let fraction = tenths % 10;
            return if fraction == 0 {
                format!("{whole}{suffix}")
            } else {
                format!("{whole}.{fraction}{suffix}")
            };
        }
    }
    grouped_count(value)
}

fn summary_usage(s: &State, usage: &Value, k: &Kit) -> El {
    let metric = |label: &str, value: String| {
        row()
            .w_full()
            .gap(16.0)
            .center_y()
            .child(ui(s.tr(label), k).grow(1.0).min_w(0.0))
            .child(ui(value, k).color(k.c.text_base))
    };
    let mut table = col().w_full().max_w(312.0).gap(4.0);
    for (field, label) in TOKEN_FIELDS
        .into_iter()
        .chain([("reasoning_tokens", "usage.reasoning")])
    {
        if let Some(value) = usage[field].as_u64() {
            let count = grouped_count(value);
            let shown = if field == "input_tokens" && usage["input_exact"] == false {
                format!("~{count}")
            } else {
                count
            };
            table = table.child(metric(label, shown));
        }
    }
    if let Some(used) = usage["context_used"].as_u64() {
        let used = grouped_count(used);
        let context = usage["context_size"].as_u64().map_or_else(
            || used.clone(),
            |size| {
                trf(
                    &s.locale,
                    "usage.context_meter",
                    &[("used", &used), ("size", &grouped_count(size))],
                )
            },
        );
        table = table.child(metric("usage.context", context));
    }
    table
}

/// Quiet headline metrics, with exact reported counts and the existing evidence below.
fn summary(s: &State, b: &Value, k: &Kit) -> El {
    let block = string(b, "block_id");
    let elapsed = duration(s, b["elapsed_ms"].as_u64().unwrap_or(0));
    let usage = &b["usage"];
    // Turn-summary input is the submitted message, not the full provider context. Count the
    // reported input, output and cache traffic; reasoning is part of output, context a gauge.
    let total = TOKEN_FIELDS
        .iter()
        .filter_map(|(field, _)| usage[*field].as_u64())
        .reduce(u64::saturating_add);
    let tokens = total.map(|count| {
        let compact = compact_tokens(&s.locale, count);
        let shown = if usage["input_exact"] == false {
            format!("~{compact}")
        } else {
            compact
        };
        trf(
            &s.locale,
            if count == 1 {
                "transcript.summary_token_one"
            } else {
                "transcript.summary_tokens"
            },
            &[("count", &shown)],
        )
    });
    let cost = usage["cost_usd"].as_f64().map(|cost| {
        trf(
            &s.locale,
            "transcript.summary_cost",
            &[("amount", &format!("{cost:.4}"))],
        )
    });
    let card = b.get("evidence").filter(|v| !v.is_null());
    let files = card
        .and_then(|card| card["files_changed"].as_array())
        .map(|files| {
            let count = files.len();
            trf(
                &s.locale,
                if count == 1 {
                    "transcript.summary_file_one"
                } else {
                    "transcript.summary_files"
                },
                &[("count", &grouped_count(count as u64))],
            )
        });
    let verdict = card
        .and_then(|card| card.get("done"))
        .filter(|done| !done.is_null())
        .map(|done| verdict(string(done, "verdict"), k));
    let mut caption = elapsed.clone();
    let mut accessible = trf(
        &s.locale,
        "transcript.turn_summary",
        &[("duration", &elapsed)],
    );
    for part in [tokens.as_deref(), cost.as_deref(), files.as_deref()]
        .into_iter()
        .flatten()
    {
        for line in [&mut caption, &mut accessible] {
            line.push_str(" · ");
            line.push_str(part);
        }
    }
    let mut line = row()
        .center_y()
        .gap(8.0)
        .min_w(0.0)
        .shrink()
        .child(ui(caption, k).min_w(0.0).shrink().truncate());
    if let Some((key, color)) = verdict {
        accessible.push_str(" · ");
        accessible.push_str(s.tr(key));
        line = line.child(ui(s.tr(key), k).color(warning(k, color)));
    }
    let has_breakdown =
        total.is_some() || usage["reasoning_tokens"].is_u64() || usage["context_used"].is_u64();
    if !has_breakdown && card.is_none() {
        return line.pl(HANG).py(4.0);
    }
    let id = format!("summary/{block}");
    let open = s.expanded.contains(&id);
    fold(
        k,
        &id,
        &accessible,
        open,
        line,
        if open {
            col()
                .w_full()
                .pl(HANG)
                .gap(12.0)
                .children(has_breakdown.then(|| summary_usage(s, usage, k)))
                .children(card.map(|card| evidence(s, card, block, k)))
        } else {
            el()
        },
    )
}
fn verdict(value: &str, k: &Kit) -> (&'static str, Color) {
    match value {
        "evidenced" => ("transcript.evidence_evidenced", k.c.success.fg),
        "failed" => ("transcript.evidence_failed", k.c.danger.fg),
        _ => ("transcript.evidence_unverified", k.c.warning.fg),
    }
}
fn evidence(s: &State, card: &Value, id: &str, k: &Kit) -> El {
    let mut body = col().w_full().gap(12.0);
    let group = || col().w_full().gap(4.0);
    if let Some(done) = card.get("done").filter(|v| !v.is_null()) {
        let mut proof = group()
            .child(eyebrow(s.tr("transcript.evidence_done"), k))
            .child(card_markdown(s, string(done, "condition"), k));
        for command in array(done, "proof_commands")
            .iter()
            .filter_map(Value::as_str)
        {
            proof = proof.child(mono(command, k).color(k.c.text_muted));
        }
        body = body.child(proof);
    }
    let commands = array(card, "commands");
    let mut run = group();
    if !commands.is_empty() {
        run = run.child(eyebrow(s.tr("transcript.evidence_commands"), k));
    }
    for (i, command) in commands.iter().enumerate() {
        let outcome = &command["exit"];
        let code = outcome["code"].to_string();
        let (label, color) = match string(outcome, "kind") {
            "code" => (
                trf(&s.locale, "transcript.exit_code", &[("code", &code)]),
                if outcome["code"].as_i64() == Some(0) {
                    k.c.text_muted
                } else {
                    k.c.danger.fg
                },
            ),
            "signal" => (
                trf(&s.locale, "transcript.exit_signal", &[("code", &code)]),
                k.c.danger.fg,
            ),
            "timeout" => (s.tr("transcript.exit_timeout").into(), k.c.warning.fg),
            _ => (s.tr("transcript.exit_unknown").into(), k.c.text_muted),
        };
        run = run.child(
            col()
                .key(format!("evidence-command/{id}/{i}"))
                .w_full()
                .gap(4.0)
                .child(mono(string(command, "command"), k))
                .child(
                    row()
                        .gap(6.0)
                        .flex_wrap()
                        .child(ui(label, k).color(warning(k, color)))
                        .child(ui(
                            s.tr(if yes(command, "after_last_edit") {
                                "transcript.evidence_after_edit"
                            } else {
                                "transcript.evidence_before_edit"
                            }),
                            k,
                        )),
                ),
        );
    }
    if !commands.is_empty() {
        body = body.child(run);
    }
    let files = array(card, "files_changed");
    let mut changed = group();
    if !files.is_empty() {
        changed = changed.child(eyebrow(s.tr("transcript.evidence_files"), k));
    }
    for (i, path) in files.iter().filter_map(Value::as_str).enumerate() {
        changed = changed.child(path_handle(
            s,
            path,
            &format!("evidence-path/{id}/{i}"),
            crate::interactions::remote_window(),
            k,
        ));
    }
    if !files.is_empty() {
        body = body.child(changed);
    }
    let decisions = array(card, "decisions");
    if !decisions.is_empty() {
        body = body.child(eyebrow(s.tr("transcript.evidence_decisions"), k));
    }
    for decision in decisions {
        let kind = match string(decision, "kind") {
            "default" => s.tr("transcript.decision_default"),
            "scope_cut" => s.tr("transcript.decision_scope_cut"),
            "reading" => s.tr("transcript.decision_reading"),
            "conflict" => s.tr("transcript.decision_conflict"),
            other => other,
        };
        body = body.child(
            group()
                .child(ui(kind, k))
                .child(card_markdown(s, string(decision, "decision"), k))
                .child(ui(
                    format!(
                        "{}: {}",
                        s.tr("transcript.evidence_reason"),
                        string(decision, "reason")
                    ),
                    k,
                )),
        );
    }
    paper::card(k, CardTone::Surface, body)
        .w_full()
        .px(14.0)
        .py(10.0)
}
/// A titled group of transcript facts without a card: a heading row then content indented
/// under it.
fn titled(symbol: &'static Icon, title: &str, content: El, k: &Kit) -> El {
    col()
        .w_full()
        .gap(6.0)
        .child(
            row()
                .w_full()
                .gap(8.0)
                .center_y()
                .child(glyph(symbol, k))
                .child(heading(title, k)),
        )
        .child(content)
}
fn checklist(s: &State, b: &Value, k: &Kit) -> El {
    let mut items = col().w_full().gap(2.0);
    for (i, item) in array(b, "items").iter().enumerate() {
        let state = string(item, "state");
        let done = matches!(state, "done" | "completed");
        let symbol = if done { k.glyph.check } else { k.glyph.dash };
        items = items.child(
            row()
                .key(format!("checklist/{}/{i}", string(b, "block_id")))
                .w_full()
                .py(3.0)
                .gap(8.0)
                .items_start()
                .child(state_glyph(s, state, symbol, k))
                .child(
                    text(string(item, "text"))
                        .font(TextStyle::new(14.0, 400.0).lh(20.0))
                        .color(if done { k.c.text_muted } else { k.c.text_base })
                        .wrap_anywhere()
                        .grow(1.0)
                        .min_w(0.0),
                ),
        );
    }
    titled(k.glyph.check, s.tr("transcript.checklist"), items, k)
}
fn welcome(s: &State, b: &Value, k: &Kit) -> El {
    let mut body = col()
        .w_full()
        .gap(12.0)
        .py(20.0)
        .child(
            text(s.tr("transcript.welcome"))
                .font(theme::prose(26.0, 500.0))
                .color(k.c.text_base)
                .wrap(),
        )
        .child(ui(
            trf(
                &s.locale,
                "transcript.welcome_version",
                &[("version", string(b, "version"))],
            ),
            k,
        ))
        .child(mono(string(b, "workspace_root"), k));
    // Tips naming slash commands are the TUI's; the desktop points at its palette instead.
    let mut slash = false;
    for tip in array(b, "tips").iter().filter_map(Value::as_str) {
        if names_command(tip) {
            slash = true;
        } else {
            body = body.child(markdown(s, tip, false, k));
        }
    }
    if slash {
        let keys = if cfg!(target_os = "macos") {
            "⌘K"
        } else {
            "Ctrl+K"
        };
        body = body.child(markdown(
            s,
            &trf(&s.locale, "transcript.welcome_palette", &[("keys", keys)]),
            false,
            k,
        ));
    }
    body
}
/// Whether `tip` names a slash command (`/help`): a `/` opening a word of lowercase letters
/// and dashes, so a path (`/home/alex`) does not count.
fn names_command(tip: &str) -> bool {
    tip.match_indices('/').any(|(at, _)| {
        let before = tip[..at].chars().next_back();
        let word: String = tip[at + 1..]
            .chars()
            .take_while(|c| !c.is_whitespace() && !"`”\"'),.;:".contains(*c))
            .collect();
        before.is_none_or(|c| c.is_whitespace() || "(`“\"'".contains(c))
            && word.starts_with(|c: char| c.is_ascii_lowercase())
            && word.chars().all(|c| c.is_ascii_lowercase() || c == '-')
    })
}
/// The turn as one plain line: what it is doing and for how long. Retries stay quiet until
/// one has lasted long enough to matter, then read `Reconnecting…`; a terminal provider error
/// keeps its cause. Idle with nothing to report draws nothing.
fn status(s: &State, k: &Kit) -> El {
    let status = &s.snapshot()["status"];
    let key = match string(status, "phase") {
        "planning" => "status.planning",
        "thinking" => "status.thinking",
        "answering" => "status.answering",
        "running_tool" => "status.running_tool",
        "compacting" => "status.compacting",
        "cancelling" => "status.cancelling",
        "waiting" => "status.waiting",
        _ => "status.idle",
    };
    let idle = key == "status.idle";
    // The host's intent (`Reading desktop protocol`) says more than the phase; idle has no
    // intent to report.
    let intent = status["label"]
        .as_str()
        .filter(|label| !idle && !label.trim().is_empty());
    let mut segments = vec![intent.unwrap_or(s.tr(key)).to_owned()];
    if let Some(ms) = status["elapsed_ms"].as_u64().filter(|_| !idle) {
        segments.push(duration(s, ms));
    }
    let line = segments.join(" · ");
    let recovery = &status["route_recovery"];
    let remaining = crate::recovery::remaining_ms(s.recovery_countdown.as_ref(), recovery);
    let recovery =
        crate::recovery::label(recovery, &s.locale, remaining).and_then(|(label, tone)| {
            let (short, color) = match tone {
                crate::recovery::Tone::Warning if s.retry_visible => (
                    s.tr("status.reconnecting").to_owned(),
                    warning(k, k.c.warning.fg),
                ),
                crate::recovery::Tone::Danger => (
                    label.split("  ").next().unwrap_or(&label).to_owned(),
                    warning(k, k.c.danger.fg),
                ),
                _ => return None,
            };
            Some((label, short, color))
        });
    if idle && recovery.is_none() {
        return el().w_full().h(12.0);
    }
    let mut body = row()
        .w_full()
        .py(12.0)
        .px(4.0)
        .min_w(0.0)
        .gap(6.0)
        .center_y()
        .key(key)
        .transition(motion::page(motion::of(k)))
        .children(match key {
            "status.idle" => None,
            "status.waiting" => Some(ui(&line, k).shrink().truncate().help(&line).a11y_hidden()),
            _ => Some(
                paper::ink_pulse(k, Some(&line))
                    .shrink()
                    .min_w(0.0)
                    .pr(8.0)
                    .clip_fade(0.0, 0.0, 8.0, 0.0)
                    .help(&line)
                    .a11y_hidden(),
            ),
        });
    if let Some((label, short, color)) = recovery {
        // The full diagnostic stays for assistive tech and hover.
        if !idle {
            body = body.child(ui("·", k));
        }
        body = body.child(
            ui(short, k)
                .shrink()
                .truncate()
                .key("transcript/recovery")
                .label(&label)
                .help(label)
                .color(color),
        );
    }
    col().w_full().role("status").label(line).child(body)
}

/// The local file a chip may drag out, or `None` in a window tunnelled to another machine:
/// its paths name that machine's files, and the same pathname here is unrelated local data.
fn drag_source(s: &State, path: &str, remote: bool) -> Option<PathBuf> {
    if remote {
        return None;
    }
    let base = string(&s.snapshot()["session"], "workspace_root");
    Some(if Path::new(path).is_absolute() {
        PathBuf::from(path)
    } else {
        Path::new(base).join(path)
    })
}
/// File chips are explicit drag handles, so selecting output text never starts an OS drag.
/// The platform Action owns native drag-out, including non-macOS adapters. A remote window's
/// chips are plain selectable paths.
fn path_handle(s: &State, path: &str, key: &str, remote: bool, k: &Kit) -> El {
    let chip = text(path)
        .font(theme::code(12.0))
        .color(k.c.text_muted)
        .wrap_anywhere()
        .selectable(true)
        .key(key)
        .role("group")
        .px(6.0)
        .py(4.0)
        .radius(CONTROL_RADIUS);
    let Some(local) = drag_source(s, path, remote) else {
        return chip.label(path);
    };
    let paths = vec![local];
    chip.label(format!("{}: {path}", s.tr("transcript.drag_file")))
        .hover(k.c.hover)
        .on_drag(move |s: &mut State, drag, tx| {
            if drag.phase == Phase::Down {
                drag.data = 0.0;
            }
            if drag.phase == Phase::Move
                && drag.data == 0.0
                && !drag.cancelled()
                && drag.dx.hypot(drag.dy) >= 6.0
            {
                drag.data = 1.0;
                s.dispatch(Action::DragOut(paths.clone()), tx);
            }
        })
}
const OUTPUT_PATHS_CACHE_LIMIT: usize = 512;

type OutputPathsSig = (usize, usize, u64, u64);

struct OutputPathsEntry {
    sig: OutputPathsSig,
    paths: Option<Arc<[String]>>,
}

thread_local! {
    static OUTPUT_PATHS_CACHE: RefCell<HashMap<String, OutputPathsEntry>> =
        RefCell::new(HashMap::new());
}
fn output_paths_content_hash(raw_input: &str, output: &str) -> u64 {
    let mut hasher = DefaultHasher::new();
    raw_input.len().hash(&mut hasher);
    hasher.write(raw_input.as_bytes());
    output.len().hash(&mut hasher);
    hasher.write(output.as_bytes());
    hasher.finish()
}

fn cached_output_paths(b: &Value) -> Option<Arc<[String]>> {
    let raw_input = string(b, "raw_input");
    let output = string(b, "output");
    if raw_input.is_empty() && output.is_empty() {
        return None;
    }
    let id = string(b, "block_id");
    if id.is_empty() {
        let paths: Vec<String> = output_paths(b).into_iter().collect();
        return (!paths.is_empty()).then(|| Arc::from(paths));
    }
    let sig = (
        raw_input.len(),
        output.len(),
        b["elided_bytes"].as_u64().unwrap_or(0),
        output_paths_content_hash(raw_input, output),
    );
    OUTPUT_PATHS_CACHE.with(|cache| {
        let mut cache = cache.borrow_mut();
        if let Some(entry) = cache.get(id)
            && entry.sig == sig
        {
            return entry.paths.as_ref().map(Arc::clone);
        }
        let parsed: Vec<String> = output_paths(b).into_iter().collect();
        let paths = (!parsed.is_empty()).then(|| Arc::<[String]>::from(parsed));
        if cache.len() >= OUTPUT_PATHS_CACHE_LIMIT && !cache.contains_key(id) {
            cache.clear();
        }
        cache.insert(
            id.to_owned(),
            OutputPathsEntry {
                sig,
                paths: paths.as_ref().map(Arc::clone),
            },
        );
        paths
    })
}

fn file_paths(s: &State, b: &Value, k: &Kit) -> Option<El> {
    let paths = cached_output_paths(b)?;
    let remote = crate::interactions::remote_window();
    let mut body = row().gap(6.0).flex_wrap().shrink();
    for (i, path) in paths.iter().enumerate() {
        body = body.child(path_handle(
            s,
            path,
            &format!("output-path/{}/{i}", string(b, "block_id")),
            remote,
            k,
        ));
    }
    Some(body)
}
fn output_paths(b: &Value) -> BTreeSet<String> {
    fn from_json(value: &Value, out: &mut BTreeSet<String>) {
        if let Some(object) = value.as_object() {
            for (key, value) in object {
                if matches!(
                    key.as_str(),
                    "path" | "file" | "file_path" | "old_path" | "new_path" | "cwd"
                ) {
                    if let Some(path) = value.as_str().filter(|p| !p.is_empty()) {
                        out.insert(path.to_owned());
                    }
                } else if matches!(key.as_str(), "paths" | "files") {
                    if let Some(paths) = value.as_array() {
                        for path in paths.iter().filter_map(Value::as_str) {
                            out.insert(path.to_owned());
                        }
                    }
                } else {
                    from_json(value, out);
                }
            }
        } else if let Some(values) = value.as_array() {
            for value in values {
                from_json(value, out);
            }
        }
    }
    let mut paths = BTreeSet::new();
    if let Ok(raw) = serde_json::from_str::<Value>(string(b, "raw_input")) {
        from_json(&raw, &mut paths);
    }
    for token in string(b, "output").split_whitespace() {
        let token = token.trim_matches(['`', '\'', '"', '(', ')', '[', ']', ',', ';']);
        let path = token
            .split_once(':')
            .filter(|(_, location)| {
                location
                    .chars()
                    .all(|c| c.is_ascii_digit() || matches!(c, ':' | '-' | '+'))
            })
            .map_or(token, |(path, _)| path);
        let file_extension = Path::new(path)
            .extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| {
                e.starts_with(|c: char| c.is_ascii_alphabetic())
                    && e.chars().all(|c| c.is_ascii_alphanumeric())
            });
        if !token.contains("://")
            && !path.ends_with('/')
            && !path.starts_with("//")
            && (path.starts_with('/')
                || path.starts_with("./")
                || path.starts_with("../")
                || file_extension)
        {
            paths.insert(path.to_owned());
        }
    }
    paths
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn cached_blob_failure_renders_unavailable_instead_of_loading() {
        let failure = "blob_not_found: the attachment is no longer available";
        assert!(matches!(image_presentation(Some(failure), None),
            ImagePresentation::Unavailable(reason) if reason == failure));
        assert!(matches!(
            image_presentation(None, None),
            ImagePresentation::Loading
        ));
    }

    #[test]
    fn routine_work_never_hides_failures_holds_edits_or_helpers() {
        let mut block = json!({"kind":"tool","tool_kind":"read","status":"completed"});
        assert!(routine(&block));
        for status in ["in_progress", "pending"] {
            block["status"] = json!(status);
            assert!(routine(&block), "{status}");
        }
        for status in ["failed", "held", "blocked", "cancelled"] {
            block["status"] = json!(status);
            assert!(!routine(&block), "{status}");
        }
        block["status"] = json!("completed");
        block["tool_kind"] = json!("edit");
        assert!(!routine(&block));
        block["tool_kind"] = json!("execute");
        block["exit_code"] = json!(2);
        assert!(!routine(&block));
        block["exit_code"] = json!(0);
        assert!(routine(&block));
        block["name"] = json!("subagent");
        assert!(!routine(&block));
    }

    #[test]
    fn consecutive_routine_calls_fold_into_one_summary_that_expands() {
        let mut runtime = inline(json!([
            {"block_id":"r1","kind":"tool","tool_kind":"read","status":"completed","title":"Read",
             "args_summary":"README.md","output":"README","duration_ms":95},
            {"block_id":"note","kind":"notice","level":"neutral","text":"net","visibility":"full_only"},
            {"block_id":"r2","kind":"tool","tool_kind":"read","status":"completed","title":"Read",
             "args_summary":"notes.ts","output":"NOTES","duration_ms":73},
            {"block_id":"sh","kind":"tool","tool_kind":"execute","status":"completed","title":"Ran",
             "tool_call_id":"shell_1","args_summary":"ls -la","output":"LISTING","exit_code":0,"duration_ms":155},
            {"block_id":"echo","kind":"command_output","tool_call_id":"shell_1","command":"",
             "cwd":"/w","output":"LISTING"},
            {"block_id":"code","kind":"code_action","status":"completed","title":"javascript  1.2s",
             "source":"return 1;"},
            {"block_id":"vis_tool","kind":"tool","name":"visual","tool_kind":"other","status":"completed",
             "title":"Rendered visual"},
            {"block_id":"a","kind":"assistant","text":"Done."}]));
        let drawn = texts(&runtime);
        assert!(
            drawn.iter().any(|t| t == "Read 2 files, ran a command"),
            "{drawn:?}"
        );
        for hidden in [
            "README.md",
            "LISTING",
            "0.1s",
            "javascript",
            "1.2s",
            "Rendered visual",
        ] {
            assert!(
                !drawn.iter().any(|t| t.contains(hidden)),
                "{hidden}: {drawn:?}"
            );
        }
        assert!(runtime.find("block/echo").is_none());
        assert!(runtime.find("block/code").is_none());
        assert!(runtime.find("block/vis_tool").is_none());
        runtime.update(|s, _| {
            s.expanded.insert("work/r1".into());
        });
        runtime.frame(1.0 / 60.0);
        let drawn = texts(&runtime);
        for shown in ["README.md", "notes.ts", "ls -la", "0.1s"] {
            assert!(
                drawn.iter().any(|t| t.contains(shown)),
                "{shown}: {drawn:?}"
            );
        }
        assert!(runtime.find("block/echo").is_none());
        assert!(runtime.find("block/code").is_none());

        runtime.update(|s, _| s.locale = "zh".into());
        runtime.frame(2.0 / 60.0);
        assert!(
            texts(&runtime)
                .iter()
                .any(|t| t == "读取了 2 个文件，运行了 1 条命令")
        );
    }

    #[test]
    fn a_running_group_shows_only_the_call_under_way() {
        let runtime = inline(json!([
            {"block_id":"r1","kind":"tool","tool_kind":"read","status":"completed","title":"Read",
             "args_summary":"README.md","output":"README"},
            {"block_id":"r2","kind":"tool","tool_kind":"search","status":"in_progress",
             "title":"Searching","args_summary":"TODO"}]));
        let drawn = texts(&runtime);
        assert!(drawn.iter().any(|t| t == "Searching"), "{drawn:?}");
        assert!(drawn.iter().any(|t| t == "TODO"), "{drawn:?}");
        assert!(!drawn.iter().any(|t| t.contains("README.md")), "{drawn:?}");
    }

    #[test]
    fn unknown_blocks_and_helper_bookkeeping_stay_out_of_the_inline_transcript() {
        let runtime = inline(json!([
            {"block_id":"future","kind":"workspace_audit","raw":{"message":"Future block preserved."}},
            {"block_id":"launch","kind":"tool","name":"subagent","tool_kind":"other","status":"completed",
             "title":"agent 1","args_summary":"Check the README.",
             "presentation":{"title":"agent 1","summary":"Check the README.  started in background",
             "subagent":{"name":"agent 1","action":"run","outcome":"background"}},
             "output":"{\"pending\":true}","duration_ms":590},
            {"block_id":"wait","kind":"tool","name":"subagent","tool_kind":"other",
             "status":"in_progress","title":"subagent wait","output":"subagent wait"}]));
        assert!(runtime.find("block/future").is_none());
        assert!(runtime.find("block/wait").is_none());
        assert!(runtime.find("transcript/empty").is_none());
        let drawn = texts(&runtime);
        assert!(drawn.iter().any(|t| t == "Check the README."), "{drawn:?}");
        assert!(
            !drawn.iter().any(|t| t.contains("started in background")),
            "{drawn:?}"
        );
        assert!(!drawn.iter().any(|t| t.contains("0.6s")), "{drawn:?}");
        assert!(
            !drawn.iter().any(|t| t.contains("Future block")),
            "{drawn:?}"
        );
        // The full transcript (Ctrl+O, detail) still has the record.
        let mut state = State::default();
        state.demo = true;
        let mut full = rune::Runtime::new(
            state,
            |s: &State, _: &mut rune::Cx<State>| {
                block(
                    s,
                    theme::kit(false, theme::Motion::Off),
                    &json!({"block_id":"future","kind":"workspace_audit",
                        "raw":{"message":"Future block preserved."}}),
                )
            },
            (800.0, 400.0),
            rune::Env::new(false, 1.0),
        );
        full.frame(0.0);
        assert!(full.find("block/future").is_some());
    }

    #[test]
    fn drag_paths_preserve_structured_spaces_and_strip_line_locations() {
        let block = json!({"raw_input":r#"{"path":"docs/日本語 notes.md","files":["README.md"],"nested":{"file_path":"src/main.zig"}}"#,
            "output":"src/main.zig:14-18 ./desktop/Cargo.toml /tmp/output.txt README.md https://example.com/report.md 0.16.0"});
        let paths = output_paths(&block);
        for path in [
            "docs/日本語 notes.md",
            "README.md",
            "src/main.zig",
            "./desktop/Cargo.toml",
            "/tmp/output.txt",
        ] {
            assert!(paths.contains(path), "missing {path}");
        }
        assert!(!paths.contains("https"));
        assert!(!paths.contains("https://example.com/report.md"));
        assert!(!paths.contains("0.16.0"));
    }

    #[test]
    fn copy_keeps_complete_tool_and_command_text() {
        let held = json!({"kind":"tool","title":"Held","raw_input":"{\"command\":\"false\"}","output":"first\nsecond\n第三行"});
        assert_eq!(
            block_text(&held).as_deref(),
            Some("Held\n{\"command\":\"false\"}\nfirst\nsecond\n第三行")
        );
        let diff = json!({"kind":"diff","patch":"@@ -1 +1 @@\n-old\n+new\n"});
        assert_eq!(block_text(&diff).as_deref(), Some(string(&diff, "patch")));
    }

    #[test]
    fn question_resolution_copy_keeps_prompts_answers_and_other_text() {
        let block = json!({"kind":"question_resolution","cancelled":false,"questions":[
            {"prompt":"Transport?","answers":["JSON-RPC","ACP"],"other_text":"stdio"},
            {"prompt":"API key","answers":["(provided)"]},{"prompt":"Skipped"}]});
        assert_eq!(
            block_text(&block).as_deref(),
            Some("Transport?\nJSON-RPC, ACP, stdio\nAPI key\n(provided)\nSkipped\n")
        );
    }

    fn texts(runtime: &rune::Runtime<State>) -> Vec<String> {
        runtime
            .elements()
            .into_iter()
            .filter_map(|element| element.text)
            .collect()
    }

    #[test]
    fn a_fenced_snippet_has_its_own_copy_action() {
        let runtime = inline(json!([
            {"block_id":"assistant","kind":"assistant","text":"Some prose.\n\n```zig\nconst version = 2;\n```\n\nMore prose."}
        ]));
        let drawn = texts(&runtime);
        assert!(drawn.iter().any(|value| value == "zig"));
        assert!(drawn.iter().any(|value| value == "const version = 2;"));
        assert!(runtime.find("code-copy/13").is_some());
        assert!(runtime.find("copy/assistant").is_some());
    }

    #[test]
    fn copy_is_offered_only_for_blocks_with_their_own_text() {
        let mut runtime = inline(json!([
            {"block_id":"user","kind":"user","text":"hello"},
            {"block_id":"assistant","kind":"assistant","text":"hi"},
            {"block_id":"notice","kind":"notice","level":"info","text":"note"},
            {"block_id":"tool","kind":"tool","tool_kind":"execute","status":"completed","title":"Run","output":"ok"},
            {"block_id":"summary","kind":"turn_summary","elapsed_ms":646,"usage":{"input_tokens":4,"output_tokens":3},"evidence":{"done":{"verdict":"evidenced","condition":"tests pass"}}},
            {"block_id":"plain_summary","kind":"turn_summary","elapsed_ms":300,"usage":{"input_tokens":4,"output_tokens":3}},
            {"block_id":"child","kind":"subagent","name":"agent 1","title":"Inspect","state":"running","session_id":"c"},
            {"block_id":"welcome","kind":"welcome","version":"1.0","workspace_root":"/w"}]));
        // The routine command folds into its run of work; opened, it keeps its own copy.
        runtime.update(|s, _| {
            s.expanded.insert("work/tool".into());
        });
        runtime.frame(1.0 / 60.0);
        for id in ["user", "assistant", "notice", "tool"] {
            assert!(runtime.find(&format!("copy/{id}")).is_some(), "{id}");
        }
        for id in ["summary", "child", "welcome"] {
            assert!(runtime.find(&format!("block/{id}")).is_some(), "{id}");
            assert!(runtime.find(&format!("copy/{id}")).is_none(), "{id}");
        }
        assert!(runtime.find("block/plain_summary").is_none());
        assert_eq!(
            block_text(&json!({"kind":"turn_summary","elapsed_ms":1})),
            None
        );
    }

    #[test]
    fn notices_and_welcome_tips_show_no_wire_codes_or_slash_commands() {
        let runtime = inline(json!([
            {"block_id":"attached","kind":"notice","level":"info","text":"The desktop client attached.","code":"client_attached"},
            {"block_id":"bare","kind":"notice","level":"error","text":"","code":"provider_timeout"},
            {"block_id":"welcome","kind":"welcome","version":"1.0","workspace_root":"/w",
             "tips":["Attach to an existing session.","Use /help to browse commands."]}]));
        let drawn = texts(&runtime).join("\n");
        assert!(!drawn.contains("client_attached"), "{drawn}");
        assert!(
            drawn.contains("provider_timeout"),
            "a code is all a bare notice has"
        );
        assert!(!drawn.contains("/help"), "{drawn}");
        assert!(drawn.contains("Attach to an existing session."), "{drawn}");
        assert!(names_command("Use `/model` to switch."));
        assert!(!names_command("Files live in /home/alex/projects."));
        assert!(!names_command("Read and/or write."));
    }

    #[test]
    fn an_interrupted_turn_says_cancelled_once() {
        for (locale, word) in [("en", "cancelled"), ("zh", "已取消")] {
            let mut runtime = inline(json!([]));
            runtime.state.locale = locale.into();
            runtime.state.sessions.get_mut("s").unwrap().snapshot = Some(json!({"blocks":[
                {"block_id":"a","kind":"assistant","text":"slow0 slow1"},
                {"block_id":"cancel","kind":"notice","level":"cancel","text":word,"code":"cancelled"},
                {"block_id":"summary","kind":"turn_summary","elapsed_ms":2500}],
                "status":{"phase":"idle"}}));
            runtime.frame(1.0 / 60.0);
            let said = texts(&runtime)
                .iter()
                .filter(|text| text.to_lowercase().contains(word))
                .count();
            assert_eq!(said, 1, "{locale}: {:?}", texts(&runtime));
        }
    }

    #[test]
    fn subagent_admission_receipt_is_not_printed_as_output() {
        let mut runtime = inline(json!([
            {"block_id":"sub","kind":"tool","name":"subagent","tool_kind":"other","status":"completed",
             "title":"agent 1","child_session_id":"child",
             "output":"{\"ok\":true,\"result\":null,\"error_code\":null,\"pending\":true,\"child_id\":\"iKl0R61kI9ld\",\"work_id\":\"w\"}"},
            {"block_id":"run","kind":"tool","name":"shell","tool_kind":"execute","status":"completed",
             "title":"Run","output":"RUN_OUTPUT"}]));
        runtime.update(|s, _| {
            s.expanded.insert("work/run".into());
        });
        runtime.frame(1.0 / 60.0);
        assert!(runtime.find("tool-output/sub").is_none());
        assert!(runtime.find("tool-child/sub").is_some());
        assert!(runtime.find("tool-output/run").is_some());
        assert!(
            !texts(&runtime)
                .iter()
                .any(|text| text.contains("\"pending\""))
        );
    }

    #[test]
    fn remote_windows_never_drag_out_a_local_path() {
        let runtime = inline(json!([]));
        let state = &runtime.state;
        assert_eq!(
            drag_source(state, "/home/alice/report.txt", false),
            Some(PathBuf::from("/home/alice/report.txt"))
        );
        assert_eq!(drag_source(state, "/home/alice/report.txt", true), None);
        assert_eq!(drag_source(state, "report.txt", true), None);
        for (remote, label) in [
            (false, "Drag file out: /home/alice/report.txt"),
            (true, "/home/alice/report.txt"),
        ] {
            let mut chip = rune::Runtime::new(
                remote,
                |remote: &bool, _: &mut rune::Cx<bool>| {
                    let mut state = State::default();
                    state.demo = true;
                    path_handle(
                        &state,
                        "/home/alice/report.txt",
                        "chip",
                        *remote,
                        theme::kit(false, theme::Motion::Off),
                    )
                },
                (400.0, 100.0),
                rune::Env::new(false, 1.0),
            );
            chip.frame(0.0);
            let element = chip
                .elements()
                .into_iter()
                .find(|e| e.key.as_deref() == Some("chip"))
                .unwrap();
            assert_eq!(element.label.as_deref(), Some(label));
        }
    }

    fn inline(blocks: Value) -> rune::Runtime<State> {
        let mut state = State::default();
        state.demo = true;
        state.active = Some("s".into());
        state.sessions.entry("s".into()).or_default().snapshot = Some(json!({"blocks": blocks}));
        let mut runtime = rune::Runtime::new(
            state,
            |s: &State, _: &mut rune::Cx<State>| render(s, theme::kit(false, theme::Motion::Off)),
            (1100.0, 1400.0),
            rune::Env {
                system_dark: false,
                scale: 1.0,
            },
        );
        runtime.frame(0.0);
        runtime
    }

    #[test]
    fn inline_transcript_omits_full_only_notices_and_keeps_default_visible() {
        let runtime = inline(json!([
            {"block_id":"hidden","kind":"notice","level":"info","text":"Detail","visibility":"full_only"},
            {"block_id":"default","kind":"notice","level":"info","text":"Default"},
            {"block_id":"both","kind":"notice","level":"info","text":"Both","visibility":"compact_and_full"}]));
        assert!(runtime.find("block/hidden").is_none());
        assert!(runtime.find("block/default").is_some());
        assert!(runtime.find("block/both").is_some());
        assert!(runtime.find("transcript/empty").is_none());

        let only_hidden = inline(json!([
            {"block_id":"hidden","kind":"notice","level":"info","text":"Detail","visibility":"full_only"}]));
        assert!(only_hidden.find("block/hidden").is_none());
        assert!(only_hidden.find("transcript/empty").is_some());
    }

    #[test]
    fn checklists_stay_in_the_full_transcript_and_out_of_inline_conversation() {
        let inline = inline(json!([
            {"kind":"checklist","block_id":"plan","items":[{"state":"active","text":"Verify the build"}]}
        ]));
        assert!(inline.find("block/plan").is_none());
        assert!(inline.find("transcript/empty").is_some());

        let mut full = rune::Runtime::new(
            inline.state,
            |s: &State, _: &mut rune::Cx<State>| {
                super::super::inspector::detail(s, theme::kit(false, theme::Motion::Off))
            },
            (1100.0, 1400.0),
            rune::Env::new(false, 1.0),
        );
        full.frame(0.0);
        assert!(full.find("detail-block-plan").is_some());
        assert!(full.find("copy/plan").is_none());
        assert!(texts(&full).iter().any(|text| text == "Verify the build"));
    }

    #[test]
    fn turn_summary_localizes_totals_and_discloses_exact_counts_and_evidence() {
        let mut runtime = inline(json!([{
            "kind":"turn_summary","block_id":"done","elapsed_ms":5200,
            "usage":{"input_tokens":10410,"input_exact":true,"output_tokens":1200,
                     "cache_read_tokens":650,"cache_write_tokens":40,"reasoning_tokens":888,
                     "context_used":90000,"context_size":200000,"cost_usd":0.00471},
            "evidence":{"done":{"condition":"Tests passed.","verdict":"evidenced"},
                        "files_changed":["src/main.rs"]}
        }]));
        let caption = |runtime: &rune::Runtime<State>| texts(runtime).join("\n");
        assert!(caption(&runtime).contains("5.2s · 12.3k tokens · $0.0047 · 1 file changed"));
        assert!(!caption(&runtime).contains("Cache read"));
        assert!(!caption(&runtime).contains("Tests passed."));

        let (x, y) = runtime.find("toggle/summary/done").unwrap();
        runtime.pointer_down(x, y);
        runtime.pointer_up(x, y);
        runtime.frame(1.0 / 60.0);
        let open = caption(&runtime);
        for expected in ["10,410", "Cache read", "90,000 of 200,000", "Tests passed."] {
            assert!(open.contains(expected), "missing {expected:?}: {open}");
        }

        runtime.update(|s, _| s.locale = "zh-CN".into());
        runtime.frame(2.0 / 60.0);
        let zh = caption(&runtime);
        assert!(
            zh.contains("5.2 秒 · 1.2万 令牌 · US$0.0047 · 更改了 1 个文件"),
            "{zh}"
        );
        assert!(zh.contains("缓存读取"), "{zh}");
    }

    #[test]
    fn compact_tokens_round_at_unit_boundaries_without_excess_precision() {
        for (locale, count, expected) in [
            ("en", 0, "0"),
            ("en", 999, "999"),
            ("en", 1000, "1k"),
            ("en", 12_349, "12.3k"),
            ("en", 999_950, "1M"),
            ("zh", 9876, "9,876"),
            ("zh-Hans", 12_349, "1.2万"),
            ("ja", 99_999_500, "1億"),
        ] {
            assert_eq!(compact_tokens(locale, count), expected, "{locale} {count}");
        }
    }

    #[test]
    fn command_tail_elision_marker_is_visible_only_for_an_omitted_prefix() {
        for locale in ["en", "zh", "ja"] {
            for bytes in [0, 123] {
                let mut runtime = inline(json!([{
                    "block_id":"command", "kind":"command_output", "command":"cat output.txt",
                    "cwd":"/workspace", "output":"KEPT_COMMAND_TAIL", "elided_bytes":bytes,
                    "streaming":false
                }]));
                runtime.state.locale = locale.into();
                runtime.frame(1.0 / 60.0);
                assert_eq!(runtime.find("command-elision/command").is_some(), bytes > 0);
                assert!(runtime.find("command-output/command").is_some());
            }
        }
    }

    fn accessible_name(node: &Value, key: &str) -> Option<String> {
        if node["key"] == key {
            return node["name"].as_str().map(str::to_owned);
        }
        array(node, "children")
            .iter()
            .find_map(|child| accessible_name(child, key))
    }

    #[test]
    fn status_row_is_intent_and_time_with_retries_quiet_until_they_last() {
        let mut runtime = inline(json!([]));
        let recovery = json!({"kind":"auto_retry","cause":"provider_unavailable",
            "action":"retrying_request","failed_attempt":12,"attempt_limit":10,
            "diagnostic":"fake internal error","retry_after_ms":3000,"published_at_ms":123});
        runtime.update(|s, _| {
            s.sessions.get_mut("s").unwrap().snapshot = Some(json!({"blocks":[],
                "status":{"phase":"running_tool","label":"Reading desktop protocol","step":2,
                "elapsed_ms":1200,"route_recovery":recovery}}));
        });
        runtime.frame(1.0 / 60.0);
        let line = texts(&runtime).join("\n");
        assert!(line.contains("Reading desktop protocol · 1.2s"), "{line}");
        assert!(!line.contains("Step"), "{line}");
        assert!(runtime.find("transcript/recovery").is_none());

        // A retry that has lasted (app::poll sets `retry_visible`) reads as reconnecting; the
        // full diagnostic stays for assistive tech.
        runtime.update(|s, _| s.retry_visible = true);
        runtime.frame(2.0 / 60.0);
        assert!(texts(&runtime).iter().any(|t| t == "Reconnecting…"));
        assert_eq!(
            accessible_name(&runtime.accessibility_json(), "transcript/recovery").as_deref(),
            Some("⚠ Provider unavailable  fake internal error  retrying request in 3s")
        );

        runtime.update(|s, _| {
            s.locale = "zh".into();
            s.retry_visible = false;
            s.sessions.get_mut("s").unwrap().snapshot = Some(json!({"blocks":[],
                "status":{"phase":"idle","route_recovery":{"kind":"terminal_provider_error",
                "cause":"provider_unavailable","failed_attempt":12,"attempt_limit":10,
                "diagnostic":"fake internal error"}}}));
        });
        runtime.frame(3.0 / 60.0);
        assert_eq!(
            accessible_name(&runtime.accessibility_json(), "transcript/recovery").as_deref(),
            Some("⚠ 提供方不可用  fake internal error  已停止，已尝试 12 次")
        );

        runtime.update(|s, _| {
            s.sessions.get_mut("s").unwrap().snapshot =
                Some(json!({"blocks":[],"status":{"phase":"idle","label":"idle"}}));
        });
        runtime.frame(4.0 / 60.0);
        assert!(runtime.find("transcript/recovery").is_none());
        assert!(!texts(&runtime).iter().any(|t| t == "idle" || t == "就绪"));
    }

    #[test]
    fn cached_output_paths_reuses_arc_and_invalidates_on_content_or_elision_change() {
        let mut block = json!({
            "block_id": "cache-test-block",
            "raw_input": "{\"path\":\"src/main.rs\"}",
            "output": "wrote src/lib.rs"
        });
        let first = cached_output_paths(&block).expect("expected paths");
        let second = cached_output_paths(&block).expect("expected cached paths");
        assert!(Arc::ptr_eq(&first, &second));
        assert_eq!(first.as_ref(), &["src/lib.rs", "src/main.rs"][..]);

        block["output"] = json!("wrote src/lib.rs and src/app.rs");
        let updated = cached_output_paths(&block).expect("expected updated paths");
        assert!(!Arc::ptr_eq(&first, &updated));
        assert_eq!(
            updated.as_ref(),
            &["src/app.rs", "src/lib.rs", "src/main.rs"][..]
        );

        block["elided_bytes"] = json!(128);
        let rolled = cached_output_paths(&block).expect("expected invalidated paths");
        assert!(!Arc::ptr_eq(&updated, &rolled));
    }

    #[test]
    fn transcript_render_memoizes_fences_and_spans_across_frames_streaming_and_themes() {
        highlight::reset_caches_for_test();
        let light = theme::kit(false, theme::Motion::Off);
        let dark = theme::kit(true, theme::Motion::Off);

        let block0_text = "First turn:\r\n\r\n```zig\r\nconst a: u32 = 1;\r\n```\r\n\r\n```rust\nfn one() -> usize { 1 }\n```\n";
        let block1_text = "Second turn:\n\n```zig\nconst b: u32 = 2;\n```\n\n```rust\nfn two() -> usize { 2 }\n```\n";
        let block2_text = "Third turn:\n\n```zig\nconst c: u32 = 3;\n```\n\n```rust\nfn three() -> usize { 3 }\n```\n";
        let stream_initial = "Active turn:\n\n```zig\nconst s0: u32 = 0;\n";

        let mut state = State::default();
        state.demo = true;
        state.active = Some("memo".into());
        state.sessions.entry("memo".into()).or_default().snapshot = Some(json!({
            "blocks": [
                {"block_id": "b0", "kind": "assistant", "text": block0_text, "streaming": false},
                {"block_id": "b1", "kind": "assistant", "text": block1_text, "streaming": false},
                {"block_id": "b2", "kind": "assistant", "text": block2_text, "streaming": false},
                {"block_id": "active", "kind": "assistant", "text": stream_initial, "streaming": true},
            ]
        }));

        // Frame 1 (cold): 4 blocks with fences, 7 fenced code snippets total.
        let _ = render(&state, light);
        assert_eq!(highlight::fence_compute_count(), 4);
        assert_eq!(highlight::spans_compute_count(), 7);

        // Frame 2 (unchanged): 0 new fence scans and 0 new syntax highlighting runs.
        let _ = render(&state, light);
        assert_eq!(highlight::fence_compute_count(), 4);
        assert_eq!(highlight::spans_compute_count(), 7);

        // Frame 3 (streaming delta on active block only): only the active block recomputes.
        state
            .sessions
            .get_mut("memo")
            .unwrap()
            .snapshot
            .as_mut()
            .unwrap()["blocks"][3]["text"] =
            json!("Active turn:\n\n```zig\nconst s0: u32 = 0;\nconst s1: u32 = 1;\n");
        let _ = render(&state, light);
        assert_eq!(highlight::fence_compute_count(), 5);
        assert_eq!(highlight::spans_compute_count(), 8);

        // Frame 4 (toggle light -> dark): fences remain cached, spans recompute for dark palette.
        let _ = render(&state, dark);
        assert_eq!(highlight::fence_compute_count(), 5);
        assert_eq!(highlight::spans_compute_count(), 15);

        // Frame 5 (unchanged under dark theme): both caches hit with 0 new computes.
        let _ = render(&state, dark);
        assert_eq!(highlight::fence_compute_count(), 5);
        assert_eq!(highlight::spans_compute_count(), 15);

        // Copy resolution stays byte-exact (including CRLF) and reuses the warm fence cache.
        let block0 = &state.snapshot()["blocks"][0];
        let zig_start = block0_text.find("```zig").unwrap();
        assert_eq!(
            block_fence_text(block0, "text", zig_start).as_deref(),
            Some("const a: u32 = 1;\r\n")
        );
        assert_eq!(highlight::fence_compute_count(), 5);
    }

    #[test]
    #[ignore = "repeatable multi-block transcript render benchmark"]
    fn bench_transcript_render_multi_block_fixture() {
        use std::time::Instant;

        let mut blocks = Vec::with_capacity(41);
        let mut raw_texts = Vec::with_capacity(40);
        for i in 0..40 {
            let mut zig_body = String::from("const std = @import(\"std\");\n");
            for line in 0..36 {
                zig_body.push_str(&format!(
                    "pub fn worker_{i}_{line}(val: u64) u64 {{ return val * {mul} + {line}; }}\n",
                    mul = (line % 7) + 2,
                ));
            }
            let mut rust_body = String::new();
            for line in 0..24 {
                rust_body.push_str(&format!(
                    "pub fn helper_{i}_{line}(xs: &[u64]) -> u64 {{ xs.iter().copied().sum::<u64>() + {line} }}\n"
                ));
            }
            let text = format!(
                "### Turn {i}\n\nHere is the updated handler and helper for module `{i}`:\n\n\
                 ```zig\n{zig_body}```\n\n\
                 And the Rust desktop consumer:\n\n\
                 ```rust\n{rust_body}```\n"
            );
            raw_texts.push(text.clone());
            blocks.push(json!({
                "block_id": format!("hist-{i}"),
                "kind": "assistant",
                "text": text,
                "streaming": false,
            }));
        }
        blocks.push(json!({
            "block_id": "active-stream",
            "kind": "assistant",
            "text": "Streaming response:\n\n```zig\nconst x: u32 = 0;\n",
            "streaming": true,
        }));

        let mut state = State::default();
        state.demo = true;
        state.active = Some("bench".into());
        state.sessions.entry("bench".into()).or_default().snapshot =
            Some(json!({ "blocks": blocks }));
        let kit = theme::kit(false, theme::Motion::Off);

        // Direct fence + span highlighting pass across 40 historical blocks (uncached vs cached).
        let frames = 60;
        let hl_uncached_start = Instant::now();
        for _ in 0..frames {
            highlight::reset_caches_for_test();
            for text in &raw_texts {
                for fence in highlight::standalone_fences(text) {
                    let code = fence.body.trim_end_matches(['\n', '\r']);
                    let lang = (!fence.language.is_empty()).then_some(fence.language);
                    let _ = std::hint::black_box(highlight::spans(lang, code, kit));
                }
            }
        }
        let hl_uncached_ms = hl_uncached_start.elapsed().as_secs_f64() * 1000.0 / frames as f64;

        let hl_cached_start = Instant::now();
        for _ in 0..frames {
            for text in &raw_texts {
                for fence in highlight::standalone_fences(text) {
                    let code = fence.body.trim_end_matches(['\n', '\r']);
                    let lang = (!fence.language.is_empty()).then_some(fence.language);
                    let _ = std::hint::black_box(highlight::spans(lang, code, kit));
                }
            }
        }
        let hl_cached_ms = hl_cached_start.elapsed().as_secs_f64() * 1000.0 / frames as f64;

        // Warm up rune-kit's internal parse_cached, then measure full transcript::render
        // without our highlight caches vs with our highlight caches.
        let _ = render(&state, kit);

        let uncached_render_start = Instant::now();
        for _ in 0..frames {
            highlight::reset_caches_for_test();
            let _ = std::hint::black_box(render(&state, kit));
        }
        let uncached_render_ms =
            uncached_render_start.elapsed().as_secs_f64() * 1000.0 / frames as f64;

        // Steady-state frames (typing/scrolling with unchanged blocks, caches warm).
        let steady_start = Instant::now();
        for _ in 0..frames {
            let _ = std::hint::black_box(render(&state, kit));
        }
        let steady_ms = steady_start.elapsed().as_secs_f64() * 1000.0 / frames as f64;

        // Streaming frames (only the active block grows each frame, caches warm).
        let stream_start = Instant::now();
        for step in 0..frames {
            if let Some(snapshot) = state
                .sessions
                .get_mut("bench")
                .and_then(|store| store.snapshot.as_mut())
                && let Some(arr) = snapshot["blocks"].as_array_mut()
                && let Some(last) = arr.last_mut()
            {
                let mut text = last["text"].as_str().unwrap_or("").to_owned();
                text.push_str(&format!("const v{step}: u32 = {step};\n"));
                last["text"] = json!(text);
            }
            let _ = std::hint::black_box(render(&state, kit));
        }
        let stream_ms = stream_start.elapsed().as_secs_f64() * 1000.0 / frames as f64;

        println!(
            "BENCH_RESULT hl_uncached_ms={hl_uncached_ms:.3} hl_cached_ms={hl_cached_ms:.3} render_uncached_ms={uncached_render_ms:.3} render_steady_ms={steady_ms:.3} render_stream_ms={stream_ms:.3}"
        );
    }
}
