//! Named transitions for the desktop, one per kind of change, all derived from the effective
//! animations level (`theme::Motion` after the OS reduced-motion preference).
//!
//! | Category  | Full                                   | Subtle            | Off     |
//! |-----------|----------------------------------------|-------------------|---------|
//! | control   | 150 ms colour                          | instant           | instant |
//! | pane      | 250 ms width, contents fade            | contents fade     | instant |
//! | drawer    | 250 ms slide from its edge             | 140 ms fade       | instant |
//! | popover   | 180 / 140 ms in-place ink settle       | fade              | instant |
//! | dialog    | 200 / 140 ms in-place ink settle       | fade              | instant |
//! | page      | 160 / 130 ms blur replacement          | fade              | instant |
//! | disclosure and banner | 160 / 120 ms feathered reveal | fade         | instant |
//! | reflow    | 240 ms layout (diff mode, re-wraps)    | instant           | instant |
//! | scroll    | glide to the end                       | jump              | jump    |
//!
//! Springs never bounce and these scene transitions never loop. Full can reveal new Markdown
//! words as they arrive without changing selection or layout, and keeps the feathered edge of
//! a growing transcript row. Off leaves heights to Rune's reduced motion, which lands them at
//! once. Views take the effective level from the kit they were handed (`of`).

use rune::{Edge, El, GrowthSpec, Spring, SpringPair, Transition, Tx};
use rune_kit::shell::PaneMotion;
use rune_kit::{Kit, Menu};

use crate::theme::{self, Motion};

/// The level `k` was built for. Kits are interned per level by `theme::kit`, so the kit a
/// view receives names the level it was built for.
pub fn of(k: &Kit) -> Motion {
    [Motion::Full, Motion::Subtle]
        .into_iter()
        .find(|&m| std::ptr::eq(k, theme::kit(k.dark, m)))
        .unwrap_or(Motion::Off)
}

const fn ease(seconds: f32) -> Spring {
    Spring::new(seconds, 0.0)
}

/// Enter on `enter` seconds and leave on `exit`, with the supplied effect and a fade in Full,
/// only the fade in Subtle, and neither in Off.
fn presence(m: Motion, full: Transition, enter: f32, exit: f32) -> Transition {
    let springs = SpringPair::new(ease(enter), ease(exit));
    match m {
        Motion::Full => full.combined(Transition::opacity()).springs(springs),
        Motion::Subtle => Transition::opacity().springs(springs),
        Motion::Off => Transition::none(),
    }
}

/// Hover, press and selection colour on app-authored controls.
pub fn control(m: Motion) -> Spring {
    if m == Motion::Full {
        theme::CONTROL_MOTION
    } else {
        Spring::NONE
    }
}

/// How docked side panes open and close, and whether `SplitView` should treat the change as
/// reduced (contents fade in place instead of travelling).
pub fn pane(m: Motion) -> (PaneMotion, bool) {
    match m {
        Motion::Full => (PaneMotion::new().spring(ease(0.25)).fade_tail(0.15), false),
        Motion::Subtle => (PaneMotion::new().reduced_motion_fade(0.14), true),
        Motion::Off => (PaneMotion::new(), true),
    }
}

/// An overlay drawer (a sidebar or inspector over narrow content) entering from `edge`.
pub fn drawer(m: Motion, edge: Edge) -> Transition {
    match m {
        Motion::Full => Transition::move_edge(edge).springs(SpringPair::new(ease(0.25), ease(0.2))),
        _ => presence(m, Transition::identity(), 0.14, 0.12),
    }
}

/// Popovers and menus anchored to a control, and the action palette's panel.
pub fn popover(m: Motion) -> Transition {
    presence(m, Transition::blur(1.5), 0.18, 0.14)
}

/// Builds `menu` into `layer` with its surface entering and leaving as a [`popover`] (Rune Kit
/// lands menus at once). An open menu pushes its surface last; the desktop's menus have no
/// submenus that would follow it.
pub fn menu(k: &Kit, menu: Menu, layer: &mut Vec<El>) -> El {
    let start = layer.len();
    let trigger = menu.build(k, layer);
    if layer.len() > start
        && let Some(surface) = layer.pop()
    {
        layer.push(surface.transition(popover(of(k))));
    }
    trigger
}

/// Modal dialog panels.
pub fn dialog(m: Motion) -> Transition {
    presence(m, Transition::blur(1.5), 0.2, 0.14)
}

/// A dialog's or drawer's scrim, timed with what it sits under.
pub fn scrim(m: Motion) -> Transition {
    presence(m, Transition::identity(), 0.2, 0.14)
}

/// A new reading sheet settles into place when switching main pages.
pub fn page(m: Motion) -> Transition {
    presence(m, Transition::blur_replace(), 0.16, 0.13)
}

/// Connection and error banners above the page.
pub fn banner(m: Motion) -> Transition {
    disclosure(m)
}

/// Tool, thinking and diff sections resolve behind a soft veil rather than travelling.
pub fn disclosure(m: Motion) -> Transition {
    presence(m, Transition::reveal(Edge::Top), 0.16, 0.12)
}

/// Word fade duration in seconds for Rune Kit Markdown streaming text.
pub fn word_reveal(m: Motion) -> f32 {
    if m == Motion::Full { 0.18 } else { 0.0 }
}

/// A handler's layout-wide change (switching every diff between unified and split).
pub fn reflow(m: Motion, tx: &mut Tx) {
    if m == Motion::Full {
        tx.motion(ease(0.24));
    } else {
        tx.instant();
    }
}

/// An explicit request to show the end of the scroll viewport keyed `key`.
pub fn scroll_to_bottom(m: Motion, tx: &mut Tx, key: &str) {
    if m == Motion::Full {
        tx.scroll_to_bottom(key);
    } else {
        tx.scroll_to_bottom_instant(key);
    }
}

/// A transcript growth stack. Full keeps Rune's feathered growing edge; otherwise the edge is
/// unmasked.
pub fn growth(m: Motion) -> GrowthSpec {
    match m {
        Motion::Full => GrowthSpec::default(),
        _ => GrowthSpec {
            spring: rune::GROWTH,
            edge: rune::edge::NO_MASK,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn levels_come_from_the_interned_kit() {
        for dark in [false, true] {
            for m in [Motion::Full, Motion::Subtle, Motion::Off] {
                assert_eq!(of(theme::kit(dark, m)), m);
            }
        }
    }

    #[test]
    fn full_transitions_stay_in_place_and_settle_without_bounce() {
        let full = Motion::Full;
        for (t, enter, exit) in [
            (dialog(full), 0.20, 0.14),
            (popover(full), 0.18, 0.14),
            (page(full), 0.16, 0.13),
        ] {
            assert_eq!(t.springs, SpringPair::new(ease(enter), ease(exit)));
            for effect in [t.insertion.kit_rules(false), t.removal.kit_rules(true)] {
                assert!(!effect.travels());
                assert_eq!(effect.blur, 1.5);
                assert_eq!(effect.opacity, 0.0);
            }
        }
        assert_eq!(page(full).insertion, Transition::blur_replace().insertion);
        let fold = disclosure(full);
        assert_eq!(fold, banner(full));
        assert_eq!(fold.springs, SpringPair::new(ease(0.16), ease(0.12)));
        for effect in [fold.insertion, fold.removal] {
            let reveal = effect.reveal.unwrap();
            assert_eq!(reveal.edge, Edge::Top);
            assert!(reveal.feather > 0.0);
            assert_eq!(effect.opacity, 0.0);
        }
        assert_eq!(control(full), Spring::new(0.15, 0.0));
        assert_eq!(growth(full).spring.bounce, 0.0);
        assert_eq!(word_reveal(full), 0.18);
    }

    #[test]
    fn subtle_only_fades_and_off_is_instant() {
        for transition in [popover, dialog, scrim, page, banner, disclosure] {
            let subtle = transition(Motion::Subtle);
            let fade = Transition::opacity();
            assert_eq!(subtle.insertion, fade.insertion);
            assert_eq!(subtle.removal, fade.removal);
            assert!(subtle.springs.enter.duration > 0.0);
            assert_eq!(transition(Motion::Off), Transition::none());
        }
        for level in [Motion::Subtle, Motion::Off] {
            assert_eq!(control(level), Spring::NONE);
            assert!(pane(level).1);
            assert_eq!(growth(level).edge, rune::edge::NO_MASK);
            assert_eq!(word_reveal(level), 0.0);
        }
        assert!(!pane(Motion::Full).1);
    }
}
