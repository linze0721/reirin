//! The window: session navigation, toolbar, reading surface and optional inspector.
//! Everything shown comes from the daemon stores and the active snapshot; every control acts
//! through `State::dispatch`.
//!
//! Layout follows the shell's measured width ([`ShellLayout`]): below 800 points both side
//! panes are overlay drawers; from 800 the sidebar docks when the sheet keeps
//! [`MIN_SHEET`] beside it, the inspector still a drawer; from 1200 both dock. The main sheet is
//! an inset rounded card that meets a docked pane flush.

use rune::{Cx, Edge, El, Icon, Tx, col, el, icon, row, text};
use rune_kit::shell::{self, SplitView, TOOLBAR_HEIGHT, Toolbar};
use rune_kit::{Kit, Menu, MenuItem};
use serde_json::{Value, json};

use super::paper::{self, Button, IconButton, PillTone, Size, Variant};
use super::{
    composer, crew, inspector, motion, pickers, remote, settings, sidebar, transcript, whiteboard,
};
use crate::app::{Action, State};
use crate::theme::layout::{CONTROL_RADIUS, GUTTER, HAIRLINE, READING_WIDTH};
use crate::theme::{self, Motion, Paper};

/// The breakpoints, on the shell's width (the window's, which the sheet fills when no pane
/// docks). Measuring the sheet itself would feed back: docking a pane narrows it.
const MEDIUM: f32 = 800.0;
const WIDE: f32 = 1200.0;
/// A width has to pass a breakpoint by half of this before the layout changes, so a window
/// resized across one doesn't flicker between layouts.
const HYSTERESIS: f32 = 32.0;
/// The narrowest sheet a docked sidebar may leave between 800 and 1200.
const MIN_SHEET: f32 = 520.0;
/// Window paper around the sheet where no pane borders it.
const FRAME: f32 = 10.0;
/// Gutter beside the reading column below 800 points (`GUTTER` above).
const NARROW_GUTTER: f32 = 16.0;

/// How much room the side panes have.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum Tier {
    Narrow,
    Medium,
    Wide,
}

impl Tier {
    /// The tier at `width` coming from `from` (none for the first measurement): each
    /// breakpoint sits half the hysteresis band past the side the layout is on, so a width
    /// has to cross it by that much to change the layout.
    fn at(width: f32, from: Option<Tier>) -> Tier {
        let shift = |above: bool| match from {
            None => 0.0,
            Some(_) if above => -HYSTERESIS / 2.0,
            Some(_) => HYSTERESIS / 2.0,
        };
        let from = from.unwrap_or(Tier::Narrow);
        if width >= WIDE + shift(from == Tier::Wide) {
            Tier::Wide
        } else if width >= MEDIUM + shift(from >= Tier::Medium) {
            Tier::Medium
        } else {
            Tier::Narrow
        }
    }
}

/// A side pane shown over the sheet because it doesn't dock at this width.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Drawer {
    Sidebar,
    Inspector,
}

/// The window's breakpoint and its open drawer. The panes' own `PaneState`s keep the user's
/// docked choice, untouched by drawers, so it comes back when the window widens again.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct ShellLayout {
    width: f32,
    /// None until the first measurement, which takes no hysteresis.
    tier: Option<Tier>,
    drawer: Option<Drawer>,
}

impl ShellLayout {
    /// The layout for a window `width` points wide, before the first measurement.
    pub(crate) fn new(width: f32) -> ShellLayout {
        ShellLayout {
            width,
            tier: None,
            drawer: None,
        }
    }

    fn tier(&self) -> Tier {
        self.tier.unwrap_or_else(|| Tier::at(self.width, None))
    }

    fn docks_sidebar(&self, sidebar_width: f32) -> bool {
        match self.tier() {
            Tier::Narrow => false,
            Tier::Medium => self.width - sidebar_width - FRAME >= MIN_SHEET,
            Tier::Wide => true,
        }
    }

    pub(crate) fn sidebar_visible(&self, pane: &rune_kit::PaneState) -> bool {
        if self.docks_sidebar(pane.width()) {
            pane.is_open()
        } else {
            self.drawer == Some(Drawer::Sidebar)
        }
    }

    fn docks_inspector(&self) -> bool {
        self.tier() == Tier::Wide
    }

    /// The gutter beside the reading column.
    pub(crate) fn gutter(&self) -> f32 {
        if self.tier() == Tier::Narrow {
            NARROW_GUTTER
        } else {
            GUTTER
        }
    }

    fn toggle(&mut self, drawer: Drawer) {
        self.drawer = (self.drawer != Some(drawer)).then_some(drawer);
    }

    pub(crate) fn drawer_open(&self) -> bool {
        self.drawer.is_some()
    }
}

/// Takes the shell's new width. A drawer whose pane now docks becomes the docked pane.
fn measure(s: &mut State, width: f32) {
    if s.shell.tier.is_some() && (s.shell.width - width).abs() < 0.5 {
        return;
    }
    s.shell.tier = Some(Tier::at(width, s.shell.tier));
    s.shell.width = width;
    match s.shell.drawer {
        Some(Drawer::Sidebar) if s.shell.docks_sidebar(s.sidebar.width()) => {
            s.sidebar.set_open(true);
            s.shell.drawer = None;
        }
        Some(Drawer::Inspector) if s.shell.docks_inspector() => {
            s.inspector.set_open(true);
            s.shell.drawer = None;
        }
        _ => {}
    }
}

/// Shows the sidebar at any width: docked where it fits, else as a drawer.
pub(crate) fn reveal_sidebar(s: &mut State) {
    if s.shell.docks_sidebar(s.sidebar.width()) {
        s.sidebar.set_open(true);
    } else {
        s.shell.drawer = Some(Drawer::Sidebar);
    }
}

/// Shows the inspector at any width: docked where it fits, else as a drawer.
pub(crate) fn reveal_inspector(s: &mut State) {
    if s.shell.docks_inspector() {
        s.inspector.set_open(true);
    } else {
        s.shell.drawer = Some(Drawer::Inspector);
    }
}

/// Shows or hides the sidebar: the docked pane where it docks, else its drawer.
pub(super) fn toggle_sidebar(s: &mut State) {
    if s.shell.docks_sidebar(s.sidebar.width()) {
        s.sidebar.toggle();
    } else {
        s.shell.toggle(Drawer::Sidebar);
    }
}

/// Shows or hides the inspector: the docked pane where it docks, else its drawer.
pub(super) fn toggle_inspector(s: &mut State) {
    if s.shell.docks_inspector() {
        s.inspector.toggle();
    } else {
        s.shell.toggle(Drawer::Inspector);
    }
}

pub(super) static PLUS: Icon = Icon {
    name: "reirin-plus",
    view: 16.0,
    body: r#"<path d="M8 3.5V12.5M3.5 8H12.5" stroke="currentColor" stroke-width="1.3" stroke-linecap="round"/>"#,
};
pub(super) static MORE: Icon = Icon {
    name: "reirin-more",
    view: 16.0,
    body: r#"<circle cx="3.5" cy="8" r="1.25" fill="currentColor"/><circle cx="8" cy="8" r="1.25" fill="currentColor"/><circle cx="12.5" cy="8" r="1.25" fill="currentColor"/>"#,
};
pub(super) static SLIDERS: Icon = Icon {
    name: "reirin-sliders",
    view: 16.0,
    body: r#"<path d="M3 5H13M3 11H13" stroke="currentColor" stroke-width="1.2" stroke-linecap="round"/><circle cx="6" cy="5" r="1.6" fill="currentColor"/><circle cx="10.5" cy="11" r="1.6" fill="currentColor"/>"#,
};
pub(super) static MACHINE: Icon = Icon {
    name: "reirin-machine",
    view: 16.0,
    body: r#"<rect x="2.5" y="3" width="11" height="7.5" rx="1.5" stroke="currentColor" stroke-width="1.2" fill="none"/><path d="M6 13H10M8 10.5V13" stroke="currentColor" stroke-width="1.2" stroke-linecap="round"/>"#,
};
pub(super) static SLASH: Icon = Icon {
    name: "reirin-slash",
    view: 16.0,
    body: r#"<rect x="2.5" y="2.5" width="11" height="11" rx="2.5" stroke="currentColor" stroke-width="1.2" fill="none"/><path d="M9.5 5L6.5 11" stroke="currentColor" stroke-width="1.2" stroke-linecap="round"/>"#,
};
static WINDOW: Icon = Icon {
    name: "reirin-window",
    view: 16.0,
    body: r#"<rect x="2.5" y="3.5" width="11" height="9" rx="1.5" stroke="currentColor" stroke-width="1.2" fill="none"/><path d="M2.5 6H13.5" stroke="currentColor" stroke-width="1.2"/>"#,
};
static BACK: Icon = Icon {
    name: "reirin-back",
    view: 16.0,
    body: r#"<path d="M9.5 4L5.5 8L9.5 12" stroke="currentColor" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round" fill="none"/>"#,
};

/// The root view for `AppSpec::view`.
pub fn view(s: &State, cx: &mut Cx<State>) -> El {
    let dark = s.dark.unwrap_or_else(|| cx.system_dark());
    let level = Motion::parse(s.daemon.profile["animations"].as_str().unwrap_or("full"))
        .effective(cx.system_reduced_motion());
    cx.reduced_motion(level.reduced());
    let k = theme::kit(dark, level);
    let p = theme::paper(dark);
    let mut layer = Vec::new();
    // Menus the sidebar opens go above its drawer, so they mount after it.
    let mut sidebar_layer = Vec::new();
    let sidebar = sidebar::render(s, k, p, &mut sidebar_layer);
    let inspector = col()
        .key("inspector")
        .w_full()
        .h_full()
        .min_h(0.0)
        .child(inspector::render(s, k));
    let docks_sidebar = s.shell.docks_sidebar(s.sidebar.width());
    let docks_inspector = s.shell.docks_inspector();

    let main = col()
        .key("main")
        .w_full()
        .min_h(0.0)
        .children(banners(s, k, p))
        .child(surface(s, k, p));
    let (pane_motion, pane_reduced) = motion::pane(level);
    let mut split = SplitView::new(main);
    let mut sidebar = Some(sidebar);
    let mut inspector = Some(inspector);
    if docks_sidebar && let Some(content) = sidebar.take() {
        split = split.sidebar(&s.sidebar, |s: &mut State| &mut s.sidebar, content);
    }
    if docks_inspector && let Some(content) = inspector.take() {
        split = split.inspector(&s.inspector, |s: &mut State| &mut s.inspector, content);
    }
    let mut split = split
        .toolbar(toolbar(s, k, p, docks_sidebar, &mut layer))
        .titlebar_inset(cx.titlebar_inset())
        .frame_inset(FRAME)
        .toolbar_in_panel()
        .sidebar_toggle(
            shell::SidebarToggle::new()
                .in_header()
                .unread(!s.daemon.attention.is_empty()),
        )
        .pane_motion(pane_motion)
        .reduced_motion(pane_reduced);
    if !docks_sidebar {
        // The toolbar's own drawer button replaces it, at the window's edge.
        split = split.hide_sidebar_toggle();
    }
    let split = split.build(k);
    match s.shell.drawer {
        Some(Drawer::Sidebar) => {
            if let Some(content) = sidebar {
                drawer(s, k, p, Drawer::Sidebar, content, &mut layer);
            }
        }
        Some(Drawer::Inspector) => {
            if let Some(content) = inspector {
                drawer(s, k, p, Drawer::Inspector, content, &mut layer);
            }
        }
        None => {}
    }
    layer.extend(sidebar_layer);
    // A full-screen visual covers the window; dialogs and the palette stay above it.
    super::visual::render_fullscreen(s, k, &mut layer);
    super::visual::render_image_lightbox(s, k, &mut layer);
    crate::interactions::dialogs(s, k, p, &mut layer);
    // Cmd/Ctrl+K action palette (views/palette.rs), above everything.
    layer.extend(super::palette::overlay(s, k));
    let base = col()
        .key("desktop-root")
        .w_full()
        .h_full()
        .fill(p.bg)
        .child(split)
        .on_layout(|s: &mut State, rect: [f32; 4]| {
            if (s.settings.width - rect[2]).abs() >= 1.0
                || (s.settings.height - rect[3]).abs() >= 1.0
            {
                s.settings.width = rect[2];
                s.settings.height = rect[3];
            }
            measure(s, rect[2]);
        });
    rune_kit::root(base, layer)
}

/// A side pane over the sheet, from its own edge, on a scrim. Escape, the scrim and its close
/// button dismiss it, and focus goes back to the toolbar button that opened it.
fn drawer(s: &State, k: &'static Kit, p: Paper, which: Drawer, content: El, layer: &mut Vec<El>) {
    let level = motion::of(k);
    let (key, edge, width, trigger, label) = match which {
        Drawer::Sidebar => (
            "sidebar-drawer",
            Edge::Leading,
            s.sidebar.width(),
            "sidebar-drawer-toggle",
            s.tr("sidebar.sessions"),
        ),
        Drawer::Inspector => (
            "inspector-drawer",
            Edge::Trailing,
            s.inspector.width(),
            "inspector-toggle",
            s.tr("inspector.title"),
        ),
    };
    // Always leaves a strip of the sheet to press.
    let width = width.min(s.shell.width - 48.0).max(0.0);
    let close = IconButton::new(k.glyph.close)
        .variant(Variant::Quiet)
        .size(Size::Small)
        .label(s.tr("common.close"))
        .on_press(|s: &mut State| s.shell.drawer = None)
        .build(k)
        .key(format!("{key}-close"));
    // The panes carry their own headings; the bar only drags the window and closes.
    let header = row()
        .key(format!("{key}-header"))
        .w_full()
        .h(FRAME + TOOLBAR_HEIGHT)
        .pt(FRAME)
        .px(12.0)
        .gap(8.0)
        .center_y()
        .window_drag()
        .child(el().grow(1.0).a11y_hidden())
        .child(close);
    let (left, right) = match edge {
        Edge::Leading => (Some(0.0), None),
        _ => (None, Some(0.0)),
    };
    layer.push(
        el().key(format!("{key}-scrim"))
            .absolute(0.0, 0.0)
            .w_full()
            .h_full()
            .fill(k.c.scrim)
            .transition(motion::scrim(level))
            .a11y_hidden(),
    );
    layer.push(
        col()
            .key(key)
            .role("dialog")
            .label(label)
            .pin(left, Some(0.0), right, Some(0.0))
            .w(width)
            .fill(p.bg)
            .border(HAIRLINE, p.border)
            .child(header)
            .child(
                col()
                    .key(format!("{key}-body"))
                    .w_full()
                    .grow(1.0)
                    .min_h(0.0)
                    .child(content),
            )
            .transition(motion::drawer(level, edge))
            .modal(true, |s: &mut State| s.shell.drawer = None)
            .focus_return(trigger),
    );
}

pub(super) fn str_of(v: &Value) -> &str {
    v.as_str().unwrap_or("")
}

fn summary<'a>(s: &'a State, id: &str) -> Option<&'a Value> {
    s.daemon.sessions.get(id).or_else(|| {
        s.sessions
            .get(id)
            .and_then(|store| store.snapshot.as_ref())
            .map(|snap| &snap["session"])
    })
}

pub(super) fn title_of<'a>(s: &'a State, id: &str) -> &'a str {
    summary(s, id)
        .and_then(|v| v["title"].as_str())
        .filter(|t| !t.trim().is_empty())
        .unwrap_or_else(|| s.tr("sidebar.untitled"))
}

pub(super) fn picked<'a>(s: &'a State, key: &str) -> &'a [String] {
    s.selected.get(key).map(Vec::as_slice).unwrap_or(&[])
}

pub(super) fn open_dialog(s: &mut State, values: Vec<String>) {
    s.selected.insert("ui:dialog".into(), values);
}

pub(super) fn detach(s: &mut State, id: &str, tx: &mut Tx) {
    s.dispatch(
        Action::Request {
            method: "_reirin/session/detach".into(),
            params: json!({ "session_id": id }),
        },
        tx,
    );
    let evicted = s.sessions.remove(id);
    s.retire_session_resources(id, evicted.as_ref());
    if s.active.as_deref() == Some(id) {
        s.active = None;
        s.composer.clear();
        if let Some(next) = s.sessions.keys().next().cloned() {
            s.dispatch(Action::Attach(next), tx);
        }
    }
}

// Toolbar and tabs ---------------------------------------------------------------------------

fn phase_key(phase: &str) -> &'static str {
    match phase {
        "planning" => "status.planning",
        "thinking" => "status.thinking",
        "answering" => "status.answering",
        "running_tool" => "status.running_tool",
        "compacting" => "status.compacting",
        "cancelling" => "status.cancelling",
        "waiting" => "status.waiting",
        _ => "status.idle",
    }
}

fn tabs(s: &State, k: &'static Kit) -> El {
    let mut strip = row()
        .key("tabs")
        .gap(2.0)
        .center_y()
        .role("tablist")
        .label(s.tr("sidebar.sessions"));
    for id in s.sessions.keys() {
        let selected = s.active.as_deref() == Some(id.as_str()) && s.surface == "transcript";
        let v = summary(s, id);
        let attention = v.and_then(|v| v["attention"].as_u64()).unwrap_or(0);
        let running = v.and_then(|v| v["running"].as_bool()).unwrap_or(false);
        let title = title_of(s, id).to_owned();
        let mut tab = Button::new(&title)
            .variant(Variant::Quiet)
            .size(Size::Small)
            .selected(selected)
            .truncate()
            .label_with(move |font, ink| {
                let mut content = row().center_y().gap(6.0).min_w(0.0).shrink();
                if attention > 0 {
                    content = content.child(paper::status_dot(k, PillTone::Warning));
                } else if running {
                    content = content.child(paper::status_dot(k, PillTone::Accent));
                }
                content.child(text(title).font(font).color(ink).truncate().shrink())
            });
        if running && attention == 0 {
            tab = tab.help(s.tr("sidebar.running"));
        }
        let attach = id.clone();
        let tab = tab
            .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                if s.active.as_deref() != Some(attach.as_str()) {
                    s.dispatch(Action::Attach(attach.clone()), tx);
                } else {
                    s.dispatch(Action::Surface("transcript".into()), tx);
                }
            })
            .build(k)
            .key(format!("tab-{id}"))
            .role("tab")
            .max_w(174.0);
        let close = id.clone();
        strip = strip.child(
            row()
                .center_y()
                .gap(1.0)
                .children((running && attention == 0).then(|| {
                    el().size(0.0, 0.0)
                        .role("status")
                        .label(s.tr("sidebar.running"))
                }))
                .child(tab)
                .child(
                    IconButton::new(k.glyph.close)
                        .variant(Variant::Quiet)
                        .size(Size::Mini)
                        .label(s.tr("tabs.close"))
                        .on_press_tx(move |s: &mut State, tx: &mut Tx| detach(s, &close, tx))
                        .build(k)
                        .key(format!("tab-close-{id}")),
                ),
        );
    }
    strip = strip.child(
        IconButton::new(&PLUS)
            .variant(Variant::Quiet)
            .size(Size::Small)
            .label(s.tr("tabs.new"))
            .on_press(|s: &mut State| open_dialog(s, vec!["new_session".into()]))
            .build(k)
            .key("tab-new"),
    );
    row()
        .key("tabs-scroll")
        .shrink()
        .min_w(0.0)
        .scroll_x()
        .child(strip)
}

/// What a session menu item does when chosen.
enum MenuAction {
    Dispatch(Action),
    Rename(String),
    Detach(String),
    Remove(String),
    /// Find an earlier session: the sidebar's search, shown at any width.
    Resume,
}

fn session_menu(s: &State, k: &'static Kit, layer: &mut Vec<El>) -> El {
    let open = picked(s, "ui:menu").first().map(String::as_str) == Some("session");
    let trigger = IconButton::new(&MORE)
        .variant(Variant::Quiet)
        .size(Size::Small)
        .label(s.tr("menu.session"))
        .expanded(open)
        .on_press(|s: &mut State| {
            let open = s
                .selected
                .get("ui:menu")
                .is_some_and(|v| v.first().map(String::as_str) == Some("session"));
            if open {
                s.selected.remove("ui:menu");
            } else {
                s.selected.insert("ui:menu".into(), vec!["session".into()]);
            }
        })
        .build(k)
        .key("session-menu-trigger");
    let id = s.active.clone();
    let item = |label: &str, action: MenuAction| {
        MenuItem::new(label).on_select_tx(move |s: &mut State, tx: &mut Tx| {
            s.selected.remove("ui:menu");
            match &action {
                MenuAction::Dispatch(action) => s.dispatch(action.clone(), tx),
                MenuAction::Rename(id) => sidebar::start_rename(s, id),
                MenuAction::Detach(id) => detach(s, id, tx),
                MenuAction::Remove(id) => open_dialog(s, vec!["remove".into(), id.clone()]),
                MenuAction::Resume => sidebar::focus_search(s),
            }
        })
    };
    let surface = |name: &str| MenuAction::Dispatch(Action::Surface(name.into()));
    let command = |line: &str| MenuAction::Dispatch(Action::Command(line.into()));
    let mut menu = Menu::new("session-menu")
        .trigger(trigger)
        .open(open)
        .on_close(|s: &mut State| {
            s.selected.remove("ui:menu");
        });
    if let Some(id) = id {
        let fork = MenuAction::Dispatch(Action::Request {
            method: "_reirin/session/fork".into(),
            params: json!({ "session_id": id }),
        });
        menu = menu
            .item(item(s.tr("session.rename"), MenuAction::Rename(id.clone())))
            .item(item(s.tr("session.fork"), fork))
            .item(item(s.tr("session.tree"), surface("tree")))
            .item(item(s.tr("session.new"), command("/new")))
            .separator()
            .item(item(s.tr("menu.models"), surface("model_picker")))
            .item(item(s.tr("surface.usage"), surface("usage")))
            .item(item(s.tr("surface.status"), surface("status")))
            .item(
                item(s.tr("menu.toggle_progress"), surface("progress")).shortcut(
                    if cfg!(target_os = "macos") {
                        "⌘G"
                    } else {
                        "Ctrl+G"
                    },
                ),
            )
            .item(
                item(s.tr("menu.toggle_detail"), surface("detail")).shortcut(
                    if cfg!(target_os = "macos") {
                        "⌘O"
                    } else {
                        "Ctrl+O"
                    },
                ),
            )
            .item(item(s.tr("crew.title"), surface("crew")))
            .separator()
            .item(item(s.tr("session.remove"), MenuAction::Remove(id.clone())).danger(true));
        if s.sessions.len() == 1 {
            let close = icon(k.glyph.close, 14.0)
                .key(format!("tab-close-{id}"))
                .a11y_hidden();
            menu = menu.item(item(s.tr("tabs.close"), MenuAction::Detach(id)).lead(close));
        }
    }
    menu = menu
        .item(
            item(
                s.tr(if s.active.is_some() {
                    "session.open_window"
                } else {
                    "menu.new_window"
                }),
                MenuAction::Dispatch(Action::NewWindow),
            )
            .lead(
                icon(&WINDOW, 14.0)
                    .key("toolbar-new-window")
                    .color(k.c.icon_muted)
                    .a11y_hidden(),
            ),
        )
        .item(item(s.tr("session.resume"), MenuAction::Resume))
        .item(item(s.tr("remote.title"), surface("remote")));
    motion::menu(k, menu, layer)
}

fn toolbar(
    s: &State,
    k: &'static Kit,
    p: Paper,
    docks_sidebar: bool,
    layer: &mut Vec<El>,
) -> Toolbar {
    let narrow = s.shell.tier() == Tier::Narrow;
    let mut bar = Toolbar::new();
    if !docks_sidebar {
        // SplitView only shows its own toggle for a docked sidebar.
        let open = s.shell.drawer == Some(Drawer::Sidebar);
        bar = bar.leading(
            IconButton::new(&shell::SIDEBAR)
                .variant(Variant::Quiet)
                .size(Size::Small)
                .expanded(open)
                .label(s.tr("menu.toggle_sidebar"))
                .on_press(|s: &mut State| s.shell.toggle(Drawer::Sidebar))
                .build(k)
                .key("sidebar-drawer-toggle"),
        );
    }
    if s.surface != "transcript" {
        bar = bar.leading(
            IconButton::new(&BACK)
                .variant(Variant::Quiet)
                .label(s.tr("detail.back"))
                .on_press_tx(|s: &mut State, tx: &mut Tx| {
                    s.dispatch(Action::Surface("transcript".into()), tx)
                })
                .build(k)
                .key("surface-back"),
        );
    }
    if s.sessions.len() > 1 {
        bar = bar.leading(tabs(s, k));
    } else {
        let title =
            s.active
                .as_deref()
                .map(|id| title_of(s, id))
                .or_else(|| match s.surface.as_str() {
                    "settings" => Some(s.tr("settings.title")),
                    "remote" => Some(s.tr("remote.title")),
                    "model_picker" => Some(s.tr("models.title")),
                    "tree" => Some(s.tr("tree.title")),
                    "folders" => Some(s.tr("folders.title")),
                    "crew" => Some(s.tr("crew.title")),
                    "whiteboard" => Some(s.tr("whiteboard.title")),
                    _ => None,
                });
        if let Some(title) = title {
            let node = text(title)
                .font(k.ty.ui_medium)
                .color(p.text)
                .truncate()
                .shrink();
            bar = bar.leading(match &s.active {
                Some(id) => node.key(format!("tab-{id}")),
                _ => node.key("surface-title"),
            });
        }
    }
    let snap = s.snapshot();
    // On the transcript the pending queue already sits above the composer.
    if !snap.is_null() && s.surface == "transcript" {
        if let Some(status) = toolbar_status(s, k, &snap["status"]) {
            bar = bar.trailing(status);
        }
    } else if !snap.is_null() {
        let pending = snap["interactions"].as_array().map_or(0, |list| {
            list.iter()
                .filter(|it| !crate::interactions::app_scoped(it))
                .count()
        });
        if pending > 0 {
            let label = crate::i18n::trf(
                &s.locale,
                "interaction.pending",
                &[("count", &pending.to_string())],
            );
            bar = bar.trailing(
                Button::new(&label)
                    .variant(Variant::Quiet)
                    .size(Size::Small)
                    .label_with(move |font, ink| {
                        row()
                            .center_y()
                            .gap(5.0)
                            .child(paper::status_dot(k, PillTone::Accent))
                            .children((!narrow).then(|| text(label).font(font).color(ink)))
                    })
                    .on_press_tx(|s: &mut State, tx: &mut Tx| {
                        s.dispatch(Action::Surface("transcript".into()), tx)
                    })
                    .build(k)
                    .key("toolbar-pending"),
            );
        }
    }
    bar = bar
        .trailing(
            IconButton::new(&shell::INSPECTOR)
                .variant(Variant::Quiet)
                .size(Size::Small)
                .expanded(if s.shell.docks_inspector() {
                    s.inspector.is_open()
                } else {
                    s.shell.drawer == Some(Drawer::Inspector)
                })
                .label(s.tr("menu.toggle_inspector"))
                .on_press(toggle_inspector)
                .build(k)
                .key("inspector-toggle"),
        )
        .trailing(session_menu(s, k, layer));
    bar
}

/// An activity mark that opens Progress. The transcript already names the intent.
fn toolbar_status(s: &State, k: &'static Kit, status: &Value) -> Option<El> {
    let phase = str_of(&status["phase"]);
    if matches!(phase, "" | "idle") {
        return None;
    }
    let label = if super::cancelling(s) {
        s.tr("status.cancelling")
    } else {
        status["label"]
            .as_str()
            .filter(|l| !l.is_empty())
            .unwrap_or(s.tr(phase_key(phase)))
    };
    Some(
        Button::new(label)
            .variant(Variant::Quiet)
            .size(Size::Small)
            .help(label)
            .label_with(move |_, _| paper::status_dot(k, PillTone::Accent))
            .on_press_tx(|s: &mut State, tx: &mut Tx| {
                s.dispatch(Action::Surface("progress".into()), tx)
            })
            .build(k)
            .w(26.0)
            .px(0.0)
            .justify_center()
            .key("toolbar-status"),
    )
}

// Main column --------------------------------------------------------------------------------

/// The 728 point reading column, centred in the sheet between gutters that narrow below 800
/// points.
fn reading_column(s: &State, content: El) -> El {
    col()
        .w_full()
        .px(s.shell.gutter())
        .items_center()
        .child(content.w_full().max_w(READING_WIDTH))
}

/// Whether the page on screen already explains the current error beside its cause.
fn surface_claims_error(s: &State) -> bool {
    match s.surface.as_str() {
        "remote" => remote::claims_error(s),
        "settings" => settings::claims_error(s),
        _ => false,
    }
}

fn banners(s: &State, k: &Kit, p: Paper) -> Option<El> {
    let level = motion::of(k);
    let mut out = Vec::new();
    if !s.connected && !s.demo {
        let banner = row()
            .key("banner-connection")
            .role("status")
            .w_full()
            .radius(CONTROL_RADIUS)
            .pl(12.0)
            .pr(6.0)
            .py(4.0)
            .gap(8.0)
            .center_y()
            .fill(p.warning.alpha(0.12))
            .transition(motion::banner(level))
            .child(paper::status_dot(k, PillTone::Warning))
            .child(
                text(if s.daemon_stopped {
                    s.tr("app.daemon_stopped").to_owned()
                } else {
                    match &s.offline_reason {
                        Some(reason) => format!("{}  {reason}", s.tr("app.reconnecting")),
                        None => s.tr("app.reconnecting").to_owned(),
                    }
                })
                .font(k.ty.small)
                .color(p.text)
                .wrap()
                .grow(1.0)
                .shrink(),
            )
            .child(
                Button::new(s.tr("app.reconnect"))
                    .variant(Variant::Secondary)
                    .size(Size::Small)
                    .dispatch(Action::Reconnect)
                    .build(k)
                    .key("banner-reconnect"),
            );
        out.push(banner);
    }
    if let Some(error) = s.error.as_ref().filter(|_| !surface_claims_error(s)) {
        let key = format!("error.{error}");
        let message = match s.tr(&key) {
            localized if localized != key => localized.to_owned(),
            _ => error.clone(),
        };
        out.push(
            row()
                .key("banner-error")
                .role("alert")
                .w_full()
                .radius(CONTROL_RADIUS)
                .pl(12.0)
                .pr(4.0)
                .py(2.0)
                .gap(8.0)
                .center_y()
                .fill(p.error.alpha(0.12))
                .transition(motion::banner(level))
                .child(
                    text(message)
                        .font(k.ty.small)
                        .color(p.error)
                        .wrap()
                        .grow(1.0)
                        .shrink(),
                )
                .child(
                    IconButton::new(k.glyph.close)
                        .variant(Variant::Quiet)
                        .size(Size::Small)
                        .label(s.tr("common.dismiss"))
                        .on_press(|s: &mut State| s.error = None)
                        .build(k)
                        .key("banner-error-dismiss"),
                ),
        );
    }
    (!out.is_empty()).then(|| reading_column(s, col().gap(6.0).children(out)).pt(4.0))
}

fn empty_state(s: &State, k: &'static Kit, p: Paper) -> El {
    reading_column(
        s,
        col()
            .items_center()
            .gap(14.0)
            .child(
                text(s.tr("tabs.empty"))
                    .role("heading")
                    .level(1)
                    .font(theme::prose_style(28.0, 450.0, 36.0))
                    .color(p.text)
                    .wrap(),
            )
            .child(
                text(s.tr("tabs.empty_hint"))
                    .font(k.ty.ui)
                    .color(p.muted)
                    .wrap(),
            )
            .child(
                row()
                    .pt(6.0)
                    .gap(8.0)
                    .child(
                        Button::new(s.tr("session.new"))
                            .variant(Variant::Primary)
                            .on_press(|s: &mut State| open_dialog(s, vec!["new_session".into()]))
                            .build(k)
                            .key("empty-new-session"),
                    )
                    .child(
                        Button::new(s.tr("session.resume"))
                            .variant(Variant::Quiet)
                            .on_press(sidebar::focus_search)
                            .build(k)
                            .key("empty-resume"),
                    ),
            )
            // The first-run checklist (onboarding slice), gone once every step is done.
            .children(super::onboarding::checklist(s, k)),
    )
    .key("surface-empty")
    .grow(1.0)
    .min_h(0.0)
    .py(16.0)
    .justify_center()
}

fn surface(s: &State, k: &'static Kit, p: Paper) -> El {
    let level = motion::of(k);
    let body = match s.surface.as_str() {
        "transcript" if s.active.is_none() => empty_state(s, k, p),
        "transcript" => {
            // The dock shrinks before the conversation does: a tall pending interaction
            // scrolls inside its own queue, and the transcript keeps a viewport to scroll in.
            let mut dock = col().key("dock").gap(8.0).shrink().min_h(0.0);
            if let Some(pending) = crate::interactions::view(s, k, p) {
                dock = dock.child(pending);
            }
            col()
                .w_full()
                .grow(1.0)
                .min_h(0.0)
                .child(transcript::render(s, k))
                .child(
                    reading_column(
                        s,
                        dock.child(
                            col()
                                .key("composer-dock")
                                .w_full()
                                .child(composer::render(s, k)),
                        ),
                    )
                    .shrink()
                    .min_h(0.0)
                    .pt(8.0)
                    .pb(16.0),
                )
        }
        "settings" => settings::render(s, k),
        "model_picker" => pickers::model(s, k),
        "tree" => pickers::tree(s, k),
        "folders" => pickers::folders(s, k),
        "mcp" => super::extensions::mcp(s, k),
        "skills" => super::extensions::skills(s, k),
        "crew" => crew::render(s, k),
        "whiteboard" => whiteboard::render(s, k, p),
        "remote" => remote::render(s, k),
        "usage" => inspector::usage(s, k),
        "progress" => inspector::progress(s, k),
        "detail" => inspector::detail(s, k),
        "status" => inspector::render(s, k),
        _ => pickers::output(s, k),
    };
    // A new page fades in over the old one fading out: the key changes with the page.
    col()
        .key(format!("surface-{}", s.surface))
        .w_full()
        .grow(1.0)
        .min_h(0.0)
        .transition(motion::page(level))
        .child(body)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_session_uses_a_plain_title_and_inspector_opens_only_on_request() {
        let mut state = State::default();
        crate::fixtures::load(&mut state, "transcript", "en", false).unwrap();
        state.prepare_fields();
        let title_key = format!("tab-{}", state.active.as_deref().unwrap());
        let mut rt = rune::Runtime::new(state, view, (1440.0, 940.0), rune::Env::new(false, 1.0));
        for _ in 0..3 {
            rt.frame(1.0 / 60.0);
        }
        assert!(rt.find(&title_key).is_some());
        assert!(rt.find("tabs").is_none());
        assert!(!rt.state.inspector.is_open());

        let (x, y) = rt.find("inspector-toggle").unwrap();
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        rt.frame(1.0 / 60.0);
        assert!(rt.state.inspector.is_open());
    }

    #[test]
    fn the_running_toolbar_and_composer_hold_back_what_the_turn_already_says() {
        let rt = shell_at(1440.0);
        let drawn = |rt: &rune::Runtime<State>| -> Vec<String> {
            rt.elements().into_iter().filter_map(|e| e.text).collect()
        };
        // The status line names the intent; the toolbar keeps only its activity mark.
        let intent = rt.state.snapshot()["status"]["label"]
            .as_str()
            .unwrap()
            .to_owned();
        let toolbar = rt
            .elements()
            .into_iter()
            .find(|e| e.key.as_deref() == Some("toolbar-status"))
            .expect("a running turn's activity mark");
        assert_eq!(toolbar.label.as_deref(), Some(intent.as_str()));
        let shown = rt
            .elements()
            .into_iter()
            .filter(|e| e.path.starts_with(&toolbar.path) && e.text.as_deref() == Some(&intent))
            .count();
        assert_eq!(shown, 0, "{:?}", drawn(&rt));
        // The toolbar has no global diff layout switch: each diff keeps its own.
        assert!(rt.find("diff-mode").is_none());
        // 2.8k of 200k context is no pressure: the meter waits for hover.
        let meter = rt
            .elements()
            .into_iter()
            .find(|e| e.key.as_deref() == Some("composer-context-label"))
            .expect("the meter stays reachable on hover");
        assert_eq!(meter.opacity, 0.0);
    }

    fn shell_at(width: f32) -> rune::Runtime<State> {
        let mut state = State::default();
        crate::fixtures::load(&mut state, "transcript", "en", false).unwrap();
        state.prepare_fields();
        let mut rt = rune::Runtime::new(state, view, (width, 700.0), rune::Env::new(false, 1.0));
        for _ in 0..4 {
            rt.frame(1.0 / 60.0);
        }
        rt
    }

    #[test]
    fn breakpoints_cross_only_past_half_the_hysteresis_band() {
        assert_eq!(Tier::at(799.0, None), Tier::Narrow);
        assert_eq!(Tier::at(800.0, None), Tier::Medium);
        // Rising from narrow, 800 isn't enough; 816 is.
        assert_eq!(Tier::at(810.0, Some(Tier::Narrow)), Tier::Narrow);
        assert_eq!(Tier::at(816.0, Some(Tier::Narrow)), Tier::Medium);
        // Falling from medium, it holds down to 784.
        assert_eq!(Tier::at(790.0, Some(Tier::Medium)), Tier::Medium);
        assert_eq!(Tier::at(783.0, Some(Tier::Medium)), Tier::Narrow);
        assert_eq!(Tier::at(1190.0, Some(Tier::Wide)), Tier::Wide);
        assert_eq!(Tier::at(1210.0, Some(Tier::Medium)), Tier::Medium);
        // A jump across both lands where it is.
        assert_eq!(Tier::at(1500.0, Some(Tier::Narrow)), Tier::Wide);
        assert_eq!(Tier::at(640.0, Some(Tier::Wide)), Tier::Narrow);
    }

    #[test]
    fn narrow_windows_show_side_panes_as_dismissable_drawers() {
        let mut rt = shell_at(700.0);
        assert!(
            rt.find("sidebar-pane").is_none(),
            "no docked sidebar below 800"
        );
        let (x, y) = rt.find("sidebar-drawer-toggle").unwrap();
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        rt.frame(1.0 / 60.0);
        assert!(rt.find("sidebar-drawer").is_some());
        assert!(
            rt.find("sidebar-search").is_some(),
            "the drawer holds the sidebar"
        );

        rt.key(rune::KeyEvent {
            key: rune::Key::Escape,
            mods: Default::default(),
        });
        for _ in 0..30 {
            rt.frame(1.0 / 60.0);
        }
        assert_eq!(rt.state.shell.drawer, None);
        assert!(rt.find("sidebar-drawer").is_none());
        // The docked preference is the user's and survives the drawer.
        assert!(rt.state.sidebar.is_open());

        let (x, y) = rt.find("inspector-toggle").unwrap();
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        rt.frame(1.0 / 60.0);
        assert_eq!(rt.state.shell.drawer, Some(Drawer::Inspector));
        assert!(!rt.state.inspector.is_open());
    }

    #[test]
    fn medium_docks_the_sidebar_and_wide_docks_both() {
        let mut rt = shell_at(1024.0);
        assert!(rt.find("sidebar-pane").is_some());
        let (x, y) = rt.find("inspector-toggle").unwrap();
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        rt.frame(1.0 / 60.0);
        assert_eq!(rt.state.shell.drawer, Some(Drawer::Inspector));

        let rt = shell_at(1440.0);
        assert!(rt.find("sidebar-pane").is_some());
        assert!(rt.find("sidebar-drawer-toggle").is_none());
    }

    #[test]
    fn the_banner_leaves_out_errors_the_page_explains() {
        let shown = |code: &str| {
            let mut state = State::default();
            crate::fixtures::load(&mut state, "remote", "en", false).unwrap();
            state.prepare_fields();
            state.surface = "remote".into();
            state.error = Some("refused".into());
            state.error_code = Some(code.into());
            state.error_method = Some("_reirin/remote/connect".into());
            let mut rt =
                rune::Runtime::new(state, view, (1024.0, 700.0), rune::Env::new(false, 1.0));
            for _ in 0..3 {
                rt.frame(1.0 / 60.0);
            }
            rt.find("banner-error").is_some()
        };
        assert!(!shown("remote_offline"), "the remote page explains it");
        assert!(shown("invalid_params"), "an unrelated failure still shows");
    }

    #[test]
    fn stopped_daemon_banner_shows_reconnect_button_and_dispatches_action() {
        let mut state = State::default();
        crate::fixtures::load(&mut state, "transcript", "en", false).unwrap();
        state.prepare_fields();
        state.demo = false;
        state.connected = false;
        state.daemon_stopped = true;
        let mut rt = rune::Runtime::new(state, view, (1024.0, 700.0), rune::Env::new(false, 1.0));
        for _ in 0..3 {
            rt.frame(1.0 / 60.0);
        }
        assert!(rt.find("banner-connection").is_some());
        let (x, y) = rt.find("banner-reconnect").expect("reconnect button");
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        rt.frame(1.0 / 60.0);
        assert!(!rt.state.daemon_stopped);
    }

    #[test]
    fn transient_disconnect_banner_shows_reconnect_button_and_dispatches_action() {
        let mut state = State::default();
        crate::fixtures::load(&mut state, "transcript", "en", false).unwrap();
        state.prepare_fields();
        state.demo = false;
        state.connected = false;
        state.daemon_stopped = false;
        state.offline_reason = Some("socket closed".into());
        let mut rt = rune::Runtime::new(state, view, (1024.0, 700.0), rune::Env::new(false, 1.0));
        for _ in 0..3 {
            rt.frame(1.0 / 60.0);
        }
        assert!(rt.find("banner-connection").is_some());
        let (x, y) = rt
            .find("banner-reconnect")
            .expect("reconnect button on transient disconnect");
        rt.pointer_down(x, y);
        rt.pointer_up(x, y);
        rt.frame(1.0 / 60.0);
        assert!(rt.state.offline_reason.is_none());
    }

    #[test]
    fn chinese_chrome_names_spinners_and_search_clear_in_chinese() {
        let mut state = State::default();
        crate::fixtures::load(&mut state, "transcript", "zh", false).unwrap();
        state.prepare_fields();
        // A running session without pending decisions shows its tab spinner.
        for session in state.daemon.sessions.values_mut() {
            session["attention"] = json!(0);
        }
        // Multiple sessions show the tab strip and its localized busy indicator.
        state.sessions.entry("second-session".into()).or_default();
        state
            .fields
            .insert("sidebar:search".into(), rune::TextEdit::new("文档"));
        let mut rt = rune::Runtime::new(state, view, (1440.0, 940.0), rune::Env::new(false, 1.0));
        for _ in 0..3 {
            rt.frame(1.0 / 60.0);
        }
        fn names(node: &Value, out: &mut Vec<String>) {
            if let Some(name) = node["name"].as_str() {
                out.push(name.to_owned());
            }
            for child in node["children"].as_array().into_iter().flatten() {
                names(child, out);
            }
        }
        let mut labels = Vec::new();
        names(&rt.accessibility_json(), &mut labels);
        assert!(labels.iter().any(|l| l == "清除搜索"), "{labels:?}");
        assert!(labels.iter().any(|l| l == "运行中"), "{labels:?}");
        for english in ["Loading", "Clear"] {
            assert!(
                !labels.iter().any(|l| l == english),
                "{english}: {labels:?}"
            );
        }
    }
}
