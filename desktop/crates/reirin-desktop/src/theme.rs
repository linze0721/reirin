//! The warm paper theme (STANDARD.md, Desktop Client and Daemon Protocol): the light paper and dark ink
//! tokens, the rune-kit `Kit` built from them, the embedded serif and monospace faces, the
//! system sans for chrome, and the markdown style for transcript prose.
//!
//! Every colour a view paints comes from [`Paper`] or the [`kit`]; tints in the kit (hover,
//! layers, status backgrounds) are derived from the architecture tokens, never authored
//! separately.

use std::sync::{LazyLock, OnceLock};

use rune::{Color, Family, Shadow, Spring, TextStyle};
use rune_kit::{
    Elevation, Kit, MarkdownStyle, Motion as KitMotion, Palette, Radius, StateColors, Type,
};

/// The embedded serif's family name (its name table), for [`Family::Named`].
pub const SERIF_FAMILY: &str = "Source Serif 4 Variable";
/// The embedded monospace's family name; it fills the mono slot.
pub const MONO_FAMILY: &str = "JetBrains Mono";
/// The embedded sans that chrome uses where the platform has no UI sans to load.
const FALLBACK_SANS_FAMILY: &str = "Inter Variable";
/// Prose and headings.
pub const SERIF: Family = Family::Named(SERIF_FAMILY);
/// Chrome text weight: a book weight a touch above regular, so 14-point sans reads firm on
/// warm paper without turning bold.
pub const CHROME_WEIGHT: f32 = 430.0;

/// One colour spring for kit controls and Reirin's paper controls.
pub(crate) const CONTROL_MOTION: Spring = Spring::new(0.15, 0.0);

/// Source Serif 4 4.005 and JetBrains Mono 2.304, variable roman and italic, as released
/// (licenses in `desktop/assets/fonts` and `THIRD_PARTY_NOTICES.md`).
const EMBEDDED: [&[u8]; 4] = [
    include_bytes!("../../../assets/fonts/SourceSerif4Variable-Roman.ttf"),
    include_bytes!("../../../assets/fonts/SourceSerif4Variable-Italic.ttf"),
    include_bytes!("../../../assets/fonts/JetBrainsMono-Variable.ttf"),
    include_bytes!("../../../assets/fonts/JetBrainsMono-Italic-Variable.ttf"),
];

/// Inter 4.1 variable, as released, registered only when no system UI sans is found.
const FALLBACK_SANS: &[u8] = include_bytes!("../../../assets/fonts/InterVariable.ttf");

/// The architecture's theme tokens for one appearance. Text tokens (`text`, `secondary`,
/// `muted`, `accent` and the status hues) reach 4.5:1 on `bg`, `surface`, `raised` and
/// `hover`; the tests hold them to it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Paper {
    /// Sidebar and window paper.
    pub bg: Color,
    /// The main reading sheet.
    pub surface: Color,
    /// Floating surfaces: composer, popovers, dialogs, inputs.
    pub raised: Color,
    pub text: Color,
    /// Secondary text: row titles that are not selected, labels beside values.
    pub secondary: Color,
    pub muted: Color,
    /// Hairlines: translucent ink, so the same line reads on every surface.
    pub border: Color,
    /// Control outlines and hairlines under hover or focus.
    pub border_strong: Color,
    /// Opaque hover fill of a row or control on `surface` (the kit's `c.hover` overlay lands
    /// on it there).
    pub hover: Color,
    /// Opaque pressed or selected fill on `surface`.
    pub pressed: Color,
    pub accent: Color,
    pub success: Color,
    pub warning: Color,
    pub error: Color,
    /// Visual data series (`series_0` to `series_7`): eight distinct hues, each a text token.
    pub series: [Color; 8],
}

/// `#rrggbb` as a colour. Only called on the literals below, which the tests parse.
fn hex(s: &str) -> Color {
    rune::color::hex(s).unwrap_or_else(|| panic!("theme token {s:?} is not #rrggbb"))
}

fn build_paper(dark: bool) -> Paper {
    if dark {
        let pale = hex("#E8E6DC");
        Paper {
            bg: hex("#1F1E1D"),
            surface: hex("#262624"),
            raised: hex("#30302E"),
            text: hex("#FAF9F5"),
            secondary: hex("#C2C0B6"),
            muted: hex("#9C9A92"),
            border: pale.alpha(0.15),
            border_strong: pale.alpha(0.3),
            hover: hex("#31312E"),
            pressed: hex("#393937"),
            accent: hex("#DC8163"),
            success: hex("#8DB383"),
            warning: hex("#D8A24A"),
            error: hex("#E17D71"),
            series: [
                "#7FB2DE", "#DC8163", "#8DB383", "#D8A24A", "#C39BE0", "#E17D71", "#6CC2BA",
                "#B5B3AA",
            ]
            .map(hex),
        }
    } else {
        let ink = hex("#1F1E1D");
        Paper {
            bg: hex("#F5F4ED"),
            surface: hex("#FAF9F5"),
            raised: hex("#FFFFFF"),
            text: hex("#141413"),
            secondary: hex("#3D3D3A"),
            muted: hex("#6C6B66"),
            border: ink.alpha(0.15),
            border_strong: ink.alpha(0.3),
            hover: hex("#F0EEE6"),
            pressed: hex("#E8E6DC"),
            accent: hex("#A85236"),
            success: hex("#4B7547"),
            warning: hex("#8F5C0E"),
            error: hex("#B23A2E"),
            series: [
                "#2F6690", "#A85236", "#4B7547", "#8F5C0E", "#7A4B9A", "#B23A2E", "#1F6F6B",
                "#5C5B57",
            ]
            .map(hex),
        }
    }
}

/// Shared geometry (STANDARD.md, Desktop Client and Daemon Protocol). Views take sizes from here so the
/// reading column, the composer and the cards line up and share one corner scale.
pub mod layout {
    /// The transcript, composer, pending cards and the empty state share this column.
    pub const READING_WIDTH: f32 = 728.0;
    /// Horizontal gutter around the reading column on narrow windows.
    pub const GUTTER: f32 = 24.0;
    /// Buttons, inputs, menu rows and chips.
    pub const CONTROL_RADIUS: f32 = 8.0;
    /// Code blocks, tool groups, permission and question cards, popovers.
    pub const CARD_RADIUS: f32 = 12.0;
    /// The composer and modal dialogs.
    pub const COMPOSER_RADIUS: f32 = 16.0;
    /// Sidebar, menu and list rows.
    pub const ROW_HEIGHT: f32 = 30.0;
    /// Width of every border and outline ring.
    pub const HAIRLINE: f32 = 0.5;
}

/// The composer at rest, hovered or focused (`state` 0, 1, 2): one soft drop and a hairline
/// ring, both stronger once lifted. Popovers and dialogs share the rest and lifted looks
/// through the kit's `floating` and `overlay` elevation.
pub fn composer_shadow(dark: bool, state: u8) -> Vec<Shadow> {
    float(dark, state > 0)
}

/// `0 4 20` black at 3.5% (7.5% lifted) and a ring of ink at 15% (30% lifted); under dark
/// ink the drop is deeper black and the ring pale ink.
fn float(dark: bool, lifted: bool) -> Vec<Shadow> {
    let p = paper(dark);
    let alpha = match (dark, lifted) {
        (false, false) => 0.035,
        (false, true) => 0.075,
        (true, false) => 0.2,
        (true, true) => 0.35,
    };
    let ring_color = if lifted { p.border_strong } else { p.border };
    vec![drop(4.0, 20.0, Color::BLACK.alpha(alpha)), ring(ring_color)]
}

/// Light paper (`dark == false`) or dark ink tokens.
pub fn paper(dark: bool) -> Paper {
    static PAPER: LazyLock<[Paper; 2]> = LazyLock::new(|| [build_paper(false), build_paper(true)]);
    PAPER[dark as usize]
}

/// The reirin `animations` setting (off, subtle, full) as the desktop applies it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Default)]
pub enum Motion {
    /// Static: no transitions and no looping indicators.
    Off,
    /// Short fades and essential activity motion without travel or ink diffusion.
    Subtle,
    /// Full ink diffusion and control, layout and presence transitions.
    #[default]
    Full,
}

impl Motion {
    /// The profile value as the daemon reports it (`profile.animations`); anything else is the
    /// setting's default, full.
    pub fn parse(value: &str) -> Motion {
        match value {
            "off" => Motion::Off,
            "subtle" => Motion::Subtle,
            _ => Motion::Full,
        }
    }

    /// The level after the OS reduced-motion preference (`Cx::system_reduced_motion`), which
    /// turns all motion off as Rune does for its own loops.
    pub fn effective(self, system_reduced: bool) -> Motion {
        if system_reduced { Motion::Off } else { self }
    }

    /// Whether the commit reduces motion: pass to `Cx::reduced_motion`, which stops looping
    /// indicators and makes travel jump.
    pub fn reduced(self) -> bool {
        self == Motion::Off
    }
}

/// `a` moved `t` of the way to `b` in Oklab, so tints of a hue over paper keep its warmth.
fn blend(a: Color, b: Color, t: f32) -> Color {
    let (x, y) = (a.to_oklab(), b.to_oklab());
    Color::from_oklab([0, 1, 2, 3].map(|i| x[i] + (y[i] - x[i]) * t))
}

/// `c` at Oklab lightness `l`, keeping `chroma` of its colourfulness: a deeper shade of a hue.
fn shade(c: Color, l: f32, chroma: f32) -> Color {
    let [_, a, b, alpha] = c.to_oklab();
    Color::from_oklab([l, a * chroma, b * chroma, alpha])
}

/// Source-over of straight-alpha `top` on `bottom`.
fn over(top: Color, bottom: Color) -> Color {
    let a = top.a + bottom.a * (1.0 - top.a);
    if a <= 0.0 {
        return Color::TRANSPARENT;
    }
    let mix = |t: f32, b: f32| (t * top.a + b * bottom.a * (1.0 - top.a)) / a;
    Color {
        r: mix(top.r, bottom.r),
        g: mix(top.g, bottom.g),
        b: mix(top.b, bottom.b),
        a,
    }
}

fn ring(color: Color) -> Shadow {
    Shadow {
        spread: layout::HAIRLINE,
        color,
        ..Shadow::default()
    }
}

fn drop(y: f32, blur: f32, color: Color) -> Shadow {
    Shadow {
        y,
        blur,
        color,
        ..Shadow::default()
    }
}

fn build_kit(dark: bool, motion: Motion) -> Kit {
    let p = paper(dark);
    // Straight-alpha overlays authored for sRGB blending, solved over the surface when the
    // window blends in linear light.
    let a = |c: Color, alpha: f32| rune::theme::for_blend(c.alpha(alpha), p.surface);
    let white = Color::WHITE;
    let black = Color::BLACK;
    // The switch's off track: a solid ink tint, visible on every surface.
    let layer_04 = blend(p.surface, p.text, if dark { 0.22 } else { 0.17 });
    let faint = blend(p.muted, p.surface, 0.35);
    // Hover and press overlays land exactly on the `hover` and `pressed` tokens over the
    // surface: a warm umber on paper, pale ink under ink.
    let (hover, pressed) = if dark {
        (a(p.text, 0.05), a(p.text, 0.09))
    } else {
        let umber = hex("#594803");
        (a(umber, 0.062), a(umber, 0.107))
    };
    let state = |hue: Color| StateColors {
        bg: blend(p.surface, hue, if dark { 0.16 } else { 0.1 }),
        fg: hue,
        border: blend(p.surface, hue, if dark { 0.4 } else { 0.32 }),
        icon: hue,
    };
    // The send and stop button: white on light paper's terracotta (5.35:1); under ink a deeper
    // shade of the accent with a paper glyph, so the one solid accent never glares.
    let (send, on_send) = if dark {
        (shade(p.accent, 0.52, 0.9), p.text)
    } else {
        (p.accent, white)
    };
    let knob = if dark { p.text } else { p.raised };
    // The primary button: ink with a white label on paper; under ink a raised fill tinted
    // toward the accent with a paper label, warm rather than the brightest thing on screen.
    let (contrast, on_contrast) = if dark {
        (blend(p.raised, p.accent, 0.32), p.text)
    } else {
        (p.text, white)
    };
    let c = Palette {
        page: p.bg,
        // The base under kit panes (SplitView's main card), fields and select triggers is the
        // reading sheet, so panes join the shell's sheet without a seam and fields read as a
        // hairline on the page; popovers and menus float on `layer_01` (`raised`).
        bg_base: p.surface,
        bg_deep: p.bg,
        layer_01: p.raised,
        layer_02: p.hover,
        layer_03: p.pressed,
        layer_04,
        bg_inverse: p.text,
        bg_contrast: contrast,
        // Secondary buttons: a hairline ring on paper; under ink a faint pale fill as well,
        // since a ring alone reads as no button at all on dark surfaces.
        bg_button_neutral: if dark {
            a(p.text, 0.07)
        } else {
            Color::TRANSPARENT
        },
        bg_icon_button_contrast: send,
        bg_accent: p.accent,
        // Reirin-authored ramps are clear; the kit's neutral light ramp matches its base.
        submit_highlight: Color::TRANSPARENT,
        submit_hover: if dark {
            white.alpha(0.08)
        } else {
            black.alpha(0.08)
        },
        submit_fg: on_send,
        submit_icon: on_send,
        text_base: p.text,
        text_muted: p.muted,
        // Rune Kit uses this as the placeholder ink, including in its plain fields.
        text_faint: p.muted,
        text_inverse: p.surface,
        text_contrast: on_contrast,
        text_accent: p.accent,
        icon_base: p.text,
        icon_muted: p.muted,
        icon_faint: faint,
        icon_inverse: p.surface,
        icon_contrast: on_contrast,
        icon_accent: p.accent,
        border_muted: p.border,
        border_base: p.border,
        border_strong: p.border_strong,
        border_focus: p.accent,
        hover,
        pressed,
        // The primary lightens under the pointer in both appearances and darkens while held,
        // which also keeps the send glyph above 4.5:1.
        contrast_hover: white.alpha(if dark { 0.06 } else { 0.1 }),
        contrast_pressed: black.alpha(if dark { 0.1 } else { 0.12 }),
        scrim: a(hex("#141413"), if dark { 0.5 } else { 0.2 }),
        depth_top: Color::TRANSPARENT,
        depth_bottom: Color::TRANSPARENT,
        white: p.surface,
        black,
        knob,
        knob_on: knob,
        success: state(p.success),
        warning: state(p.warning),
        danger: state(p.error),
        info: StateColors {
            bg: blend(p.surface, p.accent, if dark { 0.12 } else { 0.07 }),
            fg: p.text,
            border: blend(p.surface, p.accent, 0.3),
            icon: p.accent,
        },
        surface_base: p.hover,
        surface_weak: p.hover,
        surface_hover: hover,
        surface_raised: p.raised,
        surface_raised_base: p.raised,
        surface_raised_hover: over(hover, p.raised),
        surface_float: p.text,
        surface_disabled: p.hover,
        border_weak: p.border,
        border_hover: p.border_strong,
        border_active: p.accent,
        border_disabled: p.border,
        text_strong: p.text,
        text_weak: p.muted,
        text_invert_strong: p.bg,
        icon_weaker: faint,
        std_border: p.border_strong,
        std_icon: p.muted,
        std_icon_invert: p.raised,
        std_icon_strong: p.text,
        std_text: p.text,
    };
    // Almost no shadows: floating surfaces get one soft drop and a hairline, everything else
    // at most a hairline.
    let rest = float(dark, false);
    let elevation = Elevation {
        raised: vec![ring(p.border)],
        floating: rest.clone(),
        overlay: float(dark, true),
        // Fields and select triggers: a strong hairline, no drop.
        button_neutral: vec![ring(p.border_strong)],
        button_contrast: Vec::new(),
        elements: vec![ring(p.border)],
        switch_off: Vec::new(),
        switch_on: Vec::new(),
        // The standard menu draws its own border, so only the drop.
        md: rest[..1].to_vec(),
        knob: vec![drop(1.0, 2.0, black.alpha(if dark { 0.3 } else { 0.12 }))],
    };
    // Chrome is the system sans at 14 and a book weight a touch above regular; emphasis
    // stops at 500.
    let ui = TextStyle::new(14.0, CHROME_WEIGHT).lh(20.0);
    let medium = |s: TextStyle| TextStyle { weight: 500.0, ..s };
    let small = TextStyle::new(11.0, CHROME_WEIGHT).lh(14.0);
    let body = TextStyle::new(14.0, CHROME_WEIGHT).lh(21.0);
    let text_small = TextStyle::new(13.0, CHROME_WEIGHT).lh(19.5);
    let text_xsmall = TextStyle::new(12.0, CHROME_WEIGHT).lh(18.0);
    let ty = Type {
        ui,
        ui_medium: medium(ui),
        ui_compact: ui.lh(18.0),
        small,
        small_medium: medium(small),
        body,
        body_medium: medium(body),
        text_small,
        text_small_medium: medium(text_small),
        text_xsmall,
        text_xsmall_medium: medium(text_xsmall),
        mono: code(12.0),
    };
    let transitions = |spring: Spring| {
        if motion == Motion::Full {
            spring
        } else {
            Spring::NONE
        }
    };
    Kit {
        dark,
        c,
        elevation,
        glyph: rune_kit::glyphs::DEFAULT,
        ty,
        radius: Radius {
            xs: 2.0,
            sm: 4.0,
            md: layout::CONTROL_RADIUS,
            lg: layout::CARD_RADIUS,
            xl: layout::COMPOSER_RADIUS,
        },
        motion: KitMotion {
            control: transitions(CONTROL_MOTION),
            overlay: transitions(Spring::new(0.22, 0.0)),
            disclosure: transitions(Spring::new(0.28, 0.0)),
        },
        blend_over: Some(p.surface),
        // Rings keep their authored colour: fields use the strong hairline, lifted floats too.
        ring: None,
        invalid_text: false,
    }
}

/// The kit for one appearance and motion level, resolved for the blend mode of the window
/// building the view (`rune::theme::blends_srgb`). Get it in the view rather than keeping it.
pub fn kit(dark: bool, motion: Motion) -> &'static Kit {
    static KITS: [[[OnceLock<Kit>; 3]; 2]; 2] =
        [const { [const { [const { OnceLock::new() }; 3] }; 2] }; 2];
    let srgb = rune::theme::blends_srgb();
    KITS[dark as usize][srgb as usize][motion as usize]
        .get_or_init(|| rune::theme::with_blend(srgb, || build_kit(dark, motion)))
}

/// What a button is for (STANDARD.md, Desktop Client and Daemon Protocol). Every text, icon, chip and
/// segmented button in the desktop is one of these, painted by `views::paper`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Variant {
    /// The one main action of a card, dialog or page: Allow once, Sign in.
    Primary,
    /// The alternatives beside a primary: Always allow, Connect, Sign out.
    #[default]
    Secondary,
    /// Actions inside rows and running text, in full ink.
    Ghost,
    /// Toolbar, chin and row actions and chips: muted ink that firms up under the pointer.
    Quiet,
    /// Deny, Delete, Forget: red ink with a red tint under the pointer, never a red fill.
    Destructive,
    /// The composer's send and stop: the single solid accent on screen.
    Send,
}

/// How one button variant paints on whatever surface it sits on: `fill` at rest, the `hover`
/// and `pressed` overlays drawn over it, the label `ink` (`hover_ink` under the pointer and
/// while held), and an optional hairline `ring` that fades out as the hover fill arrives.
/// Translucent colours are straight-alpha for the kit's blend mode.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ButtonLook {
    pub fill: Color,
    pub hover: Color,
    pub pressed: Color,
    pub ink: Color,
    pub hover_ink: Color,
    pub ring: Option<Color>,
}

/// The look of `v` in the kit's appearance. Labels reach 4.5:1 on `bg`, `surface` and `raised`
/// at rest, hovered and pressed; the tests hold every variant to it.
pub fn button_look(k: &Kit, v: Variant) -> ButtonLook {
    let (c, p) = (&k.c, paper(k.dark));
    let tint = |hue: Color, alpha: f32| k.on(hue.alpha(alpha), p.surface);
    let quiet = |ink: Color, hover_ink: Color| ButtonLook {
        fill: Color::TRANSPARENT,
        hover: c.hover,
        pressed: c.pressed,
        ink,
        hover_ink,
        ring: None,
    };
    match v {
        Variant::Primary => ButtonLook {
            fill: c.bg_contrast,
            hover: k.on(c.contrast_hover, c.bg_contrast),
            pressed: k.on(c.contrast_pressed, c.bg_contrast),
            ink: c.text_contrast,
            hover_ink: c.text_contrast,
            ring: None,
        },
        // A hairline on paper; under ink a faint pale fill with a softer hairline.
        Variant::Secondary => ButtonLook {
            fill: c.bg_button_neutral,
            ring: Some(if k.dark { p.border } else { p.border_strong }),
            ..quiet(p.text, p.text)
        },
        Variant::Ghost => quiet(p.text, p.text),
        Variant::Quiet => quiet(p.muted, p.text),
        // Under ink the label is the error hue lifted a step toward paper, so it holds 4.5:1
        // over its own tint on raised surfaces.
        Variant::Destructive => {
            let ink = if k.dark {
                blend(p.error, p.text, 0.15)
            } else {
                p.error
            };
            ButtonLook {
                fill: Color::TRANSPARENT,
                hover: tint(p.error, 0.08),
                pressed: tint(p.error, 0.12),
                ink,
                hover_ink: ink,
                ring: None,
            }
        }
        Variant::Send => ButtonLook {
            fill: c.bg_icon_button_contrast,
            hover: k.on(c.submit_hover, c.bg_icon_button_contrast),
            pressed: k.on(c.contrast_pressed, c.bg_icon_button_contrast),
            ink: c.submit_fg,
            hover_ink: c.submit_fg,
            ring: None,
        },
    }
}

/// A segmented control's paint: a recessed `track`, the `selected` segment raised on it with
/// a hairline `ring`, and label inks for the other segments and the selected one.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct SegmentLook {
    pub track: Color,
    pub selected: Color,
    pub ring: Color,
    pub ink: Color,
    pub selected_ink: Color,
}

/// Light paper raises the selected segment as a white sheet; dark ink lifts it with pale ink
/// over the track, so it reads raised on the sidebar, the sheet and floating surfaces alike.
pub fn segment_look(k: &Kit) -> SegmentLook {
    let p = paper(k.dark);
    SegmentLook {
        track: k.c.hover,
        selected: if k.dark {
            k.on(p.text.alpha(0.1), p.surface)
        } else {
            p.raised
        },
        ring: p.border,
        ink: p.secondary,
        selected_ink: p.text,
    }
}

/// A line height on the 1-point grid.
fn line(size: f32, ratio: f32) -> f32 {
    (size * ratio).round()
}

/// Prose in the embedded serif: assistant text, headings, summaries.
pub const fn prose_style(size: f32, weight: f32, line_height: f32) -> TextStyle {
    TextStyle::new(size, weight).family(SERIF).lh(line_height)
}

/// Prose at `size` and `weight` in the serif, on a 1.55 line.
pub fn prose(size: f32, weight: f32) -> TextStyle {
    prose_style(size, weight, line(size, 1.55))
}

/// Code, tool output and diffs in the embedded monospace, on a 1.5 line.
pub fn code(size: f32) -> TextStyle {
    TextStyle::new(size, 400.0).mono().lh(line(size, 1.5))
}

/// Editorial markdown shared by the reader, inspector and pickers: serif body and headings,
/// monospace code, recessed code blocks, diagrams and diff tints.
pub fn markdown(k: &Kit) -> MarkdownStyle {
    let p = paper(k.dark);
    let c = &k.c;
    MarkdownStyle::from_kit(k)
        .body_font(prose_style(16.0, 400.0, 24.0))
        .heading_font(1, prose_style(22.0, 550.0, 30.0))
        .heading_font(2, prose_style(19.0, 550.0, 27.0))
        .heading_font(3, prose_style(16.0, 550.0, 24.0))
        .strong_weight(500.0)
        .code_block_font(TextStyle {
            line_height: 20.0,
            ..code(13.0)
        })
        .inline_code_font(0.88, 400.0)
        .inline_code_bg(k.alpha(p.text, if k.dark { 0.1 } else { 0.07 }))
        .code_block(p.hover, p.border)
        .link(p.accent)
        .link_underline(k.alpha(p.accent, 0.4))
        .quote_rule(c.layer_04)
        .rule(p.border)
        .diff(
            blend(p.raised, p.success, if k.dark { 0.14 } else { 0.12 }),
            blend(p.raised, p.error, if k.dark { 0.14 } else { 0.1 }),
        )
        .diff_hunk(p.muted)
        .diagram(p.raised, c.border_strong, k.alpha(p.text, 0.45))
        .diagram_surface(
            p.surface,
            p.border,
            k.alpha(p.text, if k.dark { 0.04 } else { 0.03 }),
        )
        .diagram_note(c.warning.bg, c.warning.border)
        .diagram_font(TextStyle::new(13.0, 400.0).lh(18.0))
}

/// The platform's UI sans: its family name and the font files to register, read once.
struct SystemSans {
    family: String,
    files: Vec<Vec<u8>>,
}

#[cfg(target_vendor = "apple")]
fn system_sans() -> Option<SystemSans> {
    // Rune loads SF (`System Font`) itself, with its symbol families.
    Some(SystemSans {
        family: "System Font".to_owned(),
        files: Vec::new(),
    })
}

#[cfg(windows)]
fn system_sans() -> Option<SystemSans> {
    let root = std::env::var_os("WINDIR")
        .or_else(|| std::env::var_os("SystemRoot"))
        .unwrap_or_else(|| "C:\\Windows".into());
    let dir = std::path::Path::new(&root).join("Fonts");
    let mut files = vec![std::fs::read(dir.join("segoeui.ttf")).ok()?];
    files.extend(
        ["seguisb.ttf", "segoeuib.ttf", "segoeuii.ttf"]
            .iter()
            .filter_map(|name| std::fs::read(dir.join(name)).ok()),
    );
    Some(SystemSans {
        family: "Segoe UI".to_owned(),
        files,
    })
}

#[cfg(all(unix, not(target_vendor = "apple")))]
fn system_sans() -> Option<SystemSans> {
    // fontconfig's answer for `sans-serif` at the weights chrome uses, as Rune asks it for
    // `monospace`.
    let query = |pattern: &str| -> Option<(String, std::path::PathBuf)> {
        let out = std::process::Command::new("fc-match")
            .args(["--format=%{family[0]}\n%{file}", pattern])
            .output()
            .ok()?;
        let out = String::from_utf8(out.stdout).ok()?;
        let (family, file) = out.split_once('\n')?;
        (!family.is_empty() && !file.is_empty()).then(|| (family.to_owned(), file.trim().into()))
    };
    let (family, regular) = query("sans-serif")?;
    let mut paths = vec![regular];
    for pattern in [
        "sans-serif:weight=180",
        "sans-serif:bold",
        "sans-serif:italic",
    ] {
        let same_family =
            query(pattern).filter(|(other, path)| *other == family && !paths.contains(path));
        paths.extend(same_family.map(|(_, path)| path));
    }
    let files: Vec<Vec<u8>> = paths
        .iter()
        .filter_map(|path| std::fs::read(path).ok())
        .collect();
    (!files.is_empty()).then_some(SystemSans { family, files })
}

#[cfg(not(any(unix, windows)))]
fn system_sans() -> Option<SystemSans> {
    None
}

static SYSTEM_SANS: LazyLock<Option<SystemSans>> = LazyLock::new(system_sans);

static FONT_FILES: LazyLock<Vec<&'static [u8]>> = LazyLock::new(|| {
    let sans: Vec<&'static [u8]> = match &*SYSTEM_SANS {
        Some(sans) => sans.files.iter().map(Vec::as_slice).collect(),
        None => vec![FALLBACK_SANS],
    };
    EMBEDDED.iter().copied().chain(sans).collect()
});

/// `AppSpec::fonts`: the embedded serif and monospace, and the system sans files where Rune
/// does not load them itself (or the embedded Inter where the platform has none).
pub fn fonts() -> &'static [&'static [u8]] {
    &FONT_FILES
}

/// `AppSpec::families`: (system sans, JetBrains Mono). Without an installed UI sans (a bare
/// headless machine) chrome uses the embedded Inter.
pub fn families() -> (&'static str, &'static str) {
    let sans = SYSTEM_SANS
        .as_ref()
        .map_or(FALLBACK_SANS_FAMILY, |sans| sans.family.as_str());
    (sans, MONO_FAMILY)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn srgb_bytes(c: Color) -> [u8; 3] {
        let hex = c.hex();
        let byte = |i: usize| u8::from_str_radix(&hex[i..i + 2], 16).unwrap();
        [byte(1), byte(3), byte(5)]
    }

    #[test]
    fn tokens_match_the_architecture_table() {
        let (l, d) = (paper(false), paper(true));
        let table = [
            (l.bg, d.bg, "#f5f4ed", "#1f1e1d"),
            (l.surface, d.surface, "#faf9f5", "#262624"),
            (l.raised, d.raised, "#ffffff", "#30302e"),
            (l.text, d.text, "#141413", "#faf9f5"),
            (l.secondary, d.secondary, "#3d3d3a", "#c2c0b6"),
            (l.muted, d.muted, "#6c6b66", "#9c9a92"),
            (l.hover, d.hover, "#f0eee6", "#31312e"),
            (l.pressed, d.pressed, "#e8e6dc", "#393937"),
            (l.accent, d.accent, "#a85236", "#dc8163"),
            (l.success, d.success, "#4b7547", "#8db383"),
            (l.warning, d.warning, "#8f5c0e", "#d8a24a"),
            (l.error, d.error, "#b23a2e", "#e17d71"),
        ];
        for (l, d, want_l, want_d) in table {
            assert_eq!(&l.hex()[..7], want_l);
            assert_eq!(&d.hex()[..7], want_d);
            assert_eq!((l.a, d.a), (1.0, 1.0));
        }
        // Borders are translucent ink on paper and pale ink under ink.
        for (border, alpha) in [(l.border, 0.15), (l.border_strong, 0.3)] {
            assert_eq!(&border.hex()[..7], "#1f1e1d");
            assert_eq!(border.a, alpha);
        }
        for (border, alpha) in [(d.border, 0.15), (d.border_strong, 0.3)] {
            assert_eq!(&border.hex()[..7], "#e8e6dc");
            assert_eq!(border.a, alpha);
        }
    }

    #[test]
    fn kit_reads_the_paper_tokens() {
        for dark in [false, true] {
            let p = paper(dark);
            let k = kit(dark, Motion::Full);
            assert_eq!(k.dark, dark);
            assert_eq!(k.c.page, p.bg);
            assert_eq!(k.c.bg_base, p.surface);
            assert_eq!(k.c.border_strong, p.border_strong);
            assert_eq!((k.radius.md, k.radius.lg, k.radius.xl), (8.0, 12.0, 16.0));
            assert_eq!(k.c.submit_highlight.a, 0.0);
            assert_eq!((k.c.depth_top.a, k.c.depth_bottom.a), (0.0, 0.0));
            assert_eq!(k.c.text_faint, p.muted);
            assert_eq!(k.ty.ui.size, 14.0);
            assert_eq!(k.ty.ui.weight, CHROME_WEIGHT);
            assert_eq!(k.c.layer_01, p.raised);
            assert_eq!(k.c.text_base, p.text);
            assert_eq!(k.c.text_muted, p.muted);
            assert_eq!(k.c.border_base, p.border);
            assert_eq!(k.c.text_accent, p.accent);
            assert_eq!(k.c.success.fg, p.success);
            assert_eq!(k.c.warning.fg, p.warning);
            assert_eq!(k.c.danger.fg, p.error);
        }
    }

    #[test]
    fn motion_levels_follow_the_animations_setting() {
        assert_eq!(Motion::parse("off"), Motion::Off);
        assert_eq!(Motion::parse("subtle"), Motion::Subtle);
        assert_eq!(Motion::parse("full"), Motion::Full);
        assert_eq!(Motion::parse("unknown"), Motion::Full);
        assert_eq!(Motion::Full.effective(true), Motion::Off);
        assert_eq!(Motion::Subtle.effective(false), Motion::Subtle);
        assert!(Motion::Off.reduced());
        assert!(!Motion::Subtle.reduced());
        assert_eq!(kit(false, Motion::Subtle).motion.control, Spring::NONE);
        assert_eq!(kit(false, Motion::Off).motion.overlay, Spring::NONE);
        assert_eq!(
            kit(false, Motion::Full).motion.control,
            Spring::new(0.15, 0.0)
        );
    }

    #[test]
    fn prose_is_serif_and_code_is_mono() {
        assert_eq!(prose(15.0, 400.0).family, SERIF);
        assert_eq!(prose(15.0, 400.0).line_height, 23.0);
        assert_eq!(code(12.0).family, Family::Mono);
        assert_eq!(code(12.0).line_height, 18.0);
        assert_eq!(families().1, MONO_FAMILY);
        assert!(fonts().len() >= EMBEDDED.len());
    }

    /// WCAG relative-luminance contrast of two opaque colours (Rune colours are linear).
    fn contrast(a: Color, b: Color) -> f32 {
        let (x, y) = (a.luminance(), b.luminance());
        (x.max(y) + 0.05) / (x.min(y) + 0.05)
    }

    /// Straight-alpha `top` over opaque `bottom`, blended in sRGB as the default window does.
    fn over_srgb(top: Color, bottom: Color) -> Color {
        let mix = |t: f32, b: f32| {
            let v =
                rune::color::srgb_encode(t) * top.a + rune::color::srgb_encode(b) * (1.0 - top.a);
            rune::color::srgb_decode(v)
        };
        Color {
            r: mix(top.r, bottom.r),
            g: mix(top.g, bottom.g),
            b: mix(top.b, bottom.b),
            a: 1.0,
        }
    }

    #[test]
    fn accent_fills_keep_their_labels_above_aa() {
        for dark in [false, true] {
            let c = &kit(dark, Motion::Full).c;
            assert_eq!(c.bg_accent, paper(dark).accent);
            assert!(contrast(c.text_base, c.bg_base) >= 4.5);
            assert!(contrast(c.text_contrast, c.bg_contrast) >= 4.5);
            assert!(contrast(c.submit_fg, c.bg_icon_button_contrast) >= 4.5);
        }
    }

    #[test]
    fn visual_series_are_distinct_text_tokens() {
        for dark in [false, true] {
            let p = paper(dark);
            for (i, ink) in p.series.iter().enumerate() {
                for surface in [p.bg, p.surface, p.raised, p.hover] {
                    assert!(contrast(*ink, surface) >= 4.5, "series_{i} dark={dark}");
                }
                assert!(!p.series[..i].contains(ink), "series_{i} repeats");
            }
        }
    }

    /// Every button label over its fill at rest, hovered, pressed and held open or selected,
    /// on each surface a button sits on, in both appearances. Disabled buttons are inactive
    /// controls, which WCAG 1.4.3 exempts; they dim to 55% so they read as off.
    #[test]
    fn button_labels_pass_aa_in_every_state() {
        let variants = [
            Variant::Primary,
            Variant::Secondary,
            Variant::Ghost,
            Variant::Quiet,
            Variant::Destructive,
            Variant::Send,
        ];
        for dark in [false, true] {
            let (p, k) = (paper(dark), kit(dark, Motion::Full));
            for variant in variants {
                let look = button_look(k, variant);
                for surface in [p.bg, p.surface, p.raised] {
                    let rest = over_srgb(look.fill, surface);
                    let held = over_srgb(k.c.pressed, surface);
                    for (state, ink, fill) in [
                        ("rest", look.ink, rest),
                        ("hover", look.hover_ink, over_srgb(look.hover, rest)),
                        ("pressed", look.hover_ink, over_srgb(look.pressed, rest)),
                        ("held", p.text, held),
                        ("held hover", p.text, over_srgb(k.c.hover, held)),
                    ] {
                        // Only the variants that sit on the surface show a held fill.
                        if state.starts_with("held")
                            && !matches!(
                                variant,
                                Variant::Secondary | Variant::Ghost | Variant::Quiet
                            )
                        {
                            continue;
                        }
                        let ratio = contrast(ink, fill);
                        assert!(
                            ratio >= 4.5,
                            "dark={dark}: {variant:?} {state} on {} is {ratio}",
                            surface.hex()
                        );
                    }
                }
            }
        }
    }

    #[test]
    fn segment_labels_pass_aa_and_focus_rings_reach_three_to_one() {
        for dark in [false, true] {
            let (p, k) = (paper(dark), kit(dark, Motion::Full));
            let seg = segment_look(k);
            for surface in [p.bg, p.surface, p.raised] {
                let track = over_srgb(seg.track, surface);
                let chosen = over_srgb(seg.selected, track);
                for (state, ink, fill) in [
                    ("rest", seg.ink, track),
                    ("hover", seg.selected_ink, over_srgb(k.c.hover, track)),
                    ("pressed", seg.selected_ink, over_srgb(k.c.pressed, track)),
                    ("selected", seg.selected_ink, chosen),
                ] {
                    let ratio = contrast(ink, fill);
                    assert!(
                        ratio >= 4.5,
                        "dark={dark}: segment {state} on {} is {ratio}",
                        surface.hex()
                    );
                }
            }
            // The focus ring sits 2.5 points outside the button, on the surface around it.
            for surface in [p.bg, p.surface, p.raised, p.hover] {
                let ratio = contrast(k.c.border_focus, surface);
                assert!(
                    ratio >= 3.0,
                    "dark={dark}: focus ring on {} is {ratio}",
                    surface.hex()
                );
            }
        }
    }

    #[test]
    fn dark_primary_is_warm_and_quieter_than_paper() {
        let (p, k) = (paper(true), kit(true, Motion::Full));
        let primary = button_look(k, Variant::Primary).fill;
        // Not the brightest object on screen: the old pale primary was the text colour.
        assert!(primary.luminance() < p.secondary.luminance() / 2.0);
        let [_, a, b, _] = primary.to_oklab();
        let [_, ta, tb, _] = p.accent.to_oklab();
        assert!(
            a * ta > 0.0 && b * tb > 0.0,
            "the primary leans toward the accent"
        );
        // The secondary is a visible fill under ink, not a bare hairline.
        assert!(button_look(k, Variant::Secondary).fill.a > 0.0);
    }

    #[test]
    fn text_tokens_pass_aa_on_every_surface() {
        for dark in [false, true] {
            let p = paper(dark);
            for (name, ink) in [
                ("text", p.text),
                ("secondary", p.secondary),
                ("muted", p.muted),
                ("accent", p.accent),
                ("success", p.success),
                ("warning", p.warning),
                ("error", p.error),
            ] {
                for fill in [p.bg, p.surface, p.raised, p.hover] {
                    let ratio = contrast(ink, fill);
                    assert!(
                        ratio >= 4.5,
                        "dark={dark}: {name} on {} is {ratio}",
                        fill.hex()
                    );
                }
            }
        }
    }

    #[test]
    fn hover_and_press_overlays_land_on_the_tokens() {
        for dark in [false, true] {
            let (p, c) = (paper(dark), &kit(dark, Motion::Full).c);
            for (overlay, token) in [(c.hover, p.hover), (c.pressed, p.pressed)] {
                let got = srgb_bytes(over_srgb(overlay, p.surface));
                for (g, w) in got.iter().zip(srgb_bytes(token)) {
                    assert!(
                        g.abs_diff(w) <= 1,
                        "dark={dark}: {got:?} for {}",
                        token.hex()
                    );
                }
            }
        }
    }

    #[test]
    fn floating_surfaces_rest_light_and_lift_on_hover() {
        let rest = composer_shadow(false, 0);
        assert_eq!(
            (rest[0].y, rest[0].blur, rest[0].color.a),
            (4.0, 20.0, 0.035)
        );
        assert_eq!(rest[1].spread, layout::HAIRLINE);
        assert_eq!(rest[1].color, paper(false).border);
        let lifted = composer_shadow(false, 2);
        assert_eq!(lifted[0].color.a, 0.075);
        assert_eq!(lifted[1].color, paper(false).border_strong);
        assert_eq!(kit(false, Motion::Full).elevation.floating, rest);
        assert!(composer_shadow(true, 0)[0].color.a > 0.035);
    }
}
