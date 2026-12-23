//! First-run checklist for the empty main pane: choose a workspace, connect a model
//! provider, send a first prompt. Each step reads its checked state from the daemon's own
//! data and has one direct action; the list leaves once every step is done.
use rune::{El, FileDialogOptions, Tx, col, el, icon, row, text};
use rune_kit::Kit;
use serde_json::Value;

use super::paper::{self, Button, CardTone, PillTone, Variant};
use crate::app::{Action, State};
use crate::theme;

/// The workspace a new session opens in (shared with the new-session dialog).
const WORKSPACE: &str = "ui:workspace";
/// Recent folders offered beside the folder picker.
const RECENTS: usize = 3;
/// Step markers: a quiet disc, or a filled check once done.
const MARK: f32 = 20.0;

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Progress {
    pub workspace: bool,
    pub provider: bool,
    pub prompt: bool,
}

fn chosen_workspace(s: &State) -> Option<&str> {
    s.selected
        .get(WORKSPACE)
        .and_then(|values| values.first())
        .map(String::as_str)
        .filter(|path| !path.is_empty())
}

/// Folders of earlier sessions, most recent first.
fn recents(s: &State) -> Vec<&str> {
    let mut recent: Vec<(&str, i64)> = Vec::new();
    for session in s.daemon.sessions.values() {
        let Some(root) = session["workspace_root"].as_str().filter(|r| !r.is_empty()) else {
            continue;
        };
        let at = session["updated_at_ms"].as_i64().unwrap_or(0);
        match recent.iter_mut().find(|(r, _)| *r == root) {
            Some(entry) => entry.1 = entry.1.max(at),
            None => recent.push((root, at)),
        }
    }
    recent.sort_by_key(|(_, at)| std::cmp::Reverse(*at));
    recent.into_iter().map(|(root, _)| root).collect()
}

/// Whether a provider has a usable credential: the session's `credential_ready` when one is
/// attached, else any configured provider whose credential resolves or is not needed.
fn provider_ready(s: &State) -> bool {
    if let Some(ready) = s.snapshot()["config"]["credential_ready"].as_bool() {
        return ready;
    }
    s.providers["providers"]
        .as_array()
        .into_iter()
        .flatten()
        .any(|provider| {
            matches!(
                provider["credential"].as_str(),
                Some("ready" | "not_required")
            )
        })
}

pub(crate) fn progress(s: &State) -> Progress {
    Progress {
        workspace: chosen_workspace(s).is_some() || !recents(s).is_empty(),
        provider: provider_ready(s),
        prompt: s
            .daemon
            .sessions
            .values()
            .any(|session| session["history_len"].as_u64().unwrap_or(0) > 0),
    }
}

fn choose(s: &mut State, folder: String) {
    s.selected.insert(WORKSPACE.into(), vec![folder]);
}

fn mark(k: &Kit, n: u8, done: bool) -> El {
    let disc = el()
        .size(MARK, MARK)
        .radius(MARK / 2.0)
        .center()
        .a11y_hidden();
    if done {
        disc.fill(k.c.success.fg)
            .child(icon(k.glyph.check_small, 13.0).color(theme::paper(k.dark).raised))
    } else {
        disc.fill(k.c.pressed).child(
            text(n.to_string())
                .font(k.ty.text_small_medium)
                .color(k.c.text_base),
        )
    }
}

fn step(s: &State, k: &Kit, n: u8, done: bool, title: &str, detail: &str, action: El) -> El {
    let state = s.tr(if done {
        "onboarding.done"
    } else {
        "onboarding.todo"
    });
    row()
        .key(format!("onboarding-step-{n}"))
        .role("listitem")
        .label(format!("{title}: {state}"))
        .w_full()
        .gap(12.0)
        .items_start()
        .py(10.0)
        .child(mark(k, n, done).mt(1.0))
        .child(
            col()
                .grow(1.0)
                .min_w(0.0)
                .gap(8.0)
                .child(
                    col()
                        .w_full()
                        .gap(2.0)
                        .child(
                            text(title)
                                .font(k.ty.ui_medium)
                                .color(if done { k.c.text_muted } else { k.c.text_base })
                                .wrap()
                                .w_full(),
                        )
                        .child(
                            text(detail)
                                .font(k.ty.text_small)
                                .color(k.c.text_muted)
                                .wrap()
                                .w_full(),
                        ),
                )
                .child(action),
        )
}

fn workspace_action(s: &State, k: &Kit) -> El {
    let chosen = chosen_workspace(s);
    let mut actions = row().w_full().gap(6.0).center_y().flex_wrap().child(
        Button::new(s.tr("workspace.choose"))
            .variant(Variant::Secondary)
            .icon(&rune_kit::glyphs::FOLDER_OPEN)
            .on_press_tx(|_: &mut State, tx: &mut Tx| {
                tx.open_folder(
                    FileDialogOptions::default(),
                    |s: &mut State, result, _: &mut Tx| match result {
                        Ok(Some(folder)) => choose(s, folder.to_string_lossy().into_owned()),
                        Ok(None) => {}
                        Err(error) => s.error = Some(error.0),
                    },
                )
            })
            .build(k)
            .key("onboarding-choose-folder"),
    );
    for root in recents(s).into_iter().take(RECENTS) {
        let picked = chosen == Some(root);
        let owned = root.to_owned();
        let name = std::path::Path::new(root)
            .file_name()
            .and_then(|name| name.to_str())
            .unwrap_or(root);
        actions = actions.child(
            Button::new(name)
                .variant(if picked {
                    Variant::Secondary
                } else {
                    Variant::Quiet
                })
                .icon(&rune_kit::glyphs::FOLDER)
                .help(root.to_owned())
                .on_press(move |s: &mut State| choose(s, owned.clone()))
                .build(k)
                .key(format!("onboarding-recent-{root}")),
        );
    }
    let mut column = col().w_full().gap(4.0).child(actions);
    if let Some(path) = chosen {
        column = column.child(
            text(path)
                .font(theme::code(12.0))
                .color(k.c.text_muted)
                .truncate_head()
                .w_full()
                .key("onboarding-workspace-path"),
        );
    }
    column
}

/// The checklist, or `None` once every step is done.
pub(crate) fn checklist(s: &State, k: &Kit) -> Option<El> {
    let done = progress(s);
    if done.workspace && done.provider && done.prompt {
        return None;
    }
    let provider_action = if done.provider {
        Button::new(s.tr("onboarding.manage_providers"))
            .variant(Variant::Secondary)
            .on_press_tx(|s: &mut State, tx| s.dispatch(Action::Surface("settings".into()), tx))
            .build(k)
            .key("onboarding-providers")
    } else {
        Button::new(s.tr("onboarding.add_provider"))
            .variant(Variant::Secondary)
            .on_press_tx(|s: &mut State, tx| s.dispatch(Action::Surface("provider_add".into()), tx))
            .build(k)
            .key("onboarding-add-provider")
    };
    let start = Button::new(s.tr("onboarding.start"))
        .variant(if done.workspace && done.provider {
            Variant::Primary
        } else {
            Variant::Secondary
        })
        .on_press_tx(|s: &mut State, tx| {
            s.composer.focused = true;
            s.dispatch(Action::Create, tx);
        })
        .build(k)
        .key("onboarding-start");
    let total = [done.workspace, done.provider, done.prompt]
        .iter()
        .filter(|step| **step)
        .count();
    Some(
        col()
            .key("onboarding")
            .role("group")
            .label(s.tr("onboarding.title"))
            .w_full()
            .gap(4.0)
            .pt(12.0)
            .child(paper::page_header(
                k,
                s.tr("onboarding.title"),
                None,
                Some(
                    paper::pill(
                        k,
                        PillTone::Neutral,
                        crate::i18n::trf(
                            &s.locale,
                            "onboarding.count",
                            &[("done", &total.to_string()), ("total", "3")],
                        ),
                    )
                    .role("status"),
                ),
            ))
            .child(
                paper::card(
                    k,
                    CardTone::Surface,
                    col()
                        .role("list")
                        .label(s.tr("onboarding.title"))
                        .w_full()
                        .child(step(
                            s,
                            k,
                            1,
                            done.workspace,
                            s.tr("onboarding.workspace"),
                            s.tr("onboarding.workspace_detail"),
                            workspace_action(s, k),
                        ))
                        .child(paper::hairline_h(k))
                        .child(step(
                            s,
                            k,
                            2,
                            done.provider,
                            s.tr("onboarding.provider"),
                            s.tr(if done.provider {
                                "onboarding.provider_ready"
                            } else {
                                "onboarding.provider_detail"
                            }),
                            row().child(provider_action),
                        ))
                        .child(paper::hairline_h(k))
                        .child(step(
                            s,
                            k,
                            3,
                            done.prompt,
                            s.tr("onboarding.prompt"),
                            s.tr("onboarding.prompt_detail"),
                            row().child(start),
                        )),
                )
                .padding(12.0),
            ),
    )
}

/// Demo scenes (`fixtures.rs`): `fresh` is a new profile (no sessions, no usable provider);
/// `partial` has a chosen folder and a ready provider, waiting for the first prompt.
pub(crate) fn demo(s: &mut State, scene: &str) {
    s.active = None;
    s.surface = "transcript".into();
    s.daemon.sessions.clear();
    s.sessions.clear();
    s.composer.clear();
    if scene == "partial" {
        choose(s, "/home/alex/projects/reirin".into());
    } else {
        s.selected.remove(WORKSPACE);
        if let Some(providers) = s.providers["providers"].as_array_mut() {
            providers.retain(|provider| provider["credential"] == "missing");
        }
        if s.providers.is_null() {
            s.providers = serde_json::json!({"providers": Vec::<Value>::new()});
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn steps_check_from_the_daemon_data() {
        let mut s = State::default();
        assert_eq!(
            progress(&s),
            Progress {
                workspace: false,
                provider: false,
                prompt: false
            }
        );
        s.providers = json!({"providers":[{"credential":"missing"},{"credential":"not_required"}]});
        choose(&mut s, "/work".into());
        assert_eq!(
            progress(&s),
            Progress {
                workspace: true,
                provider: true,
                prompt: false
            }
        );
        s.daemon.sessions.insert(
            "a".into(),
            json!({"workspace_root":"/work","history_len":2,"updated_at_ms":1}),
        );
        assert!(progress(&s).prompt);
        assert!(checklist(&s, theme::kit(false, theme::Motion::Off)).is_none());
    }
}
