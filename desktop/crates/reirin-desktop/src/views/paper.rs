//! Shared editorial paper surfaces, controls and typography for the desktop.
//!
//! Every button is one [`Variant`] painted from [`theme::button_look`], on one height scale
//! ([`Size`]: 22, 26 and 30 points, text and icon alike) and the 8-point control corner. All
//! are matte and flat: no shadow or sheen. Labels are sentence case at weight 480, a press
//! settles the button to 98.5%, keyboard focus draws the accent ring, and disabled buttons
//! drop to 55% opacity.

use std::rc::Rc;

use rune::{Color, El, Icon, LoopSpec, TextStyle, Tx, col, el, icon, row, text};
use rune_kit::{Kit, TextInput};

use super::motion;
use crate::app::{Action, State};
pub use crate::theme::Variant;
use crate::theme::{self, ButtonLook, Motion, layout};

/// Label weight: a little firmer than chrome text, short of bold.
const LABEL_WEIGHT: f32 = 480.0;
/// Scale while held: enough to feel, too little to read as motion.
const PRESS_SCALE: f32 = 0.985;
/// Opacity of a disabled button: visibly off, still legible.
const DISABLED_ALPHA: f32 = 0.55;
/// How far a segmented control's segments sit inside its track.
const TRACK_INSET: f32 = 2.0;

/// The one height scale for text, icon and segmented buttons. Icon buttons are square.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Size {
    /// 22 points: actions inside transcript blocks and dense rows.
    Mini,
    /// 26 points: toolbar, chin, chips and row actions.
    Small,
    /// 30 points: cards, dialogs and pages.
    #[default]
    Regular,
}

/// Height, horizontal padding, label style and glyph size of one [`Size`].
fn metrics(k: &Kit, size: Size) -> (f32, f32, TextStyle, f32) {
    let label = |s: TextStyle| TextStyle {
        weight: LABEL_WEIGHT,
        ..s
    };
    match size {
        Size::Mini => (22.0, 8.0, label(k.ty.text_xsmall), 12.0),
        Size::Small => (26.0, 10.0, label(k.ty.text_small), 14.0),
        Size::Regular => (30.0, 12.0, label(k.ty.ui), 16.0),
    }
}

/// `look` while its menu is open or it is the selected choice: the pressed fill and full ink,
/// for the variants that sit on the surface rather than fill it.
fn held(k: &Kit, mut look: ButtonLook, variant: Variant) -> ButtonLook {
    if matches!(
        variant,
        Variant::Secondary | Variant::Ghost | Variant::Quiet
    ) {
        let ink = theme::paper(k.dark).text;
        look.fill = k.c.pressed;
        look.ink = ink;
        look.hover_ink = ink;
        look.ring = None;
    }
    look
}

type Press = Box<dyn FnOnce(El) -> El>;

/// The surface every button shares: role, height, corner, fill, hover and press overlays, the
/// hairline that fades as the hover fill arrives, and the focus ring.
fn control_motion(e: El, spring: rune::Spring) -> El {
    if spring == rune::Spring::NONE {
        e
    } else {
        e.motion(spring)
            .hover_motion(spring, spring)
            .transition(rune::Transition::none())
    }
}

fn surface(k: &Kit, look: &ButtonLook, height: f32, disabled: bool) -> El {
    let spring = motion::control(motion::of(k));
    let mut e = control_motion(
        row()
            .role("button")
            .h(height)
            .gap(6.0)
            .center()
            .radius(layout::CONTROL_RADIUS)
            .fill(look.fill)
            .focusable(!disabled)
            .focus_ring(2.0, 2.5, k.c.border_focus),
        spring,
    );
    if !disabled && (look.ring.is_some() || look.hover_ink != look.ink) {
        e = e.hover_group();
    }
    // The hairline is its own layer so it can fade out while the hover fill takes over the
    // edge.
    if let Some(ring) = look.ring {
        let mut ring_el = el()
            .key("ring")
            .pin(Some(0.0), Some(0.0), Some(0.0), Some(0.0))
            .radius(layout::CONTROL_RADIUS)
            .border(layout::HAIRLINE, ring)
            .group_opacity(1.0, 0.0)
            .a11y_hidden();
        if spring != rune::Spring::NONE {
            ring_el = ring_el.motion(spring);
        }
        e = e.child(ring_el);
    }
    if disabled {
        e
    } else {
        k.interactive_with(e, look.hover, look.pressed)
    }
}

/// Label or glyph ink that firms up while the pointer is over the button.
fn inked(e: El, look: &ButtonLook) -> El {
    let e = e.color(look.ink).a11y_hidden();
    if look.hover_ink == look.ink {
        e
    } else {
        e.group_color(look.hover_ink)
    }
}

fn finish(k: &Kit, mut e: El, disabled: bool, press: Vec<Press>) -> El {
    if disabled {
        return e.dim(DISABLED_ALPHA).disabled(true);
    }
    for f in press {
        e = f(e);
    }
    if k.motion.control != rune::Spring::NONE {
        e.press_scale(PRESS_SCALE)
    } else {
        e
    }
}

fn dispatch(action: Action) -> Press {
    Box::new(move |e: El| {
        e.on_press_tx(move |s: &mut State, tx: &mut Tx| s.dispatch(action.clone(), tx))
    })
}

/// A text button: `Button::new(label).variant(Variant::Primary).dispatch(action).build(k)`.
pub struct Button {
    label: String,
    key: Option<String>,
    custom: Option<Box<dyn FnOnce(TextStyle, Color) -> El>>,
    variant: Variant,
    size: Size,
    icon: Option<&'static Icon>,
    disabled: bool,
    expanded: Option<bool>,
    selected: Option<bool>,
    help: Option<String>,
    shortcut: Option<String>,
    truncate: bool,
    chevron: bool,
    press: Vec<Press>,
}

impl Button {
    pub fn new(label: impl Into<String>) -> Button {
        Button {
            label: label.into(),
            key: None,
            custom: None,
            variant: Variant::Secondary,
            size: Size::Regular,
            icon: None,
            disabled: false,
            expanded: None,
            selected: None,
            help: None,
            shortcut: None,
            truncate: false,
            chevron: false,
            press: Vec::new(),
        }
    }
    pub fn key(mut self, key: impl Into<String>) -> Self {
        self.key = Some(key.into());
        self
    }
    pub fn variant(mut self, v: Variant) -> Self {
        self.variant = v;
        self
    }
    pub fn size(mut self, size: Size) -> Self {
        self.size = size;
        self
    }
    pub fn icon(mut self, i: &'static Icon) -> Self {
        self.icon = Some(i);
        self
    }
    /// Draws the label with `f(font, ink)` instead of plain text; the accessible name stays
    /// the label given to [`Button::new`].
    pub fn label_with(mut self, f: impl FnOnce(TextStyle, Color) -> El + 'static) -> Self {
        self.custom = Some(Box::new(f));
        self
    }
    /// Lets the button shrink below its label, which then ends in an ellipsis.
    pub fn truncate(mut self) -> Self {
        self.truncate = true;
        self
    }
    /// A trailing chevron: the button opens a menu or popover of choices.
    pub fn chevron(mut self) -> Self {
        self.chevron = true;
        self
    }
    pub fn disabled(mut self, disabled: bool) -> Self {
        self.disabled = disabled;
        self
    }
    /// The trigger of a menu or popover, open or not.
    pub fn expanded(mut self, open: bool) -> Self {
        self.expanded = Some(open);
        self
    }
    /// One of a set of choices (a chip or a tab), chosen or not.
    pub fn selected(mut self, on: bool) -> Self {
        self.selected = Some(on);
        self
    }
    pub fn help(mut self, h: impl Into<String>) -> Self {
        self.help = Some(h.into());
        self
    }
    pub fn shortcut(mut self, s: impl Into<String>) -> Self {
        self.shortcut = Some(s.into());
        self
    }
    pub fn on_press<S: 'static>(mut self, f: impl Fn(&mut S) + 'static) -> Self {
        self.press.push(Box::new(move |e: El| e.on_press(f)));
        self
    }
    pub fn on_press_tx<S: 'static>(mut self, f: impl Fn(&mut S, &mut Tx) + 'static) -> Self {
        self.press.push(Box::new(move |e: El| e.on_press_tx(f)));
        self
    }
    /// Dispatches `action` when pressed; `None` disables the button.
    pub fn dispatch(mut self, action: impl Into<Option<Action>>) -> Self {
        match action.into() {
            Some(action) => self.press.push(dispatch(action)),
            None => self.disabled = true,
        }
        self
    }

    pub fn build(self, k: &Kit) -> El {
        let (h, px, font, glyph) = metrics(k, self.size);
        let mut look = theme::button_look(k, self.variant);
        if self.expanded == Some(true) || self.selected == Some(true) {
            look = held(k, look, self.variant);
        }
        let tip = match (&self.help, &self.shortcut) {
            (Some(h), Some(s)) => Some(format!("{h}  {s}")),
            (None, Some(s)) => Some(format!("{}  {s}", self.label)),
            (Some(h), None) => Some(h.clone()),
            (None, None) => None,
        };
        let mut e = surface(k, &look, h, self.disabled)
            .label(self.label.clone())
            .px(px)
            .description(self.help.clone().unwrap_or_default());
        if let Some(key) = self.key {
            e = e.key(key);
        }
        if let Some(t) = tip {
            e = e.help(t);
        }
        if let Some(s) = self.shortcut.filter(|s| !s.is_empty()) {
            e = e.shortcut_hint(s);
        }
        if let Some(open) = self.expanded {
            e = e.expanded(open);
        }
        if let Some(on) = self.selected {
            e = e.checked(on);
        }
        if let Some(i) = self.icon {
            e = e.child(inked(icon(i, glyph).key("icon"), &look));
        }
        e = match self.custom {
            Some(f) => e.child(f(font, look.ink).a11y_hidden()),
            None => {
                let label = text(self.label).key("label").font(font);
                e.child(inked(
                    if self.truncate {
                        label.truncate().shrink()
                    } else {
                        label
                    },
                    &look,
                ))
            }
        };
        if self.chevron {
            e = e.child(inked(
                icon(k.glyph.chevron_down, 12.0).key("chevron"),
                &look,
            ));
        }
        if self.truncate {
            e = e.shrink().min_w(0.0);
        }
        finish(k, e, self.disabled, self.press)
    }
}

/// A square icon-only button, [`Variant::Quiet`] unless set. Give it a [`label`](Self::label)
/// or [`help`](Self::help): the glyph says nothing to a screen reader.
pub struct IconButton {
    icon: &'static Icon,
    variant: Variant,
    size: Size,
    label: Option<String>,
    help: Option<String>,
    disabled: bool,
    expanded: Option<bool>,
    press: Vec<Press>,
}

impl IconButton {
    pub fn new(i: &'static Icon) -> IconButton {
        IconButton {
            icon: i,
            variant: Variant::Quiet,
            size: Size::Regular,
            label: None,
            help: None,
            disabled: false,
            expanded: None,
            press: Vec::new(),
        }
    }
    pub fn variant(mut self, v: Variant) -> Self {
        self.variant = v;
        self
    }
    pub fn size(mut self, size: Size) -> Self {
        self.size = size;
        self
    }
    /// The accessible name: what the button does, as "Close".
    pub fn label(mut self, l: impl Into<String>) -> Self {
        self.label = Some(l.into());
        self
    }
    /// The tooltip; also the accessible name when no [`label`](Self::label) is set, and the
    /// description when one is.
    pub fn help(mut self, h: impl Into<String>) -> Self {
        self.help = Some(h.into());
        self
    }
    pub fn disabled(mut self, disabled: bool) -> Self {
        self.disabled = disabled;
        self
    }
    pub fn expanded(mut self, open: bool) -> Self {
        self.expanded = Some(open);
        self
    }
    pub fn on_press<S: 'static>(mut self, f: impl Fn(&mut S) + 'static) -> Self {
        self.press.push(Box::new(move |e: El| e.on_press(f)));
        self
    }
    pub fn on_press_tx<S: 'static>(mut self, f: impl Fn(&mut S, &mut Tx) + 'static) -> Self {
        self.press.push(Box::new(move |e: El| e.on_press_tx(f)));
        self
    }
    /// Dispatches `action` when pressed.
    pub fn dispatch(mut self, action: Action) -> Self {
        self.press.push(dispatch(action));
        self
    }

    pub fn build(self, k: &Kit) -> El {
        let (side, _, _, glyph) = metrics(k, self.size);
        let mut look = theme::button_look(k, self.variant);
        if self.expanded == Some(true) {
            look = held(k, look, self.variant);
        }
        let mut e = surface(k, &look, side, self.disabled).w(side);
        if let (Some(_), Some(h)) = (&self.label, &self.help) {
            e = e.description(h.clone());
        }
        if let Some(h) = &self.help {
            e = e.help(h.clone());
        }
        if let Some(l) = self.label.or(self.help) {
            e = e.label(l);
        }
        if let Some(open) = self.expanded {
            e = e.expanded(open);
        }
        e = e.child(inked(icon(self.icon, glyph).key("icon"), &look));
        finish(k, e, self.disabled, self.press)
    }
}

/// How a [`Segmented`] control takes width.
enum Width {
    /// Equal segments, each as wide as the widest label needs, or sharing the width given.
    Fit,
    /// The parent's width, shared by the weights given (equal when empty).
    Fill(Vec<f32>),
}

type Pick = Rc<dyn Fn(&mut State, usize, &mut Tx)>;

/// A short single choice as segments on a recessed track, the chosen one raised on it:
/// `Segmented::new(&labels, Some(1)).label("View").on_pick(f).build(k)`. Segments are keyed
/// `segment{i}`.
pub struct Segmented {
    labels: Vec<String>,
    names: Vec<String>,
    selected: Option<usize>,
    size: Size,
    width: Width,
    label: Option<String>,
    disabled: bool,
    pick: Option<Pick>,
}

impl Segmented {
    pub fn new<S: AsRef<str>>(labels: &[S], selected: Option<usize>) -> Segmented {
        Segmented {
            labels: labels.iter().map(|l| l.as_ref().to_owned()).collect(),
            names: Vec::new(),
            selected,
            size: Size::Regular,
            width: Width::Fit,
            label: None,
            disabled: false,
            pick: None,
        }
    }
    /// The accessible name of the choice the segments make ("View").
    pub fn label(mut self, l: impl Into<String>) -> Self {
        self.label = Some(l.into());
        self
    }
    /// Accessible names for segments whose labels are abbreviations, in order.
    pub fn names<S: AsRef<str>>(mut self, names: &[S]) -> Self {
        self.names = names.iter().map(|n| n.as_ref().to_owned()).collect();
        self
    }
    pub fn size(mut self, size: Size) -> Self {
        self.size = size;
        self
    }
    /// Fill the parent's width, segment `i` taking a `weights[i]` share (equal when empty).
    pub fn fill(mut self, weights: &[f32]) -> Self {
        self.width = Width::Fill(weights.to_vec());
        self
    }
    pub fn disabled(mut self, disabled: bool) -> Self {
        self.disabled = disabled;
        self
    }
    pub fn on_pick(mut self, f: impl Fn(&mut State, usize, &mut Tx) + 'static) -> Self {
        self.pick = Some(Rc::new(f));
        self
    }

    pub fn build(self, k: &Kit) -> El {
        let look = theme::segment_look(k);
        let (h, px, font, _) = metrics(k, self.size);
        let spring = motion::control(motion::of(k));
        let n = self.labels.len().max(1);
        let mut root = row()
            .role("radiogroup")
            .focus_group()
            .h(h)
            .padding(TRACK_INSET)
            .gap(TRACK_INSET)
            .center_y()
            .radius(layout::CONTROL_RADIUS)
            .fill(look.track);
        if let Some(l) = self.label {
            root = root.label(l);
        }
        root = match &self.width {
            Width::Fit => root.equal_columns(n),
            Width::Fill(_) => root.w_full(),
        };
        for (i, label) in self.labels.into_iter().enumerate() {
            let on = self.selected == Some(i);
            let name = self.names.get(i).cloned().unwrap_or_else(|| label.clone());
            let mut ink = text(label)
                .key("label")
                .font(font)
                .color(if on { look.selected_ink } else { look.ink })
                .truncate()
                .shrink()
                .a11y_hidden();
            let mut seg = row()
                .key(format!("segment{i}"))
                .role("radio")
                .label(name)
                .checked(on)
                .position_in_set(i + 1, n)
                .focusable(!self.disabled)
                .focus_selected(on)
                .focus_ring(2.0, 1.0, k.c.border_focus)
                .disabled(self.disabled)
                .min_w(0.0)
                .shrink()
                .h(h - 2.0 * TRACK_INSET)
                .px(px - TRACK_INSET)
                .center()
                .radius(layout::CONTROL_RADIUS - TRACK_INSET)
                .motion(spring)
                .hover_motion(spring, spring);
            if let Width::Fill(weights) = &self.width {
                seg = seg.grow(weights.get(i).copied().unwrap_or(1.0));
            }
            if on {
                seg = seg.fill(look.selected).border(layout::HAIRLINE, look.ring);
            } else if !self.disabled {
                seg = k.interactive(seg.hover_group());
                ink = ink.group_color(look.selected_ink);
            }
            seg = seg.child(ink);
            if !self.disabled
                && let Some(pick) = &self.pick
            {
                let pick = pick.clone();
                seg = seg.on_press_tx(move |s: &mut State, tx: &mut Tx| pick(s, i, tx));
            }
            root = root.child(seg);
        }
        if self.disabled {
            root.dim(DISABLED_ALPHA)
        } else {
            root
        }
    }
}

/// A horizontal, half-point ink rule for separating stacked sections.
pub fn hairline_h(k: &Kit) -> El {
    el().w_full()
        .h(layout::HAIRLINE)
        .pixel_snap(false)
        .fill(k.c.border_base)
        .a11y_hidden()
}

/// A vertical ink rule. Place it in a row with a bounded height.
pub fn hairline_v(k: &Kit) -> El {
    el().w(layout::HAIRLINE)
        .h_full()
        .pixel_snap(false)
        .fill(k.c.border_base)
        .a11y_hidden()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CardTone {
    Surface,
    Raised,
    Subtle,
}

/// A matte card without implicit padding; set `.padding(..)` on the returned shell if needed.
pub fn card(k: &Kit, tone: CardTone, child: El) -> El {
    let fill = match tone {
        CardTone::Surface => k.c.bg_base,
        CardTone::Raised => k.c.layer_01,
        CardTone::Subtle => k.c.layer_02,
    };
    col()
        .radius(layout::CARD_RADIUS)
        .fill(fill)
        .border(layout::HAIRLINE, k.c.border_base)
        .child(child)
}

/// Paint the paper frame on `child` without changing its layout, meaning or handlers.
pub fn field_shell(k: &Kit, focused: bool, child: El) -> El {
    let (fill, border) = if focused {
        (k.c.layer_01, k.c.border_focus)
    } else {
        (k.c.bg_base, k.c.border_strong)
    };
    let spring = motion::control(motion::of(k));
    let shell = child
        .radius(layout::CONTROL_RADIUS)
        .fill(fill)
        .border(layout::HAIRLINE, border);
    if spring == rune::Spring::NONE {
        shell
    } else {
        shell.motion(spring).transition(rune::Transition::none())
    }
}

/// A configured kit input with a matte frame. Pass the bound editor's `TextEdit::focused`.
/// Set names, placeholders, dimensions and event handlers on the input builder first.
pub fn text_field(k: &Kit, focused: bool, input: TextInput) -> El {
    field_shell(k, focused, input.plain().build(k))
}

/// A paper field with the standard search glyph. The input builder keeps its own sizing.
pub fn search_field(k: &Kit, focused: bool, input: TextInput) -> El {
    text_field(
        k,
        focused,
        input.leading_icon(k.glyph.search).leading_icon_size(15.0),
    )
}

/// A reading-page title, its optional subtitle, and trailing actions.
pub fn page_header(
    k: &Kit,
    title: impl Into<String>,
    subtitle: Option<String>,
    trailing: Option<El>,
) -> El {
    let mut copy = col().key("copy").gap(4.0).grow(1.0).child(
        text(title)
            .key("title")
            .role("heading")
            .level(1)
            .font(theme::prose_style(26.0, 550.0, 32.0))
            .color(k.c.text_base)
            .wrap_anywhere(),
    );
    if let Some(subtitle) = subtitle {
        copy = copy.child(
            text(subtitle)
                .key("subtitle")
                .font(k.ty.body)
                .color(k.c.text_muted)
                .wrap_anywhere(),
        );
    }
    let mut header = row().w_full().center_y().gap(16.0).py(8.0).child(copy);
    if let Some(trailing) = trailing {
        header = header.child(trailing);
    }
    header
}

/// A quiet, sentence-case heading that separates groups without another rule.
pub fn section_label(k: &Kit, label: impl Into<String>) -> El {
    text(label)
        .role("heading")
        .level(2)
        .font(k.ty.text_xsmall_medium)
        .color(k.c.text_muted)
        .wrap_anywhere()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PillTone {
    Neutral,
    Accent,
    Success,
    Warning,
    Danger,
}

impl PillTone {
    fn ink(self, k: &Kit) -> Color {
        match self {
            Self::Neutral => k.c.text_muted,
            Self::Accent => k.c.text_accent,
            Self::Success => k.c.success.fg,
            Self::Warning => k.c.warning.fg,
            Self::Danger => k.c.danger.fg,
        }
    }
}

/// A non-interactive status label. Its ink has AA contrast on the recessed paper.
pub fn pill(k: &Kit, tone: PillTone, label: impl Into<String>) -> El {
    row()
        .self_start()
        .center_y()
        .px(7.0)
        .py(1.0)
        .radius(layout::CONTROL_RADIUS)
        .fill(k.c.layer_02)
        .child(text(label).font(k.ty.text_xsmall_medium).color(tone.ink(k)))
}

/// A decorative dot to place beside a text status, not in place of it.
pub fn status_dot(k: &Kit, tone: PillTone) -> El {
    el().size(6.0, 6.0)
        .radius(3.0)
        .fill(tone.ink(k))
        .a11y_hidden()
}

/// Selection and pointer paint for a full-width row. The caller supplies its role and actions.
pub fn list_row(k: &Kit, selected: bool, child: El) -> El {
    let spring = motion::control(motion::of(k));
    k.interactive(control_motion(
        row()
            .w_full()
            .min_h(layout::ROW_HEIGHT)
            .px(8.0)
            .py(4.0)
            .center_y()
            .radius(layout::CONTROL_RADIUS)
            .fill(if selected {
                k.c.layer_02
            } else {
                Color::TRANSPARENT
            })
            .focus_ring(2.0, -1.0, k.c.border_focus)
            .child(child),
        spring,
    ))
}

/// A keyed fold. `header` names the disclosure through its visible content and should not
/// contain another control. The body is mounted only while open, so callers can skip building
/// expensive body content while closed.
pub fn disclosure(
    k: &Kit,
    key: impl Into<String>,
    open: bool,
    header: El,
    body: El,
    on_toggle: impl Fn(&mut State, &mut Tx) + 'static,
) -> El {
    let trigger = list_row(
        k,
        false,
        row()
            .grow(1.0)
            .center_y()
            .gap(8.0)
            .child(
                icon(
                    if open {
                        k.glyph.chevron_down
                    } else {
                        k.glyph.caret_right
                    },
                    12.0,
                )
                .color(k.c.icon_muted)
                .a11y_hidden(),
            )
            .child(header),
    )
    .key("trigger")
    .role("button")
    .expanded(open)
    .focusable(true)
    .on_press_tx(on_toggle);
    let mut fold = col().key(key).w_full().child(trigger);
    if open {
        fold = fold.child(
            col()
                .key("body")
                .w_full()
                .transition(motion::disclosure(motion::of(k)))
                .child(body),
        );
    }
    fold
}

fn callout_surface(k: &Kit, tone: PillTone, content: El) -> El {
    card(
        k,
        CardTone::Subtle,
        row()
            .w_full()
            .gap(8.0)
            .items_start()
            .child(status_dot(k, tone).mt(7.0))
            .child(content.grow(1.0).min_w(0.0)),
    )
    .w_full()
    .px(12.0)
    .py(8.0)
    .transition(motion::banner(motion::of(k)))
}

/// A matte note with a status mark and optional title. The body may contain rich content.
pub fn callout(k: &Kit, tone: PillTone, title: Option<String>, body: El) -> El {
    let mut copy = col().gap(3.0);
    if let Some(title) = title {
        copy = copy.child(
            text(title)
                .font(k.ty.body_medium)
                .color(k.c.text_base)
                .wrap_anywhere(),
        );
    }
    callout_surface(k, tone, copy.child(body))
}

/// A confirmation bar with caller-provided localized labels, actions and button variants.
pub fn inline_confirm(k: &Kit, tone: PillTone, message: El, confirm: Button, cancel: Button) -> El {
    let cancel = if cancel.key.is_none() {
        cancel.key("cancel")
    } else {
        cancel
    };
    let confirm = if confirm.key.is_none() {
        confirm.key("confirm")
    } else {
        confirm
    };
    callout_surface(
        k,
        tone,
        col().min_w(0.0).gap(8.0).child(message).child(
            row()
                .w_full()
                .flex_wrap()
                .gap(6.0)
                .justify_end()
                .child(cancel.build(k))
                .child(confirm.build(k)),
        ),
    )
}

/// The running indicator. Render it only for the activity that owns animation; other rows
/// should use a static status mark. Without a label it is decorative and needs adjacent status
/// text for assistive technology.
pub fn ink_pulse(k: &Kit, label: Option<&str>) -> El {
    let full = motion::of(k) == Motion::Full;
    let mut mark = row().key("mark").size(16.0, 14.0).center().a11y_hidden();
    mark = match (full, label) {
        (true, Some(_)) => mark.clip_fade(3.0, 0.0, 3.0, 0.0).child(
            el().key("sweep")
                .size(10.0, 2.0)
                .pixel_snap(false)
                .linear_gradient(
                    std::f32::consts::FRAC_PI_2,
                    [
                        (0.0, Color::TRANSPARENT),
                        (0.5, k.c.text_accent),
                        (1.0, Color::TRANSPARENT),
                    ],
                )
                .looping(LoopSpec::slide(2.4, [-1.4, 0.0], [1.4, 0.0])),
        ),
        (true, None) => mark
            .child(status_dot(k, PillTone::Accent).looping(LoopSpec::opacity(1.6, 0.0, 0.55, 1.0))),
        (false, _) => mark.child(text("·").font(k.ty.ui_medium).color(k.c.text_muted)),
    };
    if let Some(label) = label {
        row()
            .role("status")
            .center_y()
            .gap(4.0)
            .child(mark)
            .child(text(label).font(k.ty.text_small).color(k.c.text_muted))
    } else {
        mark
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn state(dark: bool, level: Motion) -> State {
        let mut s = State::default();
        s.dark = Some(dark);
        s.daemon.profile = serde_json::json!({"animations": match level {
            Motion::Full => "full",
            Motion::Subtle => "subtle",
            Motion::Off => "off",
        }});
        s
    }

    fn test_kit(s: &State, cx: &mut rune::Cx<State>) -> &'static Kit {
        let level = Motion::parse(s.daemon.profile["animations"].as_str().unwrap());
        cx.reduced_motion(level.reduced());
        theme::kit(s.dark.unwrap(), level)
    }

    #[test]
    fn primitives_present_paper_and_only_full_runs_the_indicator() {
        for dark in [false, true] {
            let p = theme::paper(dark);
            for level in [Motion::Full, Motion::Subtle, Motion::Off] {
                let mut rt = rune::Runtime::new(
                    state(dark, level),
                    |s, cx| {
                        let k = test_kit(s, cx);
                        col()
                            .child(page_header(
                                k,
                                "Notebook",
                                Some("Recent work".into()),
                                Some(text("New")),
                            ))
                            .child(section_label(k, "Today").key("section"))
                            .child(hairline_h(k).key("rule"))
                            .child(row().h(24.0).child(hairline_v(k).key("divider")))
                            .child(card(k, CardTone::Surface, text("Sheet")).key("sheet"))
                            .child(card(k, CardTone::Raised, text("Note")).key("note"))
                            .child(card(k, CardTone::Subtle, text("Recess")).key("recess"))
                            .child(text_field(k, false, TextInput::new(&s.composer)).key("plain"))
                            .child(
                                search_field(k, true, TextInput::new(&s.search).label("Find"))
                                    .key("search"),
                            )
                            .child(list_row(k, true, text("Selection")).key("selected"))
                            .child(pill(k, PillTone::Warning, "Waiting").key("pill"))
                            .child(status_dot(k, PillTone::Success).key("status"))
                            .child(
                                callout(
                                    k,
                                    PillTone::Accent,
                                    Some("Update".into()),
                                    text("Available"),
                                )
                                .key("callout"),
                            )
                            .child(ink_pulse(k, Some("Working")).key("pulse"))
                            .child(ink_pulse(k, None).key("dot"))
                    },
                    (440.0, 600.0),
                    rune::Env::new(dark, 1.0),
                );
                rt.frame(0.0);
                let elements = rt.elements();
                let at = |key: &str| {
                    elements
                        .iter()
                        .find(|e| e.key.as_deref() == Some(key))
                        .unwrap()
                };
                assert_eq!(at("title").level, Some(1));
                assert_eq!(at("section").level, Some(2));
                assert_eq!(at("rule").target[3], 0.5);
                assert_eq!(at("divider").target[2], 0.5);
                assert_eq!(at("rule").fill, p.border);
                assert_eq!(at("divider").fill, p.border);
                for (key, fill) in [
                    ("sheet", p.surface),
                    ("note", p.raised),
                    ("recess", p.hover),
                ] {
                    assert_eq!(at(key).radius, 12.0);
                    assert_eq!(at(key).fill, fill);
                }
                for (key, fill) in [
                    ("plain", p.surface),
                    ("search", p.raised),
                    ("selected", p.hover),
                ] {
                    assert_eq!(at(key).radius, 8.0);
                    assert_eq!(at(key).fill, fill);
                }
                assert_eq!(at("pill").fill, p.hover);
                assert_eq!(at("status").fill, p.success);
                assert_eq!(at("callout").radius, 12.0);
                assert_eq!(at("pulse").role, "status");
                let loops = elements.iter().filter(|e| e.loop_phase.is_some()).count();
                assert_eq!(loops, if level == Motion::Full { 2 } else { 0 });
            }
        }
    }

    #[test]
    fn disclosure_and_confirmation_use_normal_button_dispatch() {
        for (dark, level) in [
            (false, Motion::Full),
            (true, Motion::Subtle),
            (true, Motion::Off),
        ] {
            let mut rt = rune::Runtime::new(
                state(dark, level),
                |s, cx| {
                    let k = test_kit(s, cx);
                    col().child(disclosure(
                        k,
                        "fold",
                        s.expanded.contains("fold"),
                        text("Details"),
                        inline_confirm(
                            k,
                            PillTone::Danger,
                            text("Remove this note?"),
                            Button::new("Remove")
                                .variant(Variant::Destructive)
                                .on_press(|s: &mut State| {
                                    s.expanded.insert("confirmed".into());
                                }),
                            Button::new("Cancel").on_press(|s: &mut State| {
                                s.expanded.remove("fold");
                            }),
                        ),
                        |s, _| {
                            if !s.expanded.remove("fold") {
                                s.expanded.insert("fold".into());
                            }
                        },
                    ))
                },
                (360.0, 200.0),
                rune::Env::new(dark, 1.0),
            );
            rt.frame(0.0);
            let press = |rt: &mut rune::Runtime<State>, key| {
                let (x, y) = rt.find(key).unwrap();
                rt.pointer_down(x, y);
                rt.pointer_up(x, y);
                for _ in 0..16 {
                    rt.frame(1.0 / 60.0);
                }
            };
            assert!(rt.find("body").is_none());
            press(&mut rt, "fold/trigger");
            assert!(rt.find("body").is_some());
            press(&mut rt, "confirm");
            assert!(rt.state.expanded.contains("confirmed"));
            press(&mut rt, "cancel");
            assert!(rt.find("body").is_none());
        }
    }
}
