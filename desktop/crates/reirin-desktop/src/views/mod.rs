pub(crate) mod account;
mod composer;
pub(crate) mod crew;
pub(crate) mod explorer;
pub(crate) mod extensions;
pub(crate) mod inspector;
pub(crate) mod motion;
pub(crate) mod onboarding;
pub(crate) mod palette;
pub(crate) mod paper;
pub(crate) mod pickers;
mod remote;
pub(crate) mod settings;
mod shell;
pub(crate) mod sidebar;
pub(crate) mod transcript;
pub(crate) mod update;
pub(crate) mod visual;
pub(crate) mod whiteboard;

pub(crate) use pickers::{
    FORM_ERROR, PERMISSIONS_IN_PLACE, fill_provider_form, reset_provider_form, toggle_popover,
};
pub(crate) use settings::{close_provider_form, open_provider_form, settings_demo};
pub use shell::view;
pub(crate) use shell::{ShellLayout, reveal_inspector};

/// Whether the host reports the foreground root as cancelling, until it reaches a terminal state.
pub(crate) fn cancelling(s: &crate::app::State) -> bool {
    s.snapshot()["status"]["phase"] == "cancelling"
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    #[test]
    fn cancelling_follows_the_host_phase_only() {
        let mut state = crate::app::State::default();
        state.active = Some("s".into());
        for (status, expected) in [
            (json!({"phase":"answering"}), false),
            (json!({"phase":"running_tool","label":"Cancelling"}), false),
            (json!({"phase":"cancelling"}), true),
        ] {
            state.sessions.entry("s".into()).or_default().snapshot =
                Some(json!({"session":{"running":true},"status":status}));
            assert_eq!(super::cancelling(&state), expected, "{status}");
        }
    }
}
