//! Sound policy derived from accepted protocol state, separate from local OS alerts.
//!
//! Mirrors `daemon_app.zig`'s observed-foreground/interaction gates and presentation
//! commit boundary. `SessionConfig.notifications` carries the actual global profile
//! flags; the latest complete set from any session wins. No configuration means no
//! audio, and `sound_level` is never a substitute for those independent flags.
//!
//! Call observers only after the corresponding store accepted a snapshot/event.
//! Flush after the complete incoming UI batch and foreground presentation drain.
//! Only derived cues and active identities survive observation, never protocol JSON.

use reirin_platform::{PlatformError, SoundCue, SoundPlayer};
use serde_json::Value;
use std::collections::{HashMap, HashSet};

#[derive(Clone, Copy)]
struct SoundFlags {
    turn_end: bool,
    attention_required: bool,
    max: bool,
}

impl SoundFlags {
    fn from_config(config: &Value) -> Option<Self> {
        let flags = config.get("notifications")?;
        Some(Self {
            turn_end: flags.get("turn_end")?.as_bool()?,
            attention_required: flags.get("attention_required")?.as_bool()?,
            max: flags.get("max")?.as_bool()?,
        })
    }

    fn allows(self, cue: SoundCue) -> bool {
        match cue {
            SoundCue::Success | SoundCue::Error => self.turn_end,
            SoundCue::Bloom => self.attention_required,
            // Retain the TUI's direct-cue policy without adding UI click features.
            SoundCue::Press | SoundCue::Release | SoundCue::Toggle | SoundCue::Click => {
                self.turn_end && self.max
            }
        }
    }
}

#[derive(Default)]
struct SessionSoundState {
    // Snapshots do not identify the currently observed foreground root. Like the
    // TUI, only an explicit foreground turn_started establishes this identity.
    foreground_turn_id: Option<String>,
    // A shrinking background list can precede turn_finished. Keep each identity
    // until its terminal event (or a fresh snapshot), not merely while listed.
    background_turn_ids: HashSet<String>,
    attention_ids: HashSet<String>,
}

impl SessionSoundState {
    fn is_foreground(&self, turn_id: &str) -> bool {
        self.foreground_turn_id.as_deref() == Some(turn_id)
            && !self.background_turn_ids.contains(turn_id)
    }

    fn remember_background(&mut self, background: &Value) {
        for turn in background.as_array().into_iter().flatten() {
            if let Some(id) = turn["turn_id"].as_str()
                && !self.background_turn_ids.contains(id)
            {
                self.background_turn_ids.insert(id.to_owned());
            }
        }
        if self
            .foreground_turn_id
            .as_deref()
            .is_some_and(|id| self.background_turn_ids.contains(id))
        {
            self.foreground_turn_id = None;
        }
    }

    fn remember_attention(&mut self, interaction_id: &str) -> bool {
        if self.attention_ids.contains(interaction_id) {
            return false;
        }
        self.attention_ids.insert(interaction_id.to_owned());
        true
    }
}

#[derive(Default)]
pub(crate) struct SoundController {
    latest_flags: Option<SoundFlags>,
    player: Option<SoundPlayer>,
    pending: Vec<SoundCue>,
    sessions: HashMap<String, SessionSoundState>,
}

impl SoundController {
    pub(crate) fn observe_snapshot(&mut self, session_id: &str, snapshot: &Value) {
        self.observe_config(&snapshot["config"]);
        let mut session = SessionSoundState::default();
        session.remember_background(&snapshot["background"]);
        for interaction in snapshot["interactions"].as_array().into_iter().flatten() {
            if let Some(id) = interaction["interaction_id"].as_str() {
                session.remember_attention(id);
            }
        }
        // A snapshot replaces this session's active identities, without replaying
        // its existing interactions or borrowing state from another session.
        self.sessions.insert(session_id.to_owned(), session);
    }

    /// Observe only Applied events; ignored/replayed/gapped frames must not reach here.
    pub(crate) fn observe_session_event(&mut self, session_id: &str, event: &Value) {
        match event["type"].as_str() {
            Some("config") => self.observe_config(&event["config"]),
            Some("background") => {
                self.session(session_id)
                    .remember_background(&event["background"]);
            }
            Some("turn_started") => {
                let Some(id) = event["turn_id"].as_str() else {
                    return;
                };
                let session = self.session(session_id);
                match event["root"].as_str() {
                    Some("foreground") => session.foreground_turn_id = Some(id.to_owned()),
                    Some("background") => {
                        if !session.background_turn_ids.contains(id) {
                            session.background_turn_ids.insert(id.to_owned());
                        }
                        if session.foreground_turn_id.as_deref() == Some(id) {
                            session.foreground_turn_id = None;
                        }
                    }
                    _ => {}
                }
            }
            Some("turn_finished") => {
                let Some(id) = event["turn_id"].as_str() else {
                    return;
                };
                let session = self.session(session_id);
                let foreground = session.is_foreground(id);
                // Classify before removing background identity, including when
                // the post-event snapshot has already removed this turn.
                session.background_turn_ids.remove(id);
                if session.foreground_turn_id.as_deref() == Some(id) {
                    session.foreground_turn_id = None;
                }
                if foreground {
                    match event["outcome"].as_str() {
                        Some("completed") => self.queue(SoundCue::Success),
                        Some("failed") => self.queue(SoundCue::Error),
                        _ => {}
                    }
                }
            }
            Some("interaction_opened") => {
                let interaction = &event["interaction"];
                let Some(id) = interaction["interaction_id"].as_str() else {
                    return;
                };
                let session = self.session(session_id);
                let root = interaction["origin"]["kind"] == "root";
                let foreground = match interaction.get("turn_id") {
                    None => true,
                    Some(Value::String(turn_id)) => session.is_foreground(turn_id),
                    _ => false,
                };
                if session.remember_attention(id) && root && foreground {
                    self.queue(SoundCue::Bloom);
                }
            }
            Some("interaction_resolved") => {
                if let Some(id) = event["interaction_id"].as_str()
                    && let Some(session) = self.sessions.get_mut(session_id)
                {
                    session.attention_ids.remove(id);
                }
            }
            Some("status") if event["status"]["phase"] == "idle" => {
                if let Some(session) = self.sessions.get_mut(session_id) {
                    session.foreground_turn_id = None;
                }
            }
            Some("session_closed") => {
                self.sessions.remove(session_id);
            }
            _ => {}
        }
    }

    /// Attached sessions use their richer interaction origin/turn metadata instead.
    pub(crate) fn observe_daemon_event(&mut self, event: &Value, session_attached: bool) {
        let Some(session_id) = event["session_id"].as_str() else {
            return;
        };
        match event["type"].as_str() {
            Some("attention") if !session_attached => {
                if let Some(id) = event["interaction_id"].as_str()
                    && self.session(session_id).remember_attention(id)
                {
                    self.queue(SoundCue::Bloom);
                }
            }
            Some("attention_cleared") => {
                if let Some(id) = event["interaction_id"].as_str()
                    && let Some(session) = self.sessions.get_mut(session_id)
                {
                    session.attention_ids.remove(id);
                }
            }
            Some("session_removed") => {
                self.sessions.remove(session_id);
            }
            _ => {}
        }
    }

    /// Submit after presentation drains. Suppression consumes cues without OS access.
    /// Native initialization/submission failures consume this batch and are returned
    /// to the caller for local error display; no fallback or automatic replay occurs.
    pub(crate) fn flush(&mut self, suppressed: bool) -> Result<(), PlatformError> {
        if suppressed {
            self.pending.clear();
            return Ok(());
        }
        let flags = self.latest_flags;
        self.pending
            .retain(|cue| flags.is_some_and(|flags| flags.allows(*cue)));
        if self.pending.is_empty() {
            return Ok(());
        }
        // Dropping Drain consumes all remaining cues even if native setup or one
        // submission fails. Do not replay old notifications on a later UI batch.
        let pending = self.pending.drain(..);
        if self.player.is_none() {
            self.player = Some(SoundPlayer::new()?);
        }
        let player = self.player.as_mut().expect("sound player initialized");
        for cue in pending {
            player.play(cue)?;
        }
        Ok(())
    }

    fn observe_config(&mut self, config: &Value) {
        if let Some(flags) = SoundFlags::from_config(config) {
            self.latest_flags = Some(flags);
        }
    }

    fn queue(&mut self, cue: SoundCue) {
        if self.latest_flags.is_some_and(|flags| flags.allows(cue)) {
            self.pending.push(cue);
        }
    }

    fn session(&mut self, session_id: &str) -> &mut SessionSoundState {
        // Avoid allocating an owned map key on every event of an existing session.
        if !self.sessions.contains_key(session_id) {
            self.sessions
                .insert(session_id.to_owned(), SessionSoundState::default());
        }
        self.sessions
            .get_mut(session_id)
            .expect("sound session inserted")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn snapshot(turn_end: bool, attention_required: bool, max: bool) -> Value {
        json!({
            "session": {
                "session_id": "s", "title": "Sound policy", "workspace_root": "/workspace",
                "created_at_ms": 1, "updated_at_ms": 1, "running": false,
                "background_turns": 0, "attention": 0, "model": "model", "attached_clients": 1,
                "history_len": 0
            },
            "seq": 0, "blocks": [],
            "draft": {"revision": 0, "text": "", "attachments": [], "skills": []},
            "interactions": [], "status": {"phase": "idle", "label": "Idle"},
            "progress": {"nodes": []}, "activity": [], "children": [], "background": [],
            "usage": {},
            "config": {
                "model": "model", "provider": "provider", "fast_mode": false,
                "permission_mode": "default", "full_access_acknowledged": false,
                "notifications": {"turn_end": turn_end, "attention_required": attention_required, "max": max},
                "workspaces": ["/workspace"]
            }
        })
    }

    fn observe(controller: &mut SoundController, sid: &str, kind: &str, mut fields: Value) {
        fields["session_id"] = json!(sid);
        fields["seq"] = json!(1);
        fields["type"] = json!(kind);
        controller.observe_session_event(sid, &fields);
    }

    fn start(controller: &mut SoundController, sid: &str, turn_id: &str, root: &str) {
        observe(
            controller,
            sid,
            "turn_started",
            json!({"turn_id": turn_id, "root": root}),
        );
    }

    fn finish(controller: &mut SoundController, sid: &str, turn_id: &str, outcome: &str) {
        observe(
            controller,
            sid,
            "turn_finished",
            json!({"turn_id": turn_id, "outcome": outcome}),
        );
    }

    fn interaction(id: &str, origin: &str, turn_id: Option<&str>) -> Value {
        let mut interaction = json!({
            "interaction_id": id, "kind": "confirm", "title": "Confirmation",
            "origin": {"kind": origin}, "created_at_ms": 1,
            "prompt": "Continue?", "confirm_label": "Continue", "danger": false
        });
        if let Some(turn_id) = turn_id {
            interaction["turn_id"] = json!(turn_id);
        }
        interaction
    }

    fn open(
        controller: &mut SoundController,
        sid: &str,
        id: &str,
        origin: &str,
        turn_id: Option<&str>,
    ) {
        observe(
            controller,
            sid,
            "interaction_opened",
            json!({"interaction": interaction(id, origin, turn_id)}),
        );
    }

    fn daemon_attention(controller: &mut SoundController, sid: &str, id: &str, attached: bool) {
        controller.observe_daemon_event(
            &json!({
                "seq": 1, "type": "attention", "session_id": sid,
                "interaction_id": id, "kind": "confirm", "title": "Confirmation"
            }),
            attached,
        );
    }

    #[test]
    fn actual_flags_are_independent_for_every_truth_table_row() {
        for turn_end in [false, true] {
            for attention_required in [false, true] {
                for max in [false, true] {
                    let mut controller = SoundController::default();
                    controller.observe_snapshot("s", &snapshot(turn_end, attention_required, max));
                    start(&mut controller, "s", "success", "foreground");
                    finish(&mut controller, "s", "success", "completed");
                    start(&mut controller, "s", "failure", "foreground");
                    finish(&mut controller, "s", "failure", "failed");
                    open(&mut controller, "s", "local", "root", None);
                    daemon_attention(&mut controller, "unattached", "remote", false);

                    let mut expected = Vec::new();
                    if turn_end {
                        expected.extend([SoundCue::Success, SoundCue::Error]);
                    }
                    if attention_required {
                        expected.extend([SoundCue::Bloom, SoundCue::Bloom]);
                    }
                    assert_eq!(controller.pending, expected);
                    assert!(controller.player.is_none());
                    for cue in [
                        SoundCue::Press,
                        SoundCue::Release,
                        SoundCue::Toggle,
                        SoundCue::Click,
                    ] {
                        assert_eq!(
                            controller.latest_flags.unwrap().allows(cue),
                            turn_end && max
                        );
                    }
                }
            }
        }
    }

    #[test]
    fn unknown_or_incomplete_actual_config_is_silent_even_with_a_sound_level() {
        for notifications in [
            Value::Null,
            json!({"turn_end": true, "attention_required": true}),
            json!({"turn_end": true, "attention_required": true, "max": "true"}),
        ] {
            let mut controller = SoundController::default();
            let mut initial = snapshot(true, true, true);
            initial["config"]["notifications"] = notifications;
            initial["config"]["sound_level"] = json!("max");
            controller.observe_snapshot("s", &initial);
            start(&mut controller, "s", "turn", "foreground");
            finish(&mut controller, "s", "turn", "completed");
            open(&mut controller, "s", "local", "root", None);
            daemon_attention(&mut controller, "unattached", "remote", false);
            assert!(controller.latest_flags.is_none());
            assert!(controller.pending.is_empty());
            assert_eq!(controller.flush(false), Ok(()));
            assert!(controller.player.is_none());
        }
    }

    #[test]
    fn most_recent_actual_config_from_an_inactive_session_is_global() {
        let mut controller = SoundController::default();
        controller.observe_snapshot("active", &snapshot(false, false, false));
        controller.observe_snapshot("inactive", &snapshot(false, true, true));
        start(&mut controller, "active", "silent", "foreground");
        finish(&mut controller, "active", "silent", "completed");
        open(&mut controller, "active", "local", "root", None);
        daemon_attention(&mut controller, "unattached", "remote", false);
        assert_eq!(controller.pending, [SoundCue::Bloom, SoundCue::Bloom]);
        controller.flush(true).unwrap();

        observe(
            &mut controller,
            "inactive",
            "config",
            json!({"config": snapshot(true, false, false)["config"]}),
        );
        start(&mut controller, "active", "audible", "foreground");
        finish(&mut controller, "active", "audible", "failed");
        open(&mut controller, "active", "silent-local", "root", None);
        daemon_attention(&mut controller, "unattached", "silent-remote", false);
        assert_eq!(controller.pending, [SoundCue::Error]);

        observe(
            &mut controller,
            "inactive",
            "config",
            json!({"config": {
                "notifications": {"turn_end": false, "attention_required": true, "max": null},
                "sound_level": "off"
            }}),
        );
        start(&mut controller, "active", "still-audible", "foreground");
        finish(&mut controller, "active", "still-audible", "completed");
        assert_eq!(controller.pending, [SoundCue::Error, SoundCue::Success]);
    }

    #[test]
    fn known_background_identity_survives_list_removal_until_its_finish() {
        for source in ["snapshot", "background", "turn_started"] {
            for outcome in ["completed", "failed"] {
                let mut controller = SoundController::default();
                let mut initial = snapshot(true, true, false);
                let background = json!([{
                    "turn_id": "background", "title": "Background", "state": "running", "started_at_ms": 1
                }]);
                if source == "snapshot" {
                    initial["background"] = background.clone();
                }
                controller.observe_snapshot("s", &initial);
                if source == "background" {
                    start(&mut controller, "s", "background", "foreground");
                    observe(
                        &mut controller,
                        "s",
                        "background",
                        json!({"background": background}),
                    );
                } else if source == "turn_started" {
                    start(&mut controller, "s", "background", "background");
                }
                observe(
                    &mut controller,
                    "s",
                    "background",
                    json!({"background": []}),
                );
                // Even conflicting later start metadata cannot erase a known background ID.
                start(&mut controller, "s", "background", "foreground");
                open(
                    &mut controller,
                    "s",
                    "background-attention",
                    "root",
                    Some("background"),
                );
                finish(&mut controller, "s", "background", outcome);
                assert!(controller.pending.is_empty(), "{source}: {outcome}");
                assert!(
                    !controller.sessions["s"]
                        .background_turn_ids
                        .contains("background")
                );

                start(&mut controller, "s", "current", "foreground");
                finish(&mut controller, "s", "background", outcome);
                finish(&mut controller, "s", "current", "completed");
                assert_eq!(controller.pending, [SoundCue::Success]);
            }
        }
    }

    #[test]
    fn snapshots_replace_only_their_sessions_active_identities_without_cues() {
        let mut controller = SoundController::default();
        let mut initial = snapshot(true, true, false);
        initial["background"] = json!([{
            "turn_id": "old", "title": "Background", "state": "running", "started_at_ms": 1
        }]);
        initial["interactions"] = json!([interaction("existing", "root", None)]);
        controller.observe_snapshot("s", &initial);
        controller.observe_snapshot("other", &initial);
        open(&mut controller, "s", "existing", "root", None);
        assert!(controller.pending.is_empty());

        start(&mut controller, "s", "before-reset", "foreground");
        controller.observe_snapshot("s", &snapshot(true, true, false));
        finish(&mut controller, "s", "before-reset", "completed");
        assert!(controller.pending.is_empty());
        start(&mut controller, "s", "old", "foreground");
        finish(&mut controller, "s", "old", "completed");
        start(&mut controller, "other", "old", "foreground");
        finish(&mut controller, "other", "old", "completed");
        open(&mut controller, "s", "existing", "root", None);
        open(&mut controller, "other", "existing", "root", None);
        assert_eq!(controller.pending, [SoundCue::Success, SoundCue::Bloom]);
    }

    #[test]
    fn attached_daemon_attention_never_steals_the_session_streams_cue() {
        for daemon_first in [false, true] {
            let mut controller = SoundController::default();
            controller.observe_snapshot("s", &snapshot(true, true, false));
            if daemon_first {
                daemon_attention(&mut controller, "s", "interaction", true);
            }
            open(&mut controller, "s", "interaction", "root", None);
            daemon_attention(&mut controller, "s", "interaction", true);
            open(&mut controller, "s", "interaction", "root", None);
            assert_eq!(controller.pending, [SoundCue::Bloom]);
        }
    }

    #[test]
    fn interaction_identity_deduplicates_across_attachment_changes_and_both_streams() {
        for daemon_first in [false, true] {
            let mut controller = SoundController::default();
            controller.observe_snapshot("s", &snapshot(true, true, false));
            if daemon_first {
                daemon_attention(&mut controller, "s", "interaction", false);
            }
            open(&mut controller, "s", "interaction", "root", None);
            daemon_attention(&mut controller, "s", "interaction", false);
            assert_eq!(controller.pending, [SoundCue::Bloom]);
        }
    }

    #[test]
    fn resolved_and_cleared_attention_identities_are_cleaned_up() {
        let mut controller = SoundController::default();
        controller.observe_snapshot("s", &snapshot(true, true, false));
        open(&mut controller, "s", "interaction", "root", None);
        observe(
            &mut controller,
            "s",
            "interaction_resolved",
            json!({
                "interaction_id": "interaction", "resolution": "answered"
            }),
        );
        assert!(
            !controller.sessions["s"]
                .attention_ids
                .contains("interaction")
        );
        daemon_attention(&mut controller, "s", "interaction", false);
        controller.observe_daemon_event(&json!({
            "seq": 2, "type": "attention_cleared", "session_id": "s", "interaction_id": "interaction"
        }), true);
        assert!(
            !controller.sessions["s"]
                .attention_ids
                .contains("interaction")
        );
        assert_eq!(controller.pending, [SoundCue::Bloom, SoundCue::Bloom]);

        controller.observe_daemon_event(
            &json!({
                "seq": 3, "type": "session_removed", "session_id": "s"
            }),
            false,
        );
        assert!(!controller.sessions.contains_key("s"));
    }

    #[test]
    fn only_root_attention_with_no_turn_or_the_observed_foreground_is_audible() {
        let mut controller = SoundController::default();
        controller.observe_snapshot("s", &snapshot(true, true, false));
        start(&mut controller, "s", "foreground", "foreground");
        start(&mut controller, "s", "background", "background");
        open(&mut controller, "s", "child", "child", None);
        open(
            &mut controller,
            "s",
            "background-origin",
            "background",
            None,
        );
        open(
            &mut controller,
            "s",
            "background-turn",
            "root",
            Some("background"),
        );
        open(
            &mut controller,
            "s",
            "unknown-turn",
            "root",
            Some("unknown"),
        );
        open(
            &mut controller,
            "s",
            "foreground-turn",
            "root",
            Some("foreground"),
        );
        open(&mut controller, "s", "root", "root", None);
        assert_eq!(controller.pending, [SoundCue::Bloom, SoundCue::Bloom]);
        daemon_attention(&mut controller, "s", "child", true);
        assert_eq!(controller.pending, [SoundCue::Bloom, SoundCue::Bloom]);
    }

    #[test]
    fn cancelled_interrupted_paused_unknown_and_unobserved_finishes_are_silent() {
        let mut controller = SoundController::default();
        controller.observe_snapshot("s", &snapshot(true, true, true));
        for outcome in ["cancelled", "interrupted", "paused", "future"] {
            start(&mut controller, "s", outcome, "foreground");
            finish(&mut controller, "s", outcome, outcome);
        }
        finish(&mut controller, "s", "unobserved", "completed");
        start(&mut controller, "s", "unknown-root", "future");
        finish(&mut controller, "s", "unknown-root", "failed");
        start(&mut controller, "s", "old", "foreground");
        start(&mut controller, "s", "current", "foreground");
        finish(&mut controller, "s", "old", "completed");
        assert!(controller.pending.is_empty());
        finish(&mut controller, "s", "current", "failed");
        assert_eq!(controller.pending, [SoundCue::Error]);
    }

    #[test]
    fn idle_and_closed_sessions_forget_observed_foreground_identity() {
        for kind in ["status", "session_closed"] {
            let mut controller = SoundController::default();
            controller.observe_snapshot("s", &snapshot(true, true, false));
            start(&mut controller, "s", "turn", "foreground");
            let fields = if kind == "status" {
                json!({"status": {"phase": "idle", "label": "Idle"}})
            } else {
                json!({"reason": "Closed"})
            };
            observe(&mut controller, "s", kind, fields);
            finish(&mut controller, "s", "turn", "completed");
            assert!(controller.pending.is_empty());
        }
    }

    #[test]
    fn live_policy_can_disable_queued_turn_cues_before_presentation_flush() {
        let mut controller = SoundController::default();
        controller.observe_snapshot("s", &snapshot(true, true, false));
        start(&mut controller, "s", "turn", "foreground");
        finish(&mut controller, "s", "turn", "completed");
        assert_eq!(controller.pending, [SoundCue::Success]);
        observe(
            &mut controller,
            "inactive",
            "config",
            json!({"config": snapshot(false, false, true)["config"]}),
        );
        assert_eq!(controller.flush(false), Ok(()));
        assert!(controller.pending.is_empty());
        assert!(controller.player.is_none());
    }

    #[test]
    fn suppression_drains_derived_cues_without_initializing_native_audio() {
        let mut controller = SoundController::default();
        controller.observe_snapshot("s", &snapshot(true, true, true));
        start(&mut controller, "s", "turn", "foreground");
        finish(&mut controller, "s", "turn", "completed");
        open(&mut controller, "s", "attention", "root", None);
        assert_eq!(controller.pending, [SoundCue::Success, SoundCue::Bloom]);
        assert!(controller.player.is_none());
        assert_eq!(controller.flush(true), Ok(()));
        assert!(controller.pending.is_empty());
        assert!(controller.player.is_none());
        assert_eq!(controller.flush(false), Ok(()));
        assert!(controller.player.is_none());
    }
}
