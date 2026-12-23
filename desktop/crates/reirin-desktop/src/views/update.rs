//! The daemon's update offer as one quiet row in the sidebar footer, never a dialog and never
//! in the conversation. `_reirin/daemon/status` and `update_changed` keep
//! `State::daemon.update` current; the row's menu answers through `_reirin/update/respond`.
use rune::{El, Tx, col, row, text};
use rune_kit::{Kit, Menu, MenuItem, Placement};
use serde_json::{Value, json};

use super::paper::{self, PillTone};
use crate::app::{Action, State};
use crate::i18n::trf;
use crate::theme::Paper;

pub(crate) const STATUS: &str = "_reirin/daemon/status";
pub(crate) const RESPOND: &str = "_reirin/update/respond";
/// The open state of the row's menu, in `State::expanded`.
pub(crate) const MENU: &str = "update:menu";

/// Records the daemon's `UpdateStatus`; anything else (an old daemon without one) is no offer.
pub(crate) fn apply(s: &mut State, update: &Value) {
    if update.is_object() {
        s.daemon.update = update.clone();
    }
}

/// A refused answer shows on the row in place of the version; the offer stays answerable.
pub(crate) fn fail(s: &mut State, method: &str, message: &str) -> bool {
    if method != RESPOND {
        return false;
    }
    s.error_code = None;
    s.fields
        .insert(ERROR.into(), rune::TextEdit::new(message.to_owned()));
    true
}

const ERROR: &str = "update:error";

fn respond(choice: &'static str) -> impl Fn(&mut State, &mut Tx) + 'static {
    move |s: &mut State, tx: &mut Tx| {
        s.expanded.remove(MENU);
        s.fields.remove(ERROR);
        s.dispatch(
            Action::Request {
                method: RESPOND.into(),
                params: json!({ "choice": choice }),
            },
            tx,
        );
    }
}

/// The footer row while an update is offered, installing or failed; `None` otherwise.
pub(crate) fn sidebar_row(s: &State, k: &Kit, _p: Paper, layer: &mut Vec<El>) -> Option<El> {
    let update = &s.daemon.update;
    let state = update["state"].as_str()?;
    let version = update["available_version"].as_str().unwrap_or("");
    let pending = s.in_flight.contains(RESPOND);
    let error = s
        .fields
        .get(ERROR)
        .map(|e| e.text.as_str())
        .filter(|e| !e.is_empty());
    let (title, tone) = match state {
        "available" => (s.tr("update.available"), PillTone::Accent),
        "installing" => (s.tr("update.installing"), PillTone::Accent),
        "installed" => (s.tr("update.installed"), PillTone::Success),
        "failed" => (s.tr("update.failed"), PillTone::Danger),
        _ => return None,
    };
    let open = s.expanded.contains(MENU);
    let answerable = matches!(state, "available" | "failed") && !pending;
    // Keep the title visible in the narrow footer; the version heads the menu instead.
    let mut copy = col().grow(1.0).min_w(0.0).child(
        text(title)
            .font(k.ty.ui_compact)
            .color(k.c.text_base)
            .wrap(),
    );
    if let Some(error) = error {
        copy = copy.child(text(error).font(k.ty.small).color(k.c.danger.fg).wrap());
    }
    let content = row()
        .grow(1.0)
        .min_w(0.0)
        .gap(8.0)
        .center_y()
        .child(paper::status_dot(k, tone))
        .child(copy);
    if !answerable {
        return Some(content.px(8.0).py(4.0).role("status").key("sidebar-update"));
    }
    let trigger = paper::list_row(k, open, content)
        .key("sidebar-update")
        .role("button")
        .label(title)
        .focusable(true)
        .expanded(open)
        .on_press(|s: &mut State| {
            if !s.expanded.remove(MENU) {
                s.expanded.insert(MENU.into());
            }
        });
    let mut menu = Menu::new("update-menu")
        .open(open)
        .placement(Placement::TopStart)
        .min_width(200.0);
    if !version.is_empty() {
        menu = menu.group_label(trf(&s.locale, "update.version", &[("version", version)]));
    }
    let menu = menu
        .on_close(|s: &mut State| {
            s.expanded.remove(MENU);
        })
        .trigger(trigger)
        .item(MenuItem::new(s.tr("update.install")).on_select_tx(respond("install")))
        .item(MenuItem::new(s.tr("update.later")).on_select_tx(respond("later")))
        .item(MenuItem::new(s.tr("update.skip")).on_select_tx(respond("skip")));
    Some(super::motion::menu(k, menu, layer))
}
