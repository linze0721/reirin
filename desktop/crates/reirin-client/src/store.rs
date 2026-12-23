use std::collections::{BTreeMap, BTreeSet, HashMap, VecDeque};

use serde::Deserialize;
use serde_json::{Map, Value, json};

use crate::Error;

const MAX_NOTICES: usize = 256;
const MAX_TURNS: usize = 256;

/// Typed header validation for `SessionStore::apply_snapshot`: validates every
/// snapshot metadata field without deserializing (and cloning) all block bodies.
#[derive(Deserialize)]
struct SnapshotHeader {
    #[allow(dead_code)]
    session: reirin_protocol::SessionSummary,
    #[allow(dead_code)]
    seq: u64,
    #[allow(dead_code)]
    blocks: Vec<serde::de::IgnoredAny>,
    #[allow(dead_code)]
    draft: reirin_protocol::Draft,
    #[allow(dead_code)]
    interactions: Vec<reirin_protocol::Interaction>,
    #[allow(dead_code)]
    status: reirin_protocol::Status,
    #[allow(dead_code)]
    progress: reirin_protocol::Progress,
    #[allow(dead_code)]
    activity: Vec<reirin_protocol::Activity>,
    #[allow(dead_code)]
    children: Vec<reirin_protocol::Child>,
    #[allow(dead_code)]
    background: Vec<reirin_protocol::BackgroundTurn>,
    #[allow(dead_code)]
    usage: reirin_protocol::Usage,
    #[allow(dead_code)]
    config: reirin_protocol::SessionConfig,
    #[allow(dead_code)]
    #[serde(default)]
    crew: Option<reirin_protocol::CrewSnapshot>,
}

fn append_command_tail(text: &mut String, delta: &str) -> usize {
    let cap = reirin_protocol::COMMAND_OUTPUT_TAIL_BYTES;
    if delta.len() >= cap {
        let mut start = delta.len() - cap;
        while !delta.is_char_boundary(start) {
            start += 1;
        }
        let removed = text.len() + start;
        text.clear();
        text.push_str(&delta[start..]);
        return removed;
    }
    let mut removed = (text.len() + delta.len()).saturating_sub(cap);
    while !text.is_char_boundary(removed) {
        removed += 1;
    }
    if removed > 0 {
        text.drain(..removed);
    }
    text.push_str(delta);
    removed
}

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum ApplyOutcome {
    Applied,
    Ignored,
    Reattach,
}

#[derive(Default, Debug, Clone)]
pub struct SessionStore {
    pub snapshot: Option<Value>,
    pub suggestion: Option<String>,
    pub notices: Vec<Value>,
    // Client-local identity from observed foreground starts, reset by fresh snapshots/idle.
    // Historical turn root metadata does not identify the current foreground turn.
    observed_foreground: Option<String>,
    block_index: HashMap<String, usize>,
    turn_order: VecDeque<String>,
}

impl SessionStore {
    pub fn apply_snapshot(&mut self, mut snapshot: Value) -> Result<(), Error> {
        SnapshotHeader::deserialize(&snapshot).map_err(Error::Json)?;
        let blocks = snapshot["blocks"].as_array().unwrap();
        validate_block_envelopes(blocks)?;
        unique_ids(blocks, "block_id")?;
        unique_ids(
            snapshot["interactions"].as_array().unwrap(),
            "interaction_id",
        )?;
        validate_projection(&snapshot)?;
        if let Some(running) = status_running(&snapshot["status"]) {
            snapshot["session"]["running"] = Value::Bool(running);
        }
        self.observed_foreground = None;
        self.turn_order.clear();
        rebuild_block_index(
            snapshot["blocks"].as_array().unwrap(),
            &mut self.block_index,
        );
        self.snapshot = Some(snapshot);
        self.suggestion = None;
        self.notices.clear();
        Ok(())
    }

    pub fn typed_snapshot(&self) -> Result<reirin_protocol::SessionSnapshot, Error> {
        let snapshot = self
            .snapshot
            .as_ref()
            .ok_or_else(|| Error::Protocol("session has no attached snapshot".into()))?;
        reirin_protocol::SessionSnapshot::deserialize(snapshot).map_err(Error::Json)
    }

    pub fn apply_crew(&mut self, crew: Value) -> Result<(), Error> {
        if !crew.is_object() {
            return Err(Error::Protocol("crew payload must be an object".into()));
        }
        let snapshot = self
            .snapshot
            .as_mut()
            .and_then(Value::as_object_mut)
            .ok_or_else(|| Error::Protocol("session has no attached object snapshot".into()))?;
        if let Some(slot) = snapshot.get_mut("crew") {
            *slot = crew;
        } else {
            snapshot.insert("crew".into(), crew);
        }
        Ok(())
    }

    pub fn apply_event(&mut self, event: Value) -> Result<ApplyOutcome, Error> {
        let seq = event
            .get("seq")
            .and_then(Value::as_u64)
            .ok_or_else(|| Error::Protocol("session event requires an unsigned seq".into()))?;
        let session_id = event
            .get("session_id")
            .and_then(Value::as_str)
            .ok_or_else(|| Error::Protocol("session event requires a session_id".into()))?;
        let Some(current) = self.snapshot.as_ref() else {
            return Ok(ApplyOutcome::Reattach);
        };
        let current_seq = current
            .get("seq")
            .and_then(Value::as_u64)
            .ok_or_else(|| Error::Protocol("session snapshot has no unsigned seq".into()))?;
        if current
            .get("session")
            .and_then(|session| session.get("session_id"))
            .and_then(Value::as_str)
            != Some(session_id)
        {
            return Err(Error::Protocol(
                "event belongs to a different session".into(),
            ));
        }
        if seq <= current_seq {
            return Ok(ApplyOutcome::Ignored);
        }
        if current_seq.checked_add(1) != Some(seq) {
            return Ok(ApplyOutcome::Reattach);
        }

        // Inspect payloads in place before moving them into the projection. In
        // particular, streaming deltas must not clone their strings to validate.
        validate_session_event(&event)?;
        let block_event = is_block_event(event["type"].as_str().unwrap());
        // Tagged background transcript events advance only the shared cursor;
        // their own projection (BackgroundStore) never aliases snapshot.blocks.
        let background_block = block_event && background_marker(&event)?;
        if event["type"] == "block_text_delta" {
            if !current["blocks"].is_array() {
                return Err(Error::Protocol(
                    "session snapshot has no blocks array".into(),
                ));
            }
        } else {
            validate_projection(current)?;
        }
        let snapshot = self.snapshot.as_mut().unwrap().as_object_mut().unwrap();
        let Value::Object(mut event) = event else {
            unreachable!()
        };
        if block_event {
            let target =
                (!background_block).then(|| (array_mut(snapshot, "blocks"), &mut self.block_index));
            if apply_block_event(target, &mut event)? == ApplyOutcome::Reattach {
                return Ok(ApplyOutcome::Reattach);
            }
            *snapshot.get_mut("seq").unwrap() = json!(seq);
            return Ok(ApplyOutcome::Applied);
        }
        match event["type"].as_str().unwrap() {
            "status" | "progress" | "activity" | "children" | "background" | "usage" | "config"
            | "draft" | "crew" => {
                let field = match event["type"].as_str().unwrap() {
                    "status" => "status",
                    "progress" => "progress",
                    "activity" => "activity",
                    "children" => "children",
                    "background" => "background",
                    "usage" => "usage",
                    "config" => "config",
                    "draft" => "draft",
                    "crew" => "crew",
                    _ => unreachable!(),
                };
                if field == "status"
                    && let Some(running) = status_running(&event["status"])
                {
                    summary_mut(snapshot).insert("running".into(), Value::Bool(running));
                    if !running {
                        self.observed_foreground = None;
                    }
                }
                if field == "background" {
                    let background = event["background"].as_array().unwrap();
                    let count = background.len();
                    if self
                        .observed_foreground
                        .as_deref()
                        .is_some_and(|turn_id| position(background, "turn_id", turn_id).is_some())
                    {
                        self.observed_foreground = None;
                    }
                    summary_mut(snapshot).insert("background_turns".into(), json!(count));
                }
                snapshot.insert(field.into(), event.remove(field).unwrap());
            }
            "interaction_opened" => {
                let interaction_id = event["interaction"]["interaction_id"].as_str().unwrap();
                let interactions = array_mut(snapshot, "interactions");
                let index = position(interactions, "interaction_id", interaction_id);
                let interaction = event.remove("interaction").unwrap();
                match index {
                    Some(index) => interactions[index] = interaction,
                    None => interactions.push(interaction),
                }
                let count = turn_attention(interactions);
                summary_mut(snapshot).insert("attention".into(), json!(count));
            }
            "interaction_resolved" => {
                let interaction_id = event["interaction_id"].as_str().unwrap();
                let interactions = array_mut(snapshot, "interactions");
                if let Some(index) = position(interactions, "interaction_id", interaction_id) {
                    interactions.remove(index);
                }
                let count = turn_attention(interactions);
                summary_mut(snapshot).insert("attention".into(), json!(count));
            }
            "suggestion" => {
                self.suggestion = match event.remove("text") {
                    Some(Value::String(text)) => Some(text),
                    _ => None,
                };
            }
            "notice" => {
                if self.notices.len() >= MAX_NOTICES {
                    let excess = self.notices.len() - MAX_NOTICES + 1;
                    self.notices.drain(..excess);
                }
                self.notices.push(Value::Object(event));
            }
            "turn_started" => {
                let turn_id = take_string(&mut event, "turn_id");
                let root = take_string(&mut event, "root");
                let already_running = snapshot
                    .get("turns")
                    .and_then(|turns| turns.get(&turn_id))
                    .is_some_and(|turn| turn["state"] == "running");
                let in_background =
                    position(array_mut(snapshot, "background"), "turn_id", &turn_id).is_some();
                if root == "foreground" {
                    summary_mut(snapshot).insert("running".into(), Value::Bool(true));
                    self.observed_foreground = Some(turn_id.clone());
                } else if root == "background" && !already_running && !in_background {
                    let count = snapshot["session"]["background_turns"]
                        .as_u64()
                        .unwrap_or(0);
                    summary_mut(snapshot)
                        .insert("background_turns".into(), json!(count.saturating_add(1)));
                }
                let turns = turns_mut(snapshot);
                turns.insert(
                    turn_id.clone(),
                    json!({
                        "turn_id": turn_id, "root": root, "state": "running"
                    }),
                );
                record_turn(&mut self.turn_order, turns, &turn_id);
            }
            "turn_finished" => {
                let turn_id = take_string(&mut event, "turn_id");
                let background_index =
                    position(array_mut(snapshot, "background"), "turn_id", &turn_id);
                let known_turn = snapshot.get("turns").and_then(|turns| turns.get(&turn_id));
                let is_background = background_index.is_some()
                    || known_turn.is_some_and(|turn| turn["root"] == "background");
                let matches_observed_foreground =
                    self.observed_foreground.as_deref() == Some(turn_id.as_str());
                let is_foreground = !is_background && matches_observed_foreground;
                if matches_observed_foreground {
                    self.observed_foreground = None;
                }
                let was_finished = known_turn.is_some_and(|turn| turn["state"] == "finished");
                if is_background {
                    if let Some(index) = background_index {
                        array_mut(snapshot, "background").remove(index);
                    }
                    if background_index.is_some() || !was_finished {
                        let count = snapshot["session"]["background_turns"]
                            .as_u64()
                            .unwrap_or(0);
                        summary_mut(snapshot)
                            .insert("background_turns".into(), json!(count.saturating_sub(1)));
                    }
                } else if is_foreground {
                    summary_mut(snapshot).insert("running".into(), Value::Bool(false));
                }
                let outcome = event.remove("outcome").unwrap();
                let usage = event.remove("usage").filter(|usage| !usage.is_null());
                let turns = turns_mut(snapshot);
                let turn = turns
                    .entry(turn_id.clone())
                    .or_insert_with(|| json!({"turn_id": turn_id}));
                let turn = turn.as_object_mut().unwrap();
                if is_background {
                    if let Some(root) = turn.get_mut("root") {
                        if root.as_str() != Some("background") {
                            *root = json!("background");
                        }
                    } else {
                        turn.insert("root".into(), json!("background"));
                    }
                }
                turn.insert("state".into(), json!("finished"));
                turn.insert("outcome".into(), outcome);
                if let Some(usage) = &usage {
                    turn.insert("usage".into(), usage.clone());
                }
                record_turn(&mut self.turn_order, turns, &turn_id);
                if let Some(usage) = usage {
                    snapshot.insert("usage".into(), usage);
                }
            }
            "visual_state_changed" => {
                let visual_id = take_string(&mut event, "visual_id");
                let blocks = array_mut(snapshot, "blocks");
                if let Some(block) = blocks
                    .iter_mut()
                    .find(|block| block["kind"] == "visual" && block["visual_id"] == visual_id)
                {
                    apply_visual_state(block.as_object_mut().unwrap(), &mut event);
                }
            }
            "session_closed" => {
                self.observed_foreground = None;
                snapshot.insert("closed".into(), Value::Bool(true));
                snapshot.insert("close_reason".into(), event.remove("reason").unwrap());
                let session = summary_mut(snapshot);
                session.insert("running".into(), Value::Bool(false));
                session.insert("background_turns".into(), json!(0));
                array_mut(snapshot, "background").clear();
                if let Some(turns) = snapshot.get_mut("turns") {
                    for turn in turns.as_object_mut().unwrap().values_mut() {
                        if turn["state"] == "running" {
                            turn.as_object_mut()
                                .unwrap()
                                .insert("state".into(), json!("finished"));
                        }
                    }
                }
            }
            _ => {}
        }
        *snapshot.get_mut("seq").unwrap() = json!(seq);
        Ok(ApplyOutcome::Applied)
    }

    /// `_reirin/interaction/changed`: the session's complete app-scoped list. It replaces
    /// every `scope:"app"` interaction and keeps turn-scoped ones; it is unsequenced and
    /// never counts toward the session's attention.
    pub fn apply_app_interactions(&mut self, interactions: Vec<Value>) -> Result<(), Error> {
        for interaction in &interactions {
            reirin_protocol::Interaction::deserialize(interaction).map_err(Error::Json)?;
            if interaction["scope"] != "app" {
                return Err(Error::Protocol(
                    "interaction/changed carries only app-scoped interactions".into(),
                ));
            }
        }
        unique_ids(&interactions, "interaction_id")?;
        let Some(snapshot) = self.snapshot.as_mut().and_then(Value::as_object_mut) else {
            return Ok(());
        };
        let list = array_mut(snapshot, "interactions");
        list.retain(|interaction| interaction["scope"] != "app");
        list.extend(interactions);
        Ok(())
    }

    /// Folds a `_reirin/visual/dispatch` result onto its visual block, unless a
    /// `visual_state_changed` event already brought the block to a newer revision.
    pub fn apply_visual_result(&mut self, result: &Value) -> bool {
        let (Some(visual_id), Some(revision)) = (
            result.get("visual_id").and_then(Value::as_str),
            result.get("state_rev").and_then(Value::as_u64),
        ) else {
            return false;
        };
        let Some(blocks) = self
            .snapshot
            .as_mut()
            .and_then(|snapshot| snapshot.get_mut("blocks"))
            .and_then(Value::as_array_mut)
        else {
            return false;
        };
        let Some(block) = blocks.iter_mut().find(|block| {
            block["kind"] == "visual"
                && block["visual_id"] == visual_id
                && block["state_rev"]
                    .as_u64()
                    .is_none_or(|current| current <= revision)
        }) else {
            return false;
        };
        let mut change = Map::new();
        for field in ["state_rev", "scene", "scene_blob_id", "state", "error"] {
            if let Some(value) = result.get(field) {
                change.insert(field.into(), value.clone());
            }
        }
        apply_visual_state(block.as_object_mut().unwrap(), &mut change);
        true
    }
}

/// Detail projection of one background turn's `{turn_id, seq, blocks}`
/// snapshot. The session stream it receives is filtered to that turn's tagged
/// transcript events, so sequence numbers may skip foreground and other turns.
#[derive(Default, Debug, Clone)]
pub struct BackgroundStore {
    pub snapshot: Option<Value>,
    block_index: HashMap<String, usize>,
}
impl BackgroundStore {
    pub fn apply_snapshot(&mut self, snapshot: Value) -> Result<(), Error> {
        string_field(&snapshot, "turn_id")?;
        if snapshot.get("seq").and_then(Value::as_u64).is_none() {
            return Err(Error::Protocol(
                "background snapshot requires an unsigned seq".into(),
            ));
        }
        unique_ids(object_array_field(&snapshot, "blocks")?, "block_id")?;
        rebuild_block_index(
            snapshot["blocks"].as_array().unwrap(),
            &mut self.block_index,
        );
        self.snapshot = Some(snapshot);
        Ok(())
    }

    pub fn turn_id(&self) -> Option<&str> {
        self.snapshot.as_ref()?.get("turn_id")?.as_str()
    }

    pub fn seq(&self) -> Option<u64> {
        self.snapshot.as_ref()?.get("seq")?.as_u64()
    }

    pub fn blocks(&self) -> &[Value] {
        self.snapshot
            .as_ref()
            .and_then(|snapshot| snapshot.get("blocks"))
            .and_then(Value::as_array)
            .map_or(&[], Vec::as_slice)
    }

    /// Takes raw `_reirin/session/event` params. Untagged events and other
    /// turns are ignored; `background_updated` markers and missing transcript
    /// dependencies request a fresh background snapshot without mutating.
    pub fn apply_event(&mut self, event: Value) -> Result<ApplyOutcome, Error> {
        let seq = event
            .get("seq")
            .and_then(Value::as_u64)
            .ok_or_else(|| Error::Protocol("background event requires an unsigned seq".into()))?;
        if self.snapshot.is_none() {
            return Ok(ApplyOutcome::Reattach);
        }
        let current_seq = self
            .seq()
            .ok_or_else(|| Error::Protocol("background snapshot has no unsigned seq".into()))?;
        if seq <= current_seq {
            return Ok(ApplyOutcome::Ignored);
        }
        let turn_id = self
            .turn_id()
            .ok_or_else(|| Error::Protocol("background snapshot has no turn_id".into()))?;
        if event.get("turn_id").and_then(Value::as_str) != Some(turn_id)
            || !background_marker(&event)?
        {
            return Ok(ApplyOutcome::Ignored);
        }
        match string_field(&event, "type")? {
            "background_updated" => return Ok(ApplyOutcome::Reattach),
            kind if is_block_event(kind) => {}
            _ => return Ok(ApplyOutcome::Ignored),
        }
        validate_session_event(&event)?;
        let snapshot = self
            .snapshot
            .as_mut()
            .and_then(Value::as_object_mut)
            .unwrap();
        let blocks = snapshot
            .get_mut("blocks")
            .and_then(Value::as_array_mut)
            .ok_or_else(|| Error::Protocol("background snapshot has no blocks array".into()))?;
        let Value::Object(mut event) = event else {
            unreachable!()
        };
        if apply_block_event(Some((blocks, &mut self.block_index)), &mut event)?
            == ApplyOutcome::Reattach
        {
            return Ok(ApplyOutcome::Reattach);
        }
        snapshot.insert("seq".into(), json!(seq));
        Ok(ApplyOutcome::Applied)
    }
}

fn is_block_event(kind: &str) -> bool {
    matches!(
        kind,
        "block_added" | "block_updated" | "block_text_delta" | "block_removed" | "blocks_reset"
    )
}

/// Folds one visual state change onto its block. Inline `scene` and
/// `scene_blob_id` are alternatives: whichever arrives replaces the other.
/// `error` describes only this revision, so a change without one clears it.
fn apply_visual_state(block: &mut Map<String, Value>, event: &mut Map<String, Value>) {
    block.insert("state_rev".into(), event.remove("state_rev").unwrap());
    if let Some(scene) = event.remove("scene") {
        block.remove("scene_blob_id");
        block.insert("scene".into(), scene);
    } else if let Some(blob) = event.remove("scene_blob_id") {
        block.remove("scene");
        block.insert("scene_blob_id".into(), blob);
    }
    for field in ["state", "closed"] {
        if let Some(value) = event.remove(field) {
            block.insert(field.into(), value);
        }
    }
    match event.remove("error") {
        Some(error) if !error.is_null() => block.insert("error".into(), error),
        _ => block.remove("error"),
    };
}

fn background_marker(event: &Value) -> Result<bool, Error> {
    match event.get("background") {
        None => Ok(false),
        Some(Value::Bool(marker)) => Ok(*marker),
        Some(_) => Err(Error::Protocol(
            "event background marker must be a boolean".into(),
        )),
    }
}

/// Applies a shape-validated block event to `target`. A `None` target still
/// validates reset identities and delta fields, but has no block dependencies.
fn apply_block_event(
    target: Option<(&mut Vec<Value>, &mut HashMap<String, usize>)>,
    event: &mut Map<String, Value>,
) -> Result<ApplyOutcome, Error> {
    match event["type"].as_str().unwrap() {
        "block_added" => {
            let Some((blocks, block_index)) = target else {
                return Ok(ApplyOutcome::Applied);
            };
            let block_id = event["block"]["block_id"].as_str().unwrap();
            if lookup_block_index(blocks, block_index, block_id).is_some() {
                return Ok(ApplyOutcome::Reattach);
            }
            let index = match event.get("after").and_then(Value::as_str) {
                Some(after) => match lookup_existing_block_index(blocks, block_index, after) {
                    Some(index) => index + 1,
                    None => return Ok(ApplyOutcome::Reattach),
                },
                None => blocks.len(),
            };
            let block = event.remove("block").unwrap();
            let block_id = block["block_id"].as_str().unwrap().to_owned();
            if index == blocks.len() {
                blocks.push(block);
                block_index.insert(block_id, index);
            } else {
                blocks.insert(index, block);
                for slot in block_index.values_mut() {
                    if *slot >= index {
                        *slot += 1;
                    }
                }
                block_index.insert(block_id, index);
            }
        }
        "block_updated" => {
            let Some((blocks, block_index)) = target else {
                return Ok(ApplyOutcome::Applied);
            };
            let block_id = event["block"]["block_id"].as_str().unwrap();
            let Some(index) = lookup_existing_block_index(blocks, block_index, block_id) else {
                return Ok(ApplyOutcome::Reattach);
            };
            blocks[index] = event.remove("block").unwrap();
        }
        "block_text_delta" => {
            let field = event["field"].as_str().unwrap();
            if !matches!(field, "text" | "thinking" | "output") {
                return Ok(ApplyOutcome::Reattach);
            }
            let Some((blocks, block_index)) = target else {
                return Ok(ApplyOutcome::Applied);
            };
            let block_id = event["block_id"].as_str().unwrap();
            let Some(index) = lookup_existing_block_index(blocks, block_index, block_id) else {
                return Ok(ApplyOutcome::Reattach);
            };
            let Some(block) = blocks[index].as_object_mut() else {
                return Ok(ApplyOutcome::Reattach);
            };
            if field == "output"
                && block.get("kind").and_then(Value::as_str) == Some("command_output")
            {
                let elided = block
                    .get("elided_bytes")
                    .and_then(Value::as_u64)
                    .unwrap_or(0);
                let Some(Value::String(text)) = block.get_mut("output") else {
                    return Ok(ApplyOutcome::Reattach);
                };
                let removed = append_command_tail(text, event["delta"].as_str().unwrap());
                let elided = elided
                    .checked_add(removed as u64)
                    .ok_or_else(|| Error::Protocol("command output byte count overflow".into()))?;
                block.insert("elided_bytes".into(), json!(elided));
            } else {
                match block.get_mut(field) {
                    Some(Value::String(text)) => text.push_str(event["delta"].as_str().unwrap()),
                    Some(value @ Value::Null) => *value = event.remove("delta").unwrap(),
                    None => {
                        let field = take_string(event, "field");
                        block.insert(field, event.remove("delta").unwrap());
                    }
                    Some(_) => return Ok(ApplyOutcome::Reattach),
                }
            }
        }
        "block_removed" => {
            let Some((blocks, block_index)) = target else {
                return Ok(ApplyOutcome::Applied);
            };
            let block_id = event["block_id"].as_str().unwrap();
            let Some(index) = lookup_existing_block_index(blocks, block_index, block_id) else {
                return Ok(ApplyOutcome::Reattach);
            };
            blocks.remove(index);
            block_index.remove(block_id);
            if index < blocks.len() {
                for slot in block_index.values_mut() {
                    if *slot > index {
                        *slot -= 1;
                    }
                }
            }
        }
        "blocks_reset" => {
            unique_ids(event["blocks"].as_array().unwrap(), "block_id")?;
            if let Some((blocks, block_index)) = target {
                let Some(Value::Array(reset)) = event.remove("blocks") else {
                    unreachable!()
                };
                *blocks = reset;
                rebuild_block_index(blocks, block_index);
            }
        }
        _ => unreachable!("caller passes only block events"),
    }
    Ok(ApplyOutcome::Applied)
}

#[derive(Default, Debug, Clone)]
pub struct DaemonStore {
    pub sessions: BTreeMap<String, Value>,
    pub machines: Vec<Value>,
    pub profile: Value,
    pub attention: BTreeMap<String, Value>,
    /// The gateway account from the last `auth_changed`: `{signed_in, account?}`.
    pub auth: Value,
    /// The daemon's update offer from the last `update_changed`: an `UpdateStatus`.
    pub update: Value,
    pub seq: u64,
}

impl DaemonStore {
    pub fn apply_event(&mut self, event: Value) -> ApplyOutcome {
        let Some(seq) = event.get("seq").and_then(Value::as_u64) else {
            return ApplyOutcome::Reattach;
        };
        if seq <= self.seq {
            return ApplyOutcome::Ignored;
        }
        if self.seq.checked_add(1) != Some(seq) {
            return ApplyOutcome::Reattach;
        }
        if validate_daemon_event(&event).is_err() {
            return ApplyOutcome::Reattach;
        }
        let Value::Object(mut event) = event else {
            unreachable!()
        };
        match event["type"].as_str().unwrap() {
            "session_changed" => {
                let session = event.remove("session").unwrap();
                let session_id = session["session_id"].as_str().unwrap().to_owned();
                self.sessions.insert(session_id, session);
            }
            "session_removed" => {
                let session_id = event["session_id"].as_str().unwrap();
                self.sessions.remove(session_id);
                self.attention
                    .retain(|_, attention| attention["session_id"].as_str() != Some(session_id));
            }
            "attention" => {
                let interaction_id = event["interaction_id"].as_str().unwrap().to_owned();
                self.attention.insert(interaction_id, Value::Object(event));
            }
            "attention_cleared" => {
                let interaction_id = event["interaction_id"].as_str().unwrap();
                if self
                    .attention
                    .get(interaction_id)
                    .is_some_and(|attention| attention["session_id"] == event["session_id"])
                {
                    self.attention.remove(interaction_id);
                }
            }
            "remote_changed" => {
                let Value::Array(machines) = event.remove("machines").unwrap() else {
                    unreachable!()
                };
                self.machines = machines;
            }
            "profile_changed" => {
                event.remove("type");
                event.remove("seq");
                self.profile = Value::Object(event);
            }
            "auth_changed" => {
                event.remove("type");
                event.remove("seq");
                self.auth = Value::Object(event);
            }
            "update_changed" => self.update = event.remove("update").unwrap(),
            _ => {}
        }
        self.seq = seq;
        ApplyOutcome::Applied
    }
}

fn status_running(status: &Value) -> Option<bool> {
    match status.get("phase").and_then(Value::as_str) {
        Some("idle") => Some(false),
        Some("planning" | "thinking" | "answering" | "running_tool" | "compacting" | "waiting") => {
            Some(true)
        }
        _ => None,
    }
}

fn validate_session_event(event: &Value) -> Result<(), Error> {
    match string_field(event, "type")? {
        "block_added" => {
            string_field(object_field(event, "block")?, "block_id")?;
            optional_string_field(event, "after")?;
        }
        "block_updated" => {
            string_field(object_field(event, "block")?, "block_id")?;
        }
        "block_text_delta" => {
            string_field(event, "block_id")?;
            string_field(event, "field")?;
            string_field(event, "delta")?;
        }
        "block_removed" => {
            string_field(event, "block_id")?;
        }
        "blocks_reset" => {
            object_array_field(event, "blocks")?;
        }
        "status" => {
            string_field(object_field(event, "status")?, "phase")?;
        }
        "progress" => {
            object_field(event, "progress")?;
        }
        "activity" => {
            object_array_field(event, "activity")?;
        }
        "children" => {
            object_array_field(event, "children")?;
        }
        "background" => {
            object_array_field(event, "background")?;
        }
        "usage" => {
            object_field(event, "usage")?;
        }
        "config" => {
            object_field(event, "config")?;
        }
        "crew" => {
            object_field(event, "crew")?;
        }
        "draft" => {
            object_field(event, "draft")?;
            if event
                .get("origin_connection_id")
                .and_then(Value::as_u64)
                .is_none()
            {
                return Err(Error::Protocol(
                    "draft event requires unsigned origin_connection_id".into(),
                ));
            }
        }
        "interaction_opened" => {
            string_field(object_field(event, "interaction")?, "interaction_id")?;
        }
        "interaction_resolved" => {
            string_field(event, "interaction_id")?;
            string_field(event, "resolution")?;
            if event
                .get("by_connection_id")
                .is_some_and(|id| !id.is_null() && id.as_u64().is_none())
            {
                return Err(Error::Protocol(
                    "interaction event requires unsigned by_connection_id".into(),
                ));
            }
        }
        "suggestion" => {
            optional_string_field(event, "text")?;
        }
        "notice" => {
            string_field(event, "level")?;
            string_field(event, "text")?;
            optional_string_field(event, "code")?;
        }
        "turn_started" => {
            string_field(event, "turn_id")?;
            string_field(event, "root")?;
        }
        "turn_finished" => {
            string_field(event, "turn_id")?;
            string_field(event, "outcome")?;
            if event
                .get("usage")
                .is_some_and(|usage| !usage.is_null() && !usage.is_object())
            {
                return Err(Error::Protocol(
                    "turn event requires an object usage".into(),
                ));
            }
        }
        "session_closed" => {
            string_field(event, "reason")?;
        }
        "visual_state_changed" => {
            string_field(event, "visual_id")?;
            if event.get("state_rev").and_then(Value::as_u64).is_none() {
                return Err(Error::Protocol(
                    "visual event requires unsigned state_rev".into(),
                ));
            }
            optional_string_field(event, "scene_blob_id")?;
            optional_string_field(event, "error")?;
            if event
                .get("closed")
                .is_some_and(|closed| !closed.is_null() && !closed.is_boolean())
            {
                return Err(Error::Protocol(
                    "visual event requires boolean closed".into(),
                ));
            }
        }
        _ => {}
    }
    Ok(())
}

fn validate_daemon_event(event: &Value) -> Result<(), Error> {
    match string_field(event, "type")? {
        "session_changed" => {
            string_field(object_field(event, "session")?, "session_id")?;
        }
        "session_removed" => {
            string_field(event, "session_id")?;
        }
        "attention" => {
            for field in ["session_id", "interaction_id", "kind", "title"] {
                string_field(event, field)?;
            }
        }
        "attention_cleared" => {
            string_field(event, "session_id")?;
            string_field(event, "interaction_id")?;
        }
        "remote_changed" => {
            object_array_field(event, "machines")?;
        }
        "profile_changed" => {
            for field in ["language", "animations", "theme_hint", "locale"] {
                string_field(event, field)?;
            }
        }
        "auth_changed" => {
            reirin_protocol::AuthChanged::deserialize(event).map_err(Error::Json)?;
        }
        "update_changed" => {
            reirin_protocol::UpdateChanged::deserialize(event).map_err(Error::Json)?;
        }
        _ => {}
    }
    Ok(())
}

fn string_field<'a>(value: &'a Value, field: &str) -> Result<&'a str, Error> {
    value
        .get(field)
        .and_then(Value::as_str)
        .ok_or_else(|| Error::Protocol(format!("event requires string {field}")))
}

fn optional_string_field(value: &Value, field: &str) -> Result<(), Error> {
    if value
        .get(field)
        .is_some_and(|value| !value.is_null() && !value.is_string())
    {
        return Err(Error::Protocol(format!("event requires string {field}")));
    }
    Ok(())
}

fn object_field<'a>(value: &'a Value, field: &str) -> Result<&'a Value, Error> {
    value
        .get(field)
        .filter(|value| value.is_object())
        .ok_or_else(|| Error::Protocol(format!("event requires object {field}")))
}

fn object_array_field<'a>(value: &'a Value, field: &str) -> Result<&'a [Value], Error> {
    let values = value
        .get(field)
        .and_then(Value::as_array)
        .ok_or_else(|| Error::Protocol(format!("event requires object array {field}")))?;
    if values.iter().any(|value| !value.is_object()) {
        return Err(Error::Protocol(format!(
            "event requires object array {field}"
        )));
    }
    Ok(values)
}

fn validate_projection(snapshot: &Value) -> Result<(), Error> {
    if !snapshot.is_object()
        || !snapshot["session"].is_object()
        || !snapshot["blocks"].is_array()
        || !snapshot["interactions"].is_array()
        || !snapshot["background"].is_array()
        || snapshot.get("turns").is_some_and(|turns| {
            !turns.is_object()
                || turns
                    .as_object()
                    .unwrap()
                    .values()
                    .any(|turn| !turn.is_object())
        })
    {
        return Err(Error::Protocol("invalid session store projection".into()));
    }
    Ok(())
}

fn validate_block_envelopes(blocks: &[Value]) -> Result<(), Error> {
    for block in blocks {
        if !block.is_object() {
            return Err(Error::Protocol("snapshot block must be an object".into()));
        }
        if block.get("block_id").and_then(Value::as_str).is_none() {
            return Err(Error::Protocol("snapshot block missing block_id".into()));
        }
        if block.get("created_at_ms").and_then(Value::as_u64).is_none() {
            return Err(Error::Protocol(
                "snapshot block missing unsigned created_at_ms".into(),
            ));
        }
        if block.get("kind").and_then(Value::as_str).is_none() {
            return Err(Error::Protocol("snapshot block missing kind".into()));
        }
        if block
            .get("turn_id")
            .is_some_and(|id| !id.is_null() && !id.is_string())
        {
            return Err(Error::Protocol(
                "snapshot block turn_id must be a string".into(),
            ));
        }
    }
    Ok(())
}

fn record_turn(order: &mut VecDeque<String>, turns: &mut Map<String, Value>, turn_id: &str) {
    order.retain(|id| id != turn_id);
    order.push_back(turn_id.to_owned());
    while turns.len() > MAX_TURNS {
        let Some(pos) = order.iter().position(|id| {
            turns
                .get(id)
                .is_none_or(|turn| turn["state"].as_str() != Some("running"))
        }) else {
            break;
        };
        if let Some(evicted) = order.remove(pos) {
            turns.remove(&evicted);
        }
    }
}

fn unique_ids(values: &[Value], key: &str) -> Result<(), Error> {
    let mut seen = BTreeSet::new();
    for value in values {
        let id = value
            .get(key)
            .and_then(Value::as_str)
            .ok_or_else(|| Error::Protocol(format!("missing {key}")))?;
        if !seen.insert(id) {
            return Err(Error::Protocol(format!("duplicate {key}: {id}")));
        }
    }
    Ok(())
}

/// The interactions a running turn waits on; app-scoped prompts are not session attention.
fn turn_attention(interactions: &[Value]) -> usize {
    interactions
        .iter()
        .filter(|interaction| interaction["scope"] != "app")
        .count()
}

fn position(values: &[Value], key: &str, id: &str) -> Option<usize> {
    values
        .iter()
        .position(|value| value.get(key).and_then(Value::as_str) == Some(id))
}

fn rebuild_block_index(blocks: &[Value], block_index: &mut HashMap<String, usize>) {
    block_index.clear();
    block_index.reserve(blocks.len());
    for (index, block) in blocks.iter().enumerate() {
        if let Some(id) = block.get("block_id").and_then(Value::as_str) {
            block_index.insert(id.to_owned(), index);
        }
    }
}

fn lookup_block_index(
    blocks: &[Value],
    block_index: &mut HashMap<String, usize>,
    id: &str,
) -> Option<usize> {
    if block_index.len() != blocks.len() {
        rebuild_block_index(blocks, block_index);
    }
    if let Some(&index) = block_index.get(id) {
        if blocks
            .get(index)
            .and_then(|block| block.get("block_id"))
            .and_then(Value::as_str)
            == Some(id)
        {
            return Some(index);
        }
        rebuild_block_index(blocks, block_index);
        return block_index.get(id).copied();
    }
    None
}

fn lookup_existing_block_index(
    blocks: &[Value],
    block_index: &mut HashMap<String, usize>,
    id: &str,
) -> Option<usize> {
    if let Some(index) = lookup_block_index(blocks, block_index, id) {
        return Some(index);
    }
    rebuild_block_index(blocks, block_index);
    block_index.get(id).copied()
}

// Callers validate the current projection and the incoming object/array shapes
// before mutating; the delta hot path needs only the existing blocks array.
fn array_mut<'a>(snapshot: &'a mut Map<String, Value>, field: &str) -> &'a mut Vec<Value> {
    snapshot.get_mut(field).unwrap().as_array_mut().unwrap()
}

fn summary_mut(snapshot: &mut Map<String, Value>) -> &mut Map<String, Value> {
    snapshot
        .get_mut("session")
        .unwrap()
        .as_object_mut()
        .unwrap()
}

fn turns_mut(snapshot: &mut Map<String, Value>) -> &mut Map<String, Value> {
    snapshot
        .entry("turns")
        .or_insert_with(|| json!({}))
        .as_object_mut()
        .unwrap()
}

fn take_string(event: &mut Map<String, Value>, field: &str) -> String {
    let Value::String(value) = event.remove(field).unwrap() else {
        unreachable!()
    };
    value
}

#[cfg(test)]
mod tests {
    use super::*;

    fn snapshot() -> Value {
        json!({
            "session": {
                "session_id": "s", "title": "Session", "workspace_root": "/tmp/project",
                "created_at_ms": 1, "updated_at_ms": 1, "running": false,
                "background_turns": 0, "attention": 0, "model": "model", "attached_clients": 1,
                "history_len": 0
            },
            "seq": 0,
            "blocks": [],
            "draft": {"revision": 0, "text": "", "attachments": [], "skills": []},
            "interactions": [], "status": {"phase": "idle", "label": "Idle"},
            "progress": {"nodes": []}, "activity": [], "children": [], "background": [],
            "usage": {},
            "config": {"model": "model", "provider": "provider", "fast_mode": false,
                "permission_mode": "default", "full_access_acknowledged": false,
                "notifications": {"turn_end": false, "attention_required": false, "max": false},
                "workspaces": ["/tmp/project"]}
        })
    }

    fn assistant(id: &str, text: &str) -> Value {
        json!({"block_id": id, "kind": "assistant", "created_at_ms": 1,
            "text": text, "streaming": true})
    }

    fn event(seq: u64, kind: &str, fields: Value) -> Value {
        let mut event = fields.as_object().unwrap().clone();
        event.insert("seq".into(), json!(seq));
        event.insert("session_id".into(), json!("s"));
        event.insert("type".into(), json!(kind));
        Value::Object(event)
    }

    fn store() -> SessionStore {
        let mut store = SessionStore::default();
        store.apply_snapshot(snapshot()).unwrap();
        store
    }

    #[test]
    fn corrected_user_blocks_preserve_original_and_edits() {
        let mut store = store();
        let mut user = json!({"block_id": "u", "kind": "user", "created_at_ms": 0,
            "text": "corrected prompt", "images": [], "skills": [], "steering": false, "queued": null,
            "correction": {"original": "original prompt", "edits": [{"from": "original", "to": "corrected"}]}});
        store
            .apply_event(event(1, "block_added", json!({"block": user})))
            .unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["blocks"][0], user);
        let typed = store.typed_snapshot().unwrap();
        assert_eq!(
            serde_json::to_value(&typed.blocks[0]).unwrap()["correction"],
            user["correction"]
        );
        user["text"] = json!("revised prompt");
        user["correction"]["edits"][0]["to"] = json!("revised");
        store
            .apply_event(event(2, "block_updated", json!({"block": user})))
            .unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["blocks"][0], user);
    }

    #[test]
    fn snapshot_validation_is_atomic_and_reattach_clears_transients() {
        let mut store = store();
        store.suggestion = Some("old suggestion".into());
        store.notices.push(json!({"text": "old notice"}));
        let before = store.snapshot.clone();
        let mut invalid = snapshot();
        invalid["draft"] = json!({"text": "missing revision"});
        assert!(matches!(store.apply_snapshot(invalid), Err(Error::Json(_))));
        assert_eq!(store.snapshot, before);
        assert_eq!(store.suggestion.as_deref(), Some("old suggestion"));
        assert_eq!(store.notices.len(), 1);

        let mut duplicate = snapshot();
        duplicate["blocks"] = json!([assistant("a", "one"), assistant("a", "two")]);
        assert!(matches!(
            store.apply_snapshot(duplicate),
            Err(Error::Protocol(_))
        ));
        assert_eq!(store.snapshot, before);

        let mut fresh = snapshot();
        fresh["seq"] = json!(17);
        fresh["blocks"] = json!([{"block_id": "future", "kind": "future_block",
            "created_at_ms": 1, "new_field": {"kept": true}}]);
        store.apply_snapshot(fresh.clone()).unwrap();
        assert_eq!(store.snapshot, Some(fresh));
        assert!(store.suggestion.is_none());
        assert!(store.notices.is_empty());
        assert_eq!(store.typed_snapshot().unwrap().seq, 17);
        assert!(SessionStore::default().typed_snapshot().is_err());
    }

    #[test]
    fn gaps_and_duplicates_leave_all_state_unchanged() {
        let mut store = store();
        let first = event(1, "notice", json!({"level": "info", "text": "one"}));
        assert_eq!(
            store.apply_event(first.clone()).unwrap(),
            ApplyOutcome::Applied
        );
        let before = store.clone();
        assert_eq!(store.apply_event(first).unwrap(), ApplyOutcome::Ignored);
        assert_eq!(
            store
                .apply_event(event(3, "suggestion", json!({"text": "gap"})))
                .unwrap(),
            ApplyOutcome::Reattach
        );
        assert_eq!(store.snapshot, before.snapshot);
        assert_eq!(store.notices, before.notices);
        assert_eq!(store.suggestion, before.suggestion);
        assert_eq!(
            store
                .apply_event(event(2, "future_event", json!({"new": 42})))
                .unwrap(),
            ApplyOutcome::Applied
        );
        assert_eq!(store.snapshot.as_ref().unwrap()["seq"], 2);
        assert_eq!(
            SessionStore::default()
                .apply_event(event(1, "future_event", json!({})))
                .unwrap(),
            ApplyOutcome::Reattach
        );

        let before = store.snapshot.clone();
        let mut wrong_session = event(3, "future_event", json!({}));
        wrong_session["session_id"] = json!("other");
        assert!(matches!(
            store.apply_event(wrong_session),
            Err(Error::Protocol(_))
        ));
        assert_eq!(store.snapshot, before);
    }

    #[test]
    fn blocks_insert_after_replace_remove_and_reset() {
        let mut store = store();
        for (seq, block, after) in [
            (1, assistant("a", "A"), None),
            (2, assistant("c", "C"), None),
            (3, assistant("b", "B"), Some("a")),
        ] {
            let mut fields = json!({"block": block});
            if let Some(after) = after {
                fields["after"] = json!(after);
            }
            assert_eq!(
                store
                    .apply_event(event(seq, "block_added", fields))
                    .unwrap(),
                ApplyOutcome::Applied
            );
        }
        let ids = store.snapshot.as_ref().unwrap()["blocks"]
            .as_array()
            .unwrap()
            .iter()
            .map(|block| block["block_id"].as_str().unwrap())
            .collect::<Vec<_>>();
        assert_eq!(ids, ["a", "b", "c"]);
        let replacement = json!({"block_id": "b", "kind": "context", "created_at_ms": 2,
            "text": "replacement", "compacted": true});
        store
            .apply_event(event(
                4,
                "block_updated",
                json!({"block": replacement.clone()}),
            ))
            .unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["blocks"][1], replacement);
        store
            .apply_event(event(5, "block_removed", json!({"block_id": "a"})))
            .unwrap();
        let reset = json!([assistant("reset", "new branch")]);
        store
            .apply_event(event(6, "blocks_reset", json!({"blocks": reset.clone()})))
            .unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["blocks"], reset);
        assert_eq!(store.typed_snapshot().unwrap().blocks.len(), 1);

        let before = store.snapshot.clone();
        assert_eq!(
            store
                .apply_event(event(
                    7,
                    "block_added",
                    json!({
                        "block": assistant("d", "D"), "after": "missing"
                    })
                ))
                .unwrap(),
            ApplyOutcome::Reattach
        );
        assert_eq!(store.snapshot, before);
        assert!(
            store
                .apply_event(event(
                    7,
                    "blocks_reset",
                    json!({
                        "blocks": [assistant("x", "X"), assistant("x", "duplicate")]
                    })
                ))
                .is_err()
        );
        assert_eq!(store.snapshot, before);
        store
            .apply_event(event(7, "blocks_reset", json!({"blocks": []})))
            .unwrap();
        assert!(
            store.snapshot.as_ref().unwrap()["blocks"]
                .as_array()
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn deltas_append_unicode_and_optional_fields_without_advancing_unresolved_events() {
        let mut store = store();
        let mut initial = snapshot();
        initial["blocks"] = json!([assistant("a", "Hello "), {
            "block_id": "command", "kind": "command_output", "created_at_ms": 1,
            "command": "printf", "cwd": "/tmp", "output": "", "streaming": true
        }]);
        store.apply_snapshot(initial).unwrap();
        for (seq, block_id, field, delta) in [
            (1, "a", "text", "世界"),
            (2, "a", "thinking", "reason"),
            (3, "a", "thinking", "ing"),
            (4, "command", "output", "✓\n"),
        ] {
            assert_eq!(
                store
                    .apply_event(event(
                        seq,
                        "block_text_delta",
                        json!({
                            "block_id": block_id, "field": field, "delta": delta
                        })
                    ))
                    .unwrap(),
                ApplyOutcome::Applied
            );
        }
        let blocks = &store.snapshot.as_ref().unwrap()["blocks"];
        assert_eq!(blocks[0]["text"], "Hello 世界");
        assert_eq!(blocks[0]["thinking"], "reasoning");
        assert_eq!(blocks[1]["output"], "✓\n");
        let before = store.snapshot.clone();
        for (block_id, field) in [("missing", "text"), ("a", "future_field")] {
            assert_eq!(
                store
                    .apply_event(event(
                        5,
                        "block_text_delta",
                        json!({
                            "block_id": block_id, "field": field, "delta": "lost"
                        })
                    ))
                    .unwrap(),
                ApplyOutcome::Reattach
            );
            assert_eq!(store.snapshot, before);
        }
        for field in ["block_id", "field", "delta"] {
            let valid = event(
                5,
                "block_text_delta",
                json!({
                    "block_id": "a", "field": "text", "delta": "next"
                }),
            );
            let mut missing = valid.clone();
            missing.as_object_mut().unwrap().remove(field);
            assert!(matches!(
                store.apply_event(missing),
                Err(Error::Protocol(_))
            ));
            let mut wrong_type = valid;
            wrong_type[field] = json!(1);
            assert!(matches!(
                store.apply_event(wrong_type),
                Err(Error::Protocol(_))
            ));
            assert_eq!(store.snapshot, before);
        }
    }

    #[test]
    fn command_deltas_keep_exact_utf8_tail_and_elided_count() {
        let mut store = store();
        let mut initial = snapshot();
        initial["blocks"] = json!([{
            "block_id": "command", "kind": "command_output", "created_at_ms": 1,
            "command": "cat output.txt", "cwd": "/tmp", "output": "", "streaming": true
        }]);
        store.apply_snapshot(initial).unwrap();
        let source = "界".repeat(reirin_protocol::COMMAND_OUTPUT_TAIL_BYTES / 3 + 100);
        for (index, chunk) in source.as_bytes().chunks(8190).enumerate() {
            let delta = std::str::from_utf8(chunk).unwrap();
            assert_eq!(
                store
                    .apply_event(event(
                        index as u64 + 1,
                        "block_text_delta",
                        json!({
                            "block_id": "command", "field": "output", "delta": delta
                        })
                    ))
                    .unwrap(),
                ApplyOutcome::Applied
            );
        }
        let block = &store.snapshot.as_ref().unwrap()["blocks"][0];
        assert_eq!(block["elided_bytes"], 300);
        assert_eq!(block["output"].as_str().unwrap(), &source[300..]);
        assert_eq!(
            block["output"].as_str().unwrap().len(),
            reirin_protocol::COMMAND_OUTPUT_TAIL_BYTES - 1
        );
        let typed = serde_json::to_value(store.typed_snapshot().unwrap()).unwrap();
        assert_eq!(typed["blocks"][0]["elided_bytes"], 300);
    }

    #[test]
    fn malformed_known_events_are_rejected_before_mutation() {
        let mut store = store();
        let before = store.snapshot.clone();
        for (kind, fields) in [
            ("block_added", json!({"block": null})),
            (
                "block_added",
                json!({"block": {"block_id": "a"}, "after": 1}),
            ),
            ("block_updated", json!({"block": {"block_id": false}})),
            ("block_removed", json!({"block_id": null})),
            ("blocks_reset", json!({"blocks": [null]})),
            ("status", json!({"status": []})),
            ("progress", json!({"progress": false})),
            ("activity", json!({"activity": [null]})),
            ("children", json!({"children": {}})),
            ("background", json!({"background": [false]})),
            ("usage", json!({"usage": 0})),
            ("config", json!({"config": []})),
            ("draft", json!({"draft": {}})),
            (
                "interaction_opened",
                json!({"interaction": {"interaction_id": true}}),
            ),
            (
                "interaction_resolved",
                json!({"interaction_id": "i", "resolution": 1}),
            ),
            ("suggestion", json!({"text": 1})),
            ("notice", json!({"level": "info", "text": false})),
            ("turn_started", json!({"turn_id": "t", "root": false})),
            (
                "turn_finished",
                json!({"turn_id": "t", "outcome": "completed", "usage": []}),
            ),
            ("session_closed", json!({"reason": null})),
        ] {
            assert!(
                matches!(
                    store.apply_event(event(1, kind, fields)),
                    Err(Error::Protocol(_))
                ),
                "{kind}"
            );
            assert_eq!(store.snapshot, before);
            assert!(store.suggestion.is_none());
            assert!(store.notices.is_empty());
        }
    }

    #[test]
    fn app_interaction_changes_replace_only_app_items_without_attention() {
        let mut store = store();
        let turn = json!({"interaction_id": "turn", "kind": "confirm", "scope": "turn",
            "title": "Run it?", "origin": {"kind": "root"}, "created_at_ms": 1, "prompt": "Run it?",
            "confirm_label": "Run", "danger": false});
        let app = |id: &str| {
            json!({"interaction_id": id, "kind": "confirm", "scope": "app", "purpose": "mcp_confirm",
                "title": "Trust?", "origin": {"kind": "root"}, "created_at_ms": 1, "prompt": "Trust?",
                "confirm_label": "Trust", "danger": false})
        };
        store
            .apply_event(event(
                1,
                "interaction_opened",
                json!({"interaction": turn.clone()}),
            ))
            .unwrap();
        store
            .apply_app_interactions(vec![app("a"), app("b")])
            .unwrap();
        let snapshot = store.snapshot.clone().unwrap();
        assert_eq!(snapshot["interactions"], json!([turn, app("a"), app("b")]));
        assert_eq!(snapshot["session"]["attention"], 1);
        assert_eq!(snapshot["seq"], 1, "the app list is unsequenced");
        store.apply_app_interactions(vec![app("b")]).unwrap();
        assert_eq!(
            store.snapshot.as_ref().unwrap()["interactions"],
            json!([turn, app("b")])
        );
        store.apply_app_interactions(vec![]).unwrap();
        assert_eq!(
            store.snapshot.as_ref().unwrap()["interactions"],
            json!([turn])
        );
        assert!(
            store.apply_app_interactions(vec![turn.clone()]).is_err(),
            "a turn interaction never arrives as an app change"
        );
        assert_eq!(
            store.snapshot.as_ref().unwrap()["interactions"],
            json!([turn])
        );
    }

    #[test]
    fn interactions_drafts_and_transient_events_update_their_own_state() {
        let mut store = store();
        let interaction = json!({"interaction_id": "question", "kind": "question", "title": "Question",
            "origin": {"kind": "root"}, "created_at_ms": 1,
            "questions": [{"id": "q", "prompt": "Continue?", "options": [], "multi": false, "allow_other": true}]});
        store
            .apply_event(event(
                1,
                "interaction_opened",
                json!({"interaction": interaction.clone()}),
            ))
            .unwrap();
        assert_eq!(
            store.snapshot.as_ref().unwrap()["interactions"],
            json!([interaction])
        );
        assert_eq!(store.snapshot.as_ref().unwrap()["session"]["attention"], 1);
        let draft =
            json!({"revision": 3, "text": "shared text", "attachments": [], "skills": ["review"]});
        store
            .apply_event(event(
                2,
                "draft",
                json!({"draft": draft.clone(), "origin_connection_id": 9}),
            ))
            .unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["draft"], draft);
        store
            .apply_event(event(3, "suggestion", json!({"text": "Next prompt"})))
            .unwrap();
        assert_eq!(store.suggestion.as_deref(), Some("Next prompt"));
        assert!(store.snapshot.as_ref().unwrap().get("suggestion").is_none());
        store
            .apply_event(event(
                4,
                "notice",
                json!({"level": "warning", "text": "Transient", "code": "note"}),
            ))
            .unwrap();
        assert_eq!(store.notices[0]["text"], "Transient");
        assert!(
            store.snapshot.as_ref().unwrap()["blocks"]
                .as_array()
                .unwrap()
                .is_empty()
        );
        store
            .apply_event(event(
                5,
                "interaction_resolved",
                json!({
                    "interaction_id": "question", "resolution": "answered", "by_connection_id": 10
                }),
            ))
            .unwrap();
        assert!(
            store.snapshot.as_ref().unwrap()["interactions"]
                .as_array()
                .unwrap()
                .is_empty()
        );
        assert_eq!(store.snapshot.as_ref().unwrap()["session"]["attention"], 0);
        store
            .apply_event(event(6, "suggestion", json!({"text": null})))
            .unwrap();
        assert!(store.suggestion.is_none());
        store
            .apply_event(event(7, "suggestion", json!({})))
            .unwrap();
        assert!(store.suggestion.is_none());
        store.typed_snapshot().unwrap();
    }

    #[test]
    fn visual_state_changes_fold_onto_the_matching_visual_block() {
        let mut store = store();
        let visual = json!({"block_id": "v", "kind": "visual", "created_at_ms": 1,
            "visual_id": "map", "title": "Map", "summary": "", "placement": "inline",
            "mode": "interactive", "state_rev": 1, "has_script": true, "closed": false,
            "scene": {"type": "text", "text": "one"}, "state": {"step": 1}});
        store
            .apply_event(event(1, "block_added", json!({"block": visual})))
            .unwrap();
        store
            .apply_event(event(
                2,
                "visual_state_changed",
                json!({"visual_id": "map",
                "state_rev": 2, "scene_blob_id": "blob", "state": {"step": 2},
                "error": "reduce failed"}),
            ))
            .unwrap();
        let block = &store.snapshot.as_ref().unwrap()["blocks"][0];
        assert_eq!(block["state_rev"], 2);
        assert_eq!(block["scene_blob_id"], "blob");
        assert!(block.get("scene").is_none());
        assert_eq!(block["state"], json!({"step": 2}));
        assert_eq!(block["error"], "reduce failed");
        store
            .apply_event(event(
                3,
                "visual_state_changed",
                json!({"visual_id": "map",
                "state_rev": 3, "scene": {"type": "text", "text": "three"}, "closed": true}),
            ))
            .unwrap();
        let block = &store.snapshot.as_ref().unwrap()["blocks"][0];
        assert_eq!(block["scene"]["text"], "three");
        assert!(block.get("scene_blob_id").is_none());
        assert!(block.get("error").is_none());
        assert_eq!(block["closed"], true);
        assert_eq!(block["state"], json!({"step": 2}));
        assert_eq!(store.snapshot.as_ref().unwrap()["seq"], 3);
        assert!(
            store
                .apply_event(event(
                    4,
                    "visual_state_changed",
                    json!({"visual_id": "map"})
                ))
                .is_err()
        );
        store
            .apply_event(event(
                4,
                "visual_state_changed",
                json!({"visual_id": "gone", "state_rev": 9}),
            ))
            .unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["seq"], 4);
    }

    #[test]
    fn computed_crew_preserves_sequence_unknown_fields_and_other_state() {
        let mut store = store();
        let mut initial = snapshot();
        initial["seq"] = json!(41);
        initial["blocks"] = json!([assistant("a", "kept")]);
        initial["future_snapshot"] = json!({"nested": [1, "kept"]});
        store.apply_snapshot(initial.clone()).unwrap();
        store.suggestion = Some("kept suggestion".into());
        store.notices.push(json!({"text": "kept notice"}));

        let crew = json!({"kind": "crew", "members": [], "future": {"enabled": true}});
        store.apply_crew(crew.clone()).unwrap();
        let mut expected = initial;
        expected["crew"] = crew;
        assert_eq!(store.snapshot, Some(expected.clone()));

        let replacement = json!({"members": [{"name": "reviewer", "future_role": "custom"}],
            "future": {"enabled": false, "unknown": ["preserved"]}});
        store.apply_crew(replacement.clone()).unwrap();
        expected["crew"] = replacement;
        assert_eq!(store.snapshot, Some(expected));
        assert_eq!(store.suggestion.as_deref(), Some("kept suggestion"));
        assert_eq!(store.notices, vec![json!({"text": "kept notice"})]);

        let sequenced = json!({"kind": "crew", "members": []});
        assert_eq!(
            store
                .apply_event(event(42, "crew", json!({"crew": sequenced.clone()})))
                .unwrap(),
            ApplyOutcome::Applied
        );
        assert_eq!(store.snapshot.as_ref().unwrap()["seq"], 42);
        assert_eq!(store.snapshot.as_ref().unwrap()["crew"], sequenced);
    }

    #[test]
    fn invalid_computed_crew_payload_is_atomic() {
        let mut store = store();
        store
            .apply_crew(json!({"members": [], "future": "kept"}))
            .unwrap();
        store.suggestion = Some("kept suggestion".into());
        store.notices.push(json!({"text": "kept notice"}));
        let before = store.clone();
        for crew in [
            Value::Null,
            json!([]),
            json!("crew"),
            json!(1),
            json!(false),
        ] {
            assert!(matches!(store.apply_crew(crew), Err(Error::Protocol(_))));
            assert_eq!(store.snapshot, before.snapshot);
            assert_eq!(store.suggestion, before.suggestion);
            assert_eq!(store.notices, before.notices);
        }
    }

    #[test]
    fn computed_crew_requires_an_existing_object_snapshot() {
        let mut store = SessionStore {
            suggestion: Some("kept suggestion".into()),
            notices: vec![json!({"text": "kept notice"})],
            ..SessionStore::default()
        };
        for snapshot in [
            None,
            Some(Value::Null),
            Some(json!([])),
            Some(json!("invalid")),
            Some(json!(0)),
        ] {
            store.snapshot = snapshot;
            let before = store.clone();
            assert!(matches!(
                store.apply_crew(json!({"members": []})),
                Err(Error::Protocol(_))
            ));
            assert_eq!(store.snapshot, before.snapshot);
            assert_eq!(store.suggestion, before.suggestion);
            assert_eq!(store.notices, before.notices);
        }
    }

    #[test]
    fn crew_events_replace_raw_snapshot_without_losing_unknown_fields() {
        let mut store = store();
        let crew = json!({"kind": "crew", "future": {"enabled": true}, "members": []});
        assert_eq!(
            store
                .apply_event(event(1, "crew", json!({"crew": crew})))
                .unwrap(),
            ApplyOutcome::Applied
        );
        assert_eq!(store.snapshot.as_ref().unwrap()["crew"], crew);
        let before = store.snapshot.clone();
        assert!(
            store
                .apply_event(event(2, "crew", json!({"crew": []})))
                .is_err()
        );
        assert_eq!(store.snapshot, before);
        let replacement = json!({"kind": "crew", "members": [{"name": "reviewer"}]});
        assert_eq!(
            store
                .apply_event(event(2, "crew", json!({"crew": replacement})))
                .unwrap(),
            ApplyOutcome::Applied
        );
        assert_eq!(store.snapshot.as_ref().unwrap()["crew"], replacement);
    }

    #[test]
    fn status_progress_activity_children_background_usage_and_config_replace_fully() {
        let mut store = store();
        let mut config = snapshot()["config"].clone();
        config["model"] = json!("new-model");
        let changes = [
            (
                "status",
                json!({"phase": "thinking", "label": "Thinking", "elapsed_ms": 5}),
            ),
            (
                "progress",
                json!({"nodes": [{"id": "n", "title": "Task", "state": "active"}]}),
            ),
            (
                "activity",
                json!([{"id": "a", "kind": "tool", "title": "Read", "elapsed_ms": 5}]),
            ),
            (
                "children",
                json!([{"child_id": "c", "session_id": "child", "state": "running", "title": "Child"}]),
            ),
            (
                "background",
                json!([{"turn_id": "bg", "title": "Work", "state": "running", "started_at_ms": 1}]),
            ),
            ("usage", json!({"output_tokens": 7})),
            ("config", config),
        ];
        for (index, (kind, value)) in changes.iter().enumerate() {
            let mut fields = Map::new();
            fields.insert((*kind).into(), value.clone());
            store
                .apply_event(event(index as u64 + 1, kind, Value::Object(fields)))
                .unwrap();
            assert_eq!(&store.snapshot.as_ref().unwrap()[*kind], value);
        }
        assert_eq!(
            store.snapshot.as_ref().unwrap()["session"]["background_turns"],
            1
        );
        assert!(store.typed_snapshot().unwrap().usage.input_tokens.is_none());
        store
            .apply_event(event(8, "usage", json!({"usage": {}})))
            .unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["usage"], json!({}));
    }

    #[test]
    fn foreground_and_background_turns_finish_independently_and_close_is_reflected() {
        let mut store = store();
        store
            .apply_event(event(
                1,
                "turn_started",
                json!({"turn_id": "fg", "root": "foreground"}),
            ))
            .unwrap();
        store
            .apply_event(event(
                2,
                "turn_started",
                json!({"turn_id": "bg", "root": "background"}),
            ))
            .unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["session"]["running"], true);
        assert_eq!(
            store.snapshot.as_ref().unwrap()["session"]["background_turns"],
            1
        );
        store
            .apply_event(event(
                3,
                "turn_finished",
                json!({"turn_id": "bg", "outcome": "cancelled"}),
            ))
            .unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["session"]["running"], true);
        assert_eq!(
            store.snapshot.as_ref().unwrap()["session"]["background_turns"],
            0
        );
        store
            .apply_event(event(
                4,
                "turn_finished",
                json!({
                    "turn_id": "fg", "outcome": "completed", "usage": {"output_tokens": 12}
                }),
            ))
            .unwrap();
        assert_eq!(
            store.snapshot.as_ref().unwrap()["session"]["running"],
            false
        );
        assert_eq!(
            store.snapshot.as_ref().unwrap()["turns"]["fg"]["outcome"],
            "completed"
        );
        assert_eq!(
            store.snapshot.as_ref().unwrap()["turns"]["bg"]["state"],
            "finished"
        );
        assert_eq!(
            store.snapshot.as_ref().unwrap()["usage"],
            json!({"output_tokens": 12})
        );
        store
            .apply_event(event(
                5,
                "turn_started",
                json!({"turn_id": "closing-fg", "root": "foreground"}),
            ))
            .unwrap();
        store
            .apply_event(event(
                6,
                "turn_started",
                json!({"turn_id": "closing-bg", "root": "background"}),
            ))
            .unwrap();
        store
            .apply_event(event(7, "session_closed", json!({"reason": "removed"})))
            .unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["closed"], true);
        assert_eq!(store.snapshot.as_ref().unwrap()["close_reason"], "removed");
        assert_eq!(
            store.snapshot.as_ref().unwrap()["session"]["running"],
            false
        );
        assert_eq!(
            store.snapshot.as_ref().unwrap()["session"]["background_turns"],
            0
        );
        assert_eq!(
            store.snapshot.as_ref().unwrap()["turns"]["closing-fg"]["state"],
            "finished"
        );
        assert_eq!(
            store.snapshot.as_ref().unwrap()["turns"]["closing-bg"]["state"],
            "finished"
        );
        store.typed_snapshot().unwrap();
    }

    #[test]
    fn unknown_finish_then_idle_status_stops_running() {
        let mut initial = snapshot();
        initial["status"] = json!({"phase": "thinking", "label": "Thinking"});
        let mut store = SessionStore::default();
        store.apply_snapshot(initial).unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["session"]["running"], true);
        store
            .apply_event(event(
                1,
                "turn_finished",
                json!({
                    "turn_id": "unknown", "outcome": "completed"
                }),
            ))
            .unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["session"]["running"], true);
        assert!(
            store.snapshot.as_ref().unwrap()["turns"]["unknown"]
                .get("root")
                .is_none()
        );
        store
            .apply_event(event(
                2,
                "status",
                json!({
                    "status": {"phase": "idle", "label": "Idle"}
                }),
            ))
            .unwrap();
        assert_eq!(
            store.snapshot.as_ref().unwrap()["session"]["running"],
            false
        );
        assert!(store.observed_foreground.is_none());
    }

    #[test]
    fn stale_foreground_finish_preserves_current_observed_turn() {
        let mut store = store();
        store
            .apply_event(event(
                1,
                "turn_started",
                json!({
                    "turn_id": "previous", "root": "foreground"
                }),
            ))
            .unwrap();
        store
            .apply_event(event(
                2,
                "turn_started",
                json!({
                    "turn_id": "current", "root": "foreground"
                }),
            ))
            .unwrap();
        store
            .apply_event(event(
                3,
                "turn_finished",
                json!({
                    "turn_id": "previous", "outcome": "completed"
                }),
            ))
            .unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["session"]["running"], true);
        assert_eq!(store.observed_foreground.as_deref(), Some("current"));
        assert_eq!(
            store.snapshot.as_ref().unwrap()["turns"]["previous"]["state"],
            "finished"
        );
        store
            .apply_event(event(
                4,
                "turn_finished",
                json!({
                    "turn_id": "current", "outcome": "completed"
                }),
            ))
            .unwrap();
        assert_eq!(
            store.snapshot.as_ref().unwrap()["session"]["running"],
            false
        );
        assert!(store.observed_foreground.is_none());
    }

    #[test]
    fn background_detach_clears_observed_identity_before_later_finish() {
        let mut store = store();
        store
            .apply_event(event(
                1,
                "turn_started",
                json!({
                    "turn_id": "moved", "root": "foreground"
                }),
            ))
            .unwrap();
        store
            .apply_event(event(
                2,
                "background",
                json!({"background": [{
                    "turn_id": "moved", "title": "Moved", "state": "running", "started_at_ms": 1
                }]}),
            ))
            .unwrap();
        assert!(store.observed_foreground.is_none());
        assert_eq!(store.snapshot.as_ref().unwrap()["session"]["running"], true);
        store
            .apply_event(event(3, "background", json!({"background": []})))
            .unwrap();
        store
            .apply_event(event(
                4,
                "turn_finished",
                json!({
                    "turn_id": "moved", "outcome": "completed"
                }),
            ))
            .unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["session"]["running"], true);
        assert_eq!(
            store.snapshot.as_ref().unwrap()["session"]["background_turns"],
            0
        );
        assert!(store.observed_foreground.is_none());
        store
            .apply_event(event(
                5,
                "status",
                json!({
                    "status": {"phase": "idle", "label": "Idle"}
                }),
            ))
            .unwrap();
        assert_eq!(
            store.snapshot.as_ref().unwrap()["session"]["running"],
            false
        );
    }

    #[test]
    fn matching_background_finish_clears_identity_but_preserves_running() {
        let mut initial = snapshot();
        initial["status"] = json!({"phase": "thinking", "label": "Thinking"});
        initial["session"]["background_turns"] = json!(1);
        initial["background"] = json!([{
            "turn_id": "bg", "title": "Background", "state": "running", "started_at_ms": 1
        }]);
        let mut store = SessionStore::default();
        store.apply_snapshot(initial).unwrap();
        store
            .apply_event(event(
                1,
                "turn_started",
                json!({
                    "turn_id": "bg", "root": "foreground"
                }),
            ))
            .unwrap();
        assert_eq!(store.observed_foreground.as_deref(), Some("bg"));
        for seq in [2, 3] {
            store
                .apply_event(event(
                    seq,
                    "turn_finished",
                    json!({
                        "turn_id": "bg", "outcome": "completed"
                    }),
                ))
                .unwrap();
            assert!(store.observed_foreground.is_none());
            let current = store.snapshot.as_ref().unwrap();
            assert_eq!(current["session"]["running"], true);
            assert_eq!(current["session"]["background_turns"], 0);
            assert!(current["background"].as_array().unwrap().is_empty());
            assert_eq!(current["turns"]["bg"]["root"], "background");
        }
    }

    #[test]
    fn status_authority_and_fresh_snapshot_reset_observed_identity() {
        let mut initial = snapshot();
        initial["status"] = json!({"phase": "planning", "label": "Planning"});
        let mut store = SessionStore::default();
        store.apply_snapshot(initial).unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["session"]["running"], true);
        assert!(store.observed_foreground.is_none());
        store
            .apply_event(event(
                1,
                "turn_started",
                json!({
                    "turn_id": "observed", "root": "foreground"
                }),
            ))
            .unwrap();
        store
            .apply_event(event(
                2,
                "status",
                json!({
                    "status": {"phase": "future_phase", "label": "Future"}
                }),
            ))
            .unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["session"]["running"], true);
        assert_eq!(store.observed_foreground.as_deref(), Some("observed"));
        store
            .apply_event(event(
                3,
                "status",
                json!({
                    "status": {"phase": "idle", "label": "Idle"}
                }),
            ))
            .unwrap();
        assert_eq!(
            store.snapshot.as_ref().unwrap()["session"]["running"],
            false
        );
        assert!(store.observed_foreground.is_none());
        store
            .apply_event(event(
                4,
                "status",
                json!({
                    "status": {"phase": "answering", "label": "Answering"}
                }),
            ))
            .unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["session"]["running"], true);
        assert!(store.observed_foreground.is_none());
        store
            .apply_event(event(
                5,
                "turn_started",
                json!({
                    "turn_id": "before-reconnect", "root": "foreground"
                }),
            ))
            .unwrap();
        let mut reattached = snapshot();
        reattached["seq"] = json!(10);
        reattached["status"] = json!({"phase": "running_tool", "label": "Working"});
        store.apply_snapshot(reattached).unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["session"]["running"], true);
        assert!(store.observed_foreground.is_none());
        store
            .apply_event(event(
                11,
                "turn_finished",
                json!({
                    "turn_id": "before-reconnect", "outcome": "completed"
                }),
            ))
            .unwrap();
        assert_eq!(store.snapshot.as_ref().unwrap()["session"]["running"], true);
        assert!(
            store.snapshot.as_ref().unwrap()["turns"]["before-reconnect"]
                .get("root")
                .is_none()
        );
        store
            .apply_event(event(
                12,
                "status",
                json!({
                    "status": {"phase": "idle", "label": "Idle"}
                }),
            ))
            .unwrap();
        store
            .apply_event(event(
                13,
                "status",
                json!({
                    "status": {"phase": "future_phase", "label": "Future"}
                }),
            ))
            .unwrap();
        assert_eq!(
            store.snapshot.as_ref().unwrap()["session"]["running"],
            false
        );
    }

    #[test]
    fn snapshot_only_unknown_finish_preserves_running_and_has_no_invented_root() {
        let mut initial = snapshot();
        initial["seq"] = json!(40);
        initial["session"]["running"] = json!(true);
        initial["status"] = json!({"phase": "thinking", "label": "Thinking"});
        initial["session"]["background_turns"] = json!(1);
        initial["background"] = json!([{
            "turn_id": "other", "title": "Other work", "state": "running", "started_at_ms": 1
        }]);
        let mut store = SessionStore::default();
        store.apply_snapshot(initial.clone()).unwrap();
        assert_eq!(
            store
                .apply_event(event(
                    41,
                    "turn_finished",
                    json!({
                        "turn_id": "unknown", "outcome": "completed", "usage": {"output_tokens": 7}
                    })
                ))
                .unwrap(),
            ApplyOutcome::Applied
        );
        let current = store.snapshot.as_ref().unwrap();
        assert_eq!(current["session"], initial["session"]);
        assert_eq!(current["background"], initial["background"]);
        assert!(current["turns"]["unknown"].get("root").is_none());
        assert_eq!(current["turns"]["unknown"]["state"], "finished");
        assert_eq!(current["turns"]["unknown"]["outcome"], "completed");
        assert_eq!(
            current["turns"]["unknown"]["usage"],
            json!({"output_tokens": 7})
        );
        assert_eq!(current["usage"], json!({"output_tokens": 7}));
        assert_eq!(current["seq"], 41);
    }

    #[test]
    fn snapshot_background_identifies_finished_root_and_decrements_only_once() {
        let mut initial = snapshot();
        initial["session"]["running"] = json!(true);
        initial["status"] = json!({"phase": "thinking", "label": "Thinking"});
        initial["session"]["background_turns"] = json!(2);
        let remaining = json!({
            "turn_id": "other", "title": "Other work", "state": "running", "started_at_ms": 1
        });
        initial["background"] = json!([
            {"turn_id": "bg", "title": "Background", "state": "running", "started_at_ms": 1},
            remaining.clone()
        ]);
        let mut store = SessionStore::default();
        store.apply_snapshot(initial).unwrap();
        for seq in [1, 2] {
            assert_eq!(
                store
                    .apply_event(event(
                        seq,
                        "turn_finished",
                        json!({
                            "turn_id": "bg", "outcome": "completed"
                        })
                    ))
                    .unwrap(),
                ApplyOutcome::Applied
            );
            let current = store.snapshot.as_ref().unwrap();
            assert_eq!(current["session"]["running"], true);
            assert_eq!(current["session"]["background_turns"], 1);
            assert_eq!(current["background"], json!([remaining.clone()]));
            assert_eq!(current["turns"]["bg"]["root"], "background");
            assert_eq!(current["turns"]["bg"]["state"], "finished");
            assert_eq!(current["seq"], seq);
        }
    }

    #[test]
    fn finish_preserves_an_observed_unknown_root_and_running_summary() {
        let mut initial = snapshot();
        initial["session"]["running"] = json!(true);
        initial["status"] = json!({"phase": "thinking", "label": "Thinking"});
        let mut store = SessionStore::default();
        store.apply_snapshot(initial).unwrap();
        store
            .apply_event(event(
                1,
                "turn_started",
                json!({
                    "turn_id": "unknown", "root": "future_root"
                }),
            ))
            .unwrap();
        store
            .apply_event(event(
                2,
                "turn_finished",
                json!({
                    "turn_id": "unknown", "outcome": "completed"
                }),
            ))
            .unwrap();
        let current = store.snapshot.as_ref().unwrap();
        assert_eq!(current["session"]["running"], true);
        assert_eq!(current["session"]["background_turns"], 0);
        assert_eq!(current["turns"]["unknown"]["root"], "future_root");
        assert_eq!(current["turns"]["unknown"]["state"], "finished");
    }

    #[test]
    fn authoritative_background_overrides_stale_foreground_metadata() {
        for state in ["running", "finished"] {
            let mut initial = snapshot();
            initial["session"]["running"] = json!(true);
            initial["status"] = json!({"phase": "thinking", "label": "Thinking"});
            initial["session"]["background_turns"] = json!(1);
            initial["background"] = json!([{
                "turn_id": "moved", "title": "Moved turn", "state": "running", "started_at_ms": 1
            }]);
            initial["turns"] = json!({"moved": {
                "turn_id": "moved", "root": "foreground", "state": state
            }});
            let mut store = SessionStore::default();
            store.apply_snapshot(initial).unwrap();
            for seq in [1, 2] {
                assert_eq!(
                    store
                        .apply_event(event(
                            seq,
                            "turn_finished",
                            json!({
                                "turn_id": "moved", "outcome": "completed"
                            })
                        ))
                        .unwrap(),
                    ApplyOutcome::Applied
                );
                let current = store.snapshot.as_ref().unwrap();
                assert_eq!(current["session"]["running"], true);
                assert_eq!(current["session"]["background_turns"], 0);
                assert!(current["background"].as_array().unwrap().is_empty());
                assert_eq!(current["turns"]["moved"]["root"], "background");
                assert_eq!(current["turns"]["moved"]["state"], "finished");
                assert_eq!(current["seq"], seq);
            }
        }
    }

    fn tagged(seq: u64, kind: &str, turn_id: &str, fields: Value) -> Value {
        let mut event = event(seq, kind, fields);
        event["turn_id"] = json!(turn_id);
        event["background"] = json!(true);
        event
    }

    #[test]
    fn tagged_background_block_events_advance_seq_without_touching_foreground() {
        let mut store = store();
        store
            .apply_event(event(
                1,
                "block_added",
                json!({"block": assistant("a", "fg")}),
            ))
            .unwrap();
        let foreground = store.snapshot.as_ref().unwrap()["blocks"].clone();
        let tagged_events = [
            tagged(
                2,
                "block_added",
                "t1",
                json!({"block": assistant("bg", "x")}),
            ),
            // Same id as a foreground block: must not be treated as a duplicate.
            tagged(
                3,
                "block_added",
                "t1",
                json!({"block": assistant("a", "x")}),
            ),
            tagged(
                4,
                "block_added",
                "t1",
                json!({"block": assistant("c", "x"), "after": "missing"}),
            ),
            tagged(
                5,
                "block_updated",
                "t1",
                json!({"block": assistant("a", "replaced")}),
            ),
            tagged(
                6,
                "block_text_delta",
                "t1",
                json!({"block_id": "a", "field": "text", "delta": "!"}),
            ),
            tagged(7, "block_removed", "t1", json!({"block_id": "a"})),
            tagged(8, "blocks_reset", "t1", json!({"blocks": []})),
        ];
        for (index, tagged) in tagged_events.into_iter().enumerate() {
            assert_eq!(store.apply_event(tagged).unwrap(), ApplyOutcome::Applied);
            let current = store.snapshot.as_ref().unwrap();
            assert_eq!(current["blocks"], foreground);
            assert_eq!(current["seq"], index as u64 + 2);
        }

        // An explicit false marker is an ordinary foreground event.
        let mut untagged = event(9, "block_added", json!({"block": assistant("b", "fg2")}));
        untagged["background"] = json!(false);
        assert_eq!(store.apply_event(untagged).unwrap(), ApplyOutcome::Applied);
        assert_eq!(
            store.snapshot.as_ref().unwrap()["blocks"][1]["block_id"],
            "b"
        );

        // Tagged payloads are still shape-validated, and the marker must be bool.
        let before = store.snapshot.clone();
        for malformed in [
            tagged(10, "block_added", "t1", json!({"block": {}})),
            tagged(
                10,
                "blocks_reset",
                "t1",
                json!({"blocks": [assistant("x", ""), assistant("x", "")]}),
            ),
            {
                let mut event = event(10, "block_removed", json!({"block_id": "a"}));
                event["background"] = json!("true");
                event
            },
        ] {
            assert!(store.apply_event(malformed).is_err());
            assert_eq!(store.snapshot, before);
        }
        assert_eq!(
            store
                .apply_event(tagged(
                    10,
                    "block_text_delta",
                    "t1",
                    json!({"block_id": "a", "field": "bogus", "delta": "!"}),
                ))
                .unwrap(),
            ApplyOutcome::Reattach
        );
        assert_eq!(store.snapshot, before);
    }

    fn background() -> BackgroundStore {
        let mut store = BackgroundStore::default();
        store
            .apply_snapshot(json!({"turn_id": "t1", "seq": 4, "blocks": [assistant("a", "hi")]}))
            .unwrap();
        store
    }

    #[test]
    fn background_snapshot_validation_replaces_atomically() {
        let mut store = background();
        assert_eq!(store.turn_id(), Some("t1"));
        assert_eq!(store.seq(), Some(4));
        assert_eq!(store.blocks().len(), 1);
        let before = store.snapshot.clone();
        for invalid in [
            json!({"seq": 1, "blocks": []}),
            json!({"turn_id": 1, "seq": 1, "blocks": []}),
            json!({"turn_id": "t1", "seq": -1, "blocks": []}),
            json!({"turn_id": "t1", "seq": 1}),
            json!({"turn_id": "t1", "seq": 1, "blocks": [1]}),
            json!({"turn_id": "t1", "seq": 1, "blocks": [{}]}),
            json!({"turn_id": "t1", "seq": 1,
                "blocks": [assistant("a", ""), assistant("a", "")]}),
        ] {
            assert!(store.apply_snapshot(invalid).is_err());
            assert_eq!(store.snapshot, before);
        }
        assert!(BackgroundStore::default().blocks().is_empty());
    }

    #[test]
    fn background_store_applies_only_its_tagged_turn() {
        let mut empty = BackgroundStore::default();
        assert_eq!(
            empty
                .apply_event(tagged(1, "block_removed", "t1", json!({"block_id": "a"})))
                .unwrap(),
            ApplyOutcome::Reattach
        );
        let mut store = background();
        // Filtered stream: seq 7 follows 4 without a gap reattach.
        assert_eq!(
            store
                .apply_event(tagged(
                    7,
                    "block_added",
                    "t1",
                    json!({"block": assistant("b", "x"), "after": "a"}),
                ))
                .unwrap(),
            ApplyOutcome::Applied
        );
        assert_eq!(
            store
                .apply_event(tagged(
                    9,
                    "block_text_delta",
                    "t1",
                    json!({"block_id": "a", "field": "text", "delta": " λ"}),
                ))
                .unwrap(),
            ApplyOutcome::Applied
        );
        assert_eq!(store.seq(), Some(9));
        assert_eq!(store.blocks()[0]["text"], "hi λ");
        assert_eq!(store.blocks()[1]["block_id"], "b");
        let before = store.snapshot.clone();
        for ignored in [
            tagged(9, "block_removed", "t1", json!({"block_id": "a"})),
            tagged(10, "block_removed", "t2", json!({"block_id": "a"})),
            event(11, "block_removed", json!({"block_id": "a"})),
            {
                let mut event = tagged(12, "block_removed", "t1", json!({"block_id": "a"}));
                event["background"] = json!(false);
                event
            },
            tagged(13, "status", "t1", json!({"status": {"phase": "idle"}})),
        ] {
            assert_eq!(store.apply_event(ignored).unwrap(), ApplyOutcome::Ignored);
            assert_eq!(store.snapshot, before);
        }
        let mut malformed = tagged(14, "block_removed", "t1", json!({"block_id": "a"}));
        malformed["background"] = json!(1);
        assert!(store.apply_event(malformed).is_err());
        assert_eq!(store.snapshot, before);

        assert_eq!(
            store
                .apply_event(tagged(
                    15,
                    "block_updated",
                    "t1",
                    json!({"block": assistant("b", "updated")}),
                ))
                .unwrap(),
            ApplyOutcome::Applied
        );
        assert_eq!(store.blocks()[1]["text"], "updated");
        assert_eq!(
            store
                .apply_event(tagged(16, "block_removed", "t1", json!({"block_id": "a"})))
                .unwrap(),
            ApplyOutcome::Applied
        );
        assert_eq!(
            store
                .apply_event(tagged(
                    17,
                    "blocks_reset",
                    "t1",
                    json!({"blocks": [assistant("r", "reset")]}),
                ))
                .unwrap(),
            ApplyOutcome::Applied
        );
        assert_eq!(
            store.snapshot.as_ref().unwrap(),
            &json!({"turn_id": "t1", "seq": 17, "blocks": [assistant("r", "reset")]})
        );
    }

    #[test]
    fn background_store_reattaches_on_marker_and_missing_dependency() {
        let mut store = background();
        let before = store.snapshot.clone();
        for reattach in [
            tagged(5, "background_updated", "t1", json!({})),
            tagged(6, "block_removed", "t1", json!({"block_id": "missing"})),
            tagged(
                7,
                "block_text_delta",
                "t1",
                json!({"block_id": "missing", "field": "text", "delta": "x"}),
            ),
            tagged(
                8,
                "block_added",
                "t1",
                json!({"block": assistant("a", "dup")}),
            ),
            tagged(
                9,
                "block_updated",
                "t1",
                json!({"block": assistant("missing", "x")}),
            ),
        ] {
            assert_eq!(store.apply_event(reattach).unwrap(), ApplyOutcome::Reattach);
            assert_eq!(store.snapshot, before);
        }
        // Another turn's marker does not concern this view.
        assert_eq!(
            store
                .apply_event(tagged(10, "background_updated", "t2", json!({})))
                .unwrap(),
            ApplyOutcome::Ignored
        );
    }

    fn daemon_event(seq: u64, kind: &str, fields: Value) -> Value {
        let Value::Object(mut event) = fields else {
            unreachable!()
        };
        event.insert("seq".into(), json!(seq));
        event.insert("type".into(), json!(kind));
        Value::Object(event)
    }

    #[test]
    fn daemon_changes_cover_sessions_attention_machines_profile_and_removal() {
        let mut store = DaemonStore::default();
        let session = snapshot()["session"].clone();
        assert_eq!(
            store.apply_event(daemon_event(
                1,
                "session_changed",
                json!({"session": session.clone()})
            )),
            ApplyOutcome::Applied
        );
        assert_eq!(store.sessions["s"], session);
        assert_eq!(
            store.apply_event(daemon_event(
                2,
                "attention",
                json!({
                    "session_id": "s", "interaction_id": "i", "kind": "question", "title": "Answer"
                })
            )),
            ApplyOutcome::Applied
        );
        assert_eq!(store.attention["i"]["title"], "Answer");
        let machines = json!([{"machine_id": "remote", "name": "Remote", "platform": "linux", "online": true, "this_machine": false}]);
        assert_eq!(
            store.apply_event(daemon_event(
                3,
                "remote_changed",
                json!({"machines": machines.clone()})
            )),
            ApplyOutcome::Applied
        );
        assert_eq!(json!(store.machines), machines);
        assert_eq!(
            store.apply_event(daemon_event(
                4,
                "profile_changed",
                json!({
                    "language": "ja", "animations": "reduced", "theme_hint": "dark", "locale": "ja"
                })
            )),
            ApplyOutcome::Applied
        );
        assert_eq!(
            store.profile,
            json!({"language": "ja", "animations": "reduced", "theme_hint": "dark", "locale": "ja"})
        );
        assert_eq!(
            store.apply_event(event(
                5,
                "attention_cleared",
                json!({"interaction_id": "i"})
            )),
            ApplyOutcome::Applied
        );
        assert!(store.attention.is_empty());
        store.apply_event(event(
            6,
            "attention",
            json!({"interaction_id": "i2", "kind": "confirm", "title": "Confirm"}),
        ));
        assert_eq!(
            store.apply_event(event(7, "session_removed", json!({}))),
            ApplyOutcome::Applied
        );
        assert!(store.sessions.is_empty());
        assert!(store.attention.is_empty());
    }

    #[test]
    fn daemon_auth_and_update_changes_keep_the_latest_state() {
        let mut store = DaemonStore::default();
        assert_eq!(
            store.apply_event(daemon_event(
                1,
                "auth_changed",
                json!({"signed_in": true, "account": "alex"})
            )),
            ApplyOutcome::Applied
        );
        assert_eq!(store.auth, json!({"signed_in": true, "account": "alex"}));
        let update =
            json!({"current_version": "1", "available_version": "2", "state": "available"});
        assert_eq!(
            store.apply_event(daemon_event(
                2,
                "update_changed",
                json!({"update": update.clone()})
            )),
            ApplyOutcome::Applied
        );
        assert_eq!(store.update, update);
        assert_eq!(
            store.apply_event(daemon_event(3, "auth_changed", json!({"signed_in": "yes"}))),
            ApplyOutcome::Reattach,
            "a malformed account change is a gap, not state"
        );
        assert_eq!(store.auth["signed_in"], true);
    }

    #[test]
    fn daemon_gaps_duplicates_and_malformed_events_never_mutate_state() {
        let mut store = DaemonStore::default();
        let initial = daemon_event(
            1,
            "session_changed",
            json!({"session": snapshot()["session"].clone()}),
        );
        assert_eq!(store.apply_event(initial.clone()), ApplyOutcome::Applied);
        let before = store.clone();
        assert_eq!(store.apply_event(initial), ApplyOutcome::Ignored);
        assert_eq!(
            store.apply_event(event(3, "session_removed", json!({}))),
            ApplyOutcome::Reattach
        );
        assert_eq!(
            store.apply_event(daemon_event(
                2,
                "remote_changed",
                json!({"machines": [null]})
            )),
            ApplyOutcome::Reattach
        );
        assert_eq!(store.seq, before.seq);
        assert_eq!(store.sessions, before.sessions);
        assert_eq!(store.attention, before.attention);
        assert_eq!(store.machines, before.machines);
        assert_eq!(store.profile, before.profile);
        assert_eq!(
            store.apply_event(daemon_event(2, "future_daemon_event", json!({"new": true}))),
            ApplyOutcome::Applied
        );
        assert_eq!(store.seq, 2);
        assert_eq!(store.sessions, before.sessions);
    }

    #[test]
    fn session_and_background_block_index_stays_exact_across_all_block_mutations() {
        fn assert_index_matches(blocks: &[Value], index: &HashMap<String, usize>) {
            assert_eq!(index.len(), blocks.len());
            for (pos, block) in blocks.iter().enumerate() {
                let id = block["block_id"].as_str().unwrap();
                assert_eq!(index.get(id).copied(), Some(pos), "mismatch for {id}");
            }
        }

        let mut store = store();
        let mut initial = snapshot();
        initial["blocks"] = json!([assistant("b0", "zero"), assistant("b2", "two")]);
        store.apply_snapshot(initial).unwrap();
        assert_index_matches(
            store.snapshot.as_ref().unwrap()["blocks"]
                .as_array()
                .unwrap(),
            &store.block_index,
        );

        // Append at tail, insert in middle, update, delta, remove middle, remove tail, reset.
        assert_eq!(
            store
                .apply_event(event(
                    1,
                    "block_added",
                    json!({"block": assistant("b3", "three")})
                ))
                .unwrap(),
            ApplyOutcome::Applied
        );
        assert_eq!(
            store
                .apply_event(event(
                    2,
                    "block_added",
                    json!({"after": "b0", "block": assistant("b1", "one")})
                ))
                .unwrap(),
            ApplyOutcome::Applied
        );
        assert_index_matches(
            store.snapshot.as_ref().unwrap()["blocks"]
                .as_array()
                .unwrap(),
            &store.block_index,
        );
        assert_eq!(
            store
                .apply_event(event(
                    3,
                    "block_text_delta",
                    json!({"block_id": "b1", "field": "text", "delta": "!"})
                ))
                .unwrap(),
            ApplyOutcome::Applied
        );
        assert_eq!(
            store.snapshot.as_ref().unwrap()["blocks"][1]["text"],
            "one!"
        );
        assert_eq!(
            store
                .apply_event(event(
                    4,
                    "block_updated",
                    json!({"block": assistant("b2", "TWO")})
                ))
                .unwrap(),
            ApplyOutcome::Applied
        );
        assert_eq!(store.snapshot.as_ref().unwrap()["blocks"][2]["text"], "TWO");
        assert_eq!(
            store
                .apply_event(event(5, "block_removed", json!({"block_id": "b1"})))
                .unwrap(),
            ApplyOutcome::Applied
        );
        assert_index_matches(
            store.snapshot.as_ref().unwrap()["blocks"]
                .as_array()
                .unwrap(),
            &store.block_index,
        );
        assert_eq!(
            store
                .apply_event(event(6, "block_removed", json!({"block_id": "b3"})))
                .unwrap(),
            ApplyOutcome::Applied
        );
        assert_index_matches(
            store.snapshot.as_ref().unwrap()["blocks"]
                .as_array()
                .unwrap(),
            &store.block_index,
        );
        assert_eq!(
            store
                .apply_event(event(
                    7,
                    "blocks_reset",
                    json!({"blocks": [assistant("r0", "a"), assistant("r1", "b")]})
                ))
                .unwrap(),
            ApplyOutcome::Applied
        );
        assert_index_matches(
            store.snapshot.as_ref().unwrap()["blocks"]
                .as_array()
                .unwrap(),
            &store.block_index,
        );

        // Direct snapshot replacement without apply_snapshot still self-heals on lookup.
        let mut direct = SessionStore::default();
        let mut manual = snapshot();
        manual["blocks"] = json!([assistant("m0", "hi")]);
        direct.snapshot = Some(manual);
        assert_eq!(
            direct
                .apply_event(event(
                    1,
                    "block_text_delta",
                    json!({"block_id": "m0", "field": "text", "delta": " there"})
                ))
                .unwrap(),
            ApplyOutcome::Applied
        );
        assert_eq!(
            direct.snapshot.as_ref().unwrap()["blocks"][0]["text"],
            "hi there"
        );
        assert_index_matches(
            direct.snapshot.as_ref().unwrap()["blocks"]
                .as_array()
                .unwrap(),
            &direct.block_index,
        );

        // BackgroundStore tracks block_index across snapshot, add, delta, remove, reset.
        let mut bg = BackgroundStore::default();
        bg.apply_snapshot(json!({
            "turn_id": "bg-1",
            "seq": 10,
            "blocks": [assistant("g0", "start")]
        }))
        .unwrap();
        assert_index_matches(bg.blocks(), &bg.block_index);
        assert_eq!(
            bg.apply_event(event(
                12,
                "block_added",
                json!({"turn_id": "bg-1", "background": true, "after": "g0", "block": assistant("g1", "next")})
            ))
            .unwrap(),
            ApplyOutcome::Applied
        );
        assert_eq!(
            bg.apply_event(event(
                13,
                "block_text_delta",
                json!({"turn_id": "bg-1", "background": true, "block_id": "g1", "field": "text", "delta": "+"})
            ))
            .unwrap(),
            ApplyOutcome::Applied
        );
        assert_eq!(bg.blocks()[1]["text"], "next+");
        assert_eq!(
            bg.apply_event(event(
                14,
                "block_removed",
                json!({"turn_id": "bg-1", "background": true, "block_id": "g0"})
            ))
            .unwrap(),
            ApplyOutcome::Applied
        );
        assert_index_matches(bg.blocks(), &bg.block_index);
        assert_eq!(
            bg.apply_event(event(
                15,
                "blocks_reset",
                json!({"turn_id": "bg-1", "background": true, "blocks": [assistant("g2", "reset")]})
            ))
            .unwrap(),
            ApplyOutcome::Applied
        );
        assert_index_matches(bg.blocks(), &bg.block_index);
    }

    #[test]
    fn notices_and_finished_turns_are_bounded_while_running_turns_survive() {
        let mut store = store();
        let mut seq = 1u64;
        for i in 0..(MAX_NOTICES + 10) {
            assert_eq!(
                store
                    .apply_event(event(
                        seq,
                        "notice",
                        json!({"level": "info", "text": format!("n{i}")}),
                    ))
                    .unwrap(),
                ApplyOutcome::Applied
            );
            seq += 1;
        }
        assert_eq!(store.notices.len(), MAX_NOTICES);
        assert_eq!(store.notices.first().unwrap()["text"], "n10");
        assert_eq!(
            store.notices.last().unwrap()["text"],
            format!("n{}", MAX_NOTICES + 9)
        );

        // Start one long-lived background turn, then cycle > MAX_TURNS finished turns.
        assert_eq!(
            store
                .apply_event(event(
                    seq,
                    "turn_started",
                    json!({"turn_id": "running-bg", "root": "background"}),
                ))
                .unwrap(),
            ApplyOutcome::Applied
        );
        seq += 1;
        for i in 0..(MAX_TURNS + 8) {
            let tid = format!("t{i}");
            assert_eq!(
                store
                    .apply_event(event(
                        seq,
                        "turn_started",
                        json!({"turn_id": tid, "root": "foreground"}),
                    ))
                    .unwrap(),
                ApplyOutcome::Applied
            );
            seq += 1;
            assert_eq!(
                store
                    .apply_event(event(
                        seq,
                        "turn_finished",
                        json!({"turn_id": tid, "outcome": "completed"}),
                    ))
                    .unwrap(),
                ApplyOutcome::Applied
            );
            seq += 1;
        }
        let turns = store.snapshot.as_ref().unwrap()["turns"]
            .as_object()
            .unwrap();
        assert_eq!(turns.len(), MAX_TURNS);
        assert!(
            turns.contains_key("running-bg"),
            "running turns must never be evicted"
        );
        assert!(!turns.contains_key("t0"));
        assert!(turns.contains_key(&format!("t{}", MAX_TURNS + 7)));
    }
}
